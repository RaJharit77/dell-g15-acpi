#!/usr/bin/env python3
r"""
patch_dsdt.py — Patche une DSDT décompilée (ASL) pour corriger les erreurs
ACPI des Dell G-series (G3, G5, G7, G15, G16) :

    ACPI Error: Aborting method \_SB.IETM._OSC due to previous error (AE_NOT_FOUND)
    ACPI BIOS Error (bug): Could not resolve symbol [\_TZ.ETMD], AE_NOT_FOUND

Principe : le firmware référence des objets AML qui n'existent pas dans la
table. L'outil détecte ces symboles (déclarations `External` sans définition,
appels dans le code, ou messages iASL) et injecte des stubs sûrs (Method ou
Name) dans le scope approprié, ce qui permet à iASL de recompiler la DSDT et
au noyau de l'évaluer sans AE_NOT_FOUND. La détection est générique : tout
symbole manquant d'un modèle G-series est traité, pas seulement ETMD.

Usage :
    patch_dsdt.py dsdt.dsl -o dsdt.patched.dsl
    patch_dsdt.py dsdt.dsl -o dsdt.patched.dsl --symbols _TZ.ETMD
    patch_dsdt.py dsdt.dsl -o dsdt.patched.dsl --neuter-ietm
    patch_dsdt.py dsdt.dsl -o dsdt.fix.dsl --fix-iasl-log iasl.log
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

BANNER = """/*
 * Stubs ajoutés par patch_dsdt.py (dell-g15-acpi)
 * Corrige : AE_NOT_FOUND sur des symboles référencés par le firmware Dell G-series
 * mais absents de la table (ex. \\_TZ.ETMD, appelé depuis \\_SB.IETM._OSC).
 */"""


def log(msg: str) -> None:
    print(f"[info] {msg}")


def warn(msg: str) -> None:
    print(f"[warn] {msg}", file=sys.stderr)


# ---------------------------------------------------------------------------
# Analyse ASL
# ---------------------------------------------------------------------------

def match_brace(text: str, open_idx: int) -> int:
    """Indice du '}' fermant correspondant au '{' situé à open_idx."""
    return _match_delim(text, open_idx, "{", "}")


def _match_delim(text: str, open_idx: int, open_ch: str, close_ch: str) -> int:
    """Indice du délimiteur fermant correspondant, en ignorant chaînes et commentaires."""
    depth = 0
    i = open_idx
    n = len(text)
    while i < n:
        c = text[i]
        if c == '"':  # sauter les chaînes
            i += 1
            while i < n and text[i] != '"':
                i += 2 if text[i] == "\\" else 1
        elif c == "/" and i + 1 < n and text[i + 1] == "*":  # commentaire bloc
            i = text.find("*/", i + 2)
            i = n if i == -1 else i + 1
        elif c == "/" and i + 1 < n and text[i + 1] == "/":  # commentaire ligne
            i = text.find("\n", i)
            if i == -1:
                break
        elif c == open_ch:
            depth += 1
        elif c == close_ch:
            depth -= 1
            if depth == 0:
                return i
        i += 1
    raise ValueError(f"délimiteur fermant '{close_ch}' introuvable")


def count_call_args(text: str, call_idx: int) -> int:
    """Nombre d'arguments d'un appel dont '(' est à call_idx."""
    depth = 0
    args = 0
    i = call_idx
    n = len(text)
    while i < n:
        c = text[i]
        if c == '"':
            i += 1
            while i < n and text[i] != '"':
                i += 2 if text[i] == "\\" else 1
        elif c == "(":
            depth += 1
            if depth == 1 and text[i + 1 : i + 2] == ")":
                return 0
        elif c == ")":
            depth -= 1
            if depth == 0:
                return args + 1
        elif c == "," and depth == 1:
            args += 1
        i += 1
    return args


def leaf_name(path: str) -> str:
    return path.strip("\\").split(".")[-1].strip()


def leaf_key(leaf: str) -> str:
    r"""Clé de feuille insensible au padding iASL : `WMI_` == `WMI`
    (les noms de moins de 4 caractères sont paddés avec `_`)."""
    return leaf.rstrip("_")


def normalize_path(path: str) -> str:
    r"""Normalise un chemin ASL : `\_SB_.AAC0` -> `\_SB.AAC0` (les segments
    sont paddés sur 4 caractères par le désassembleur)."""
    segs = [s.rstrip("_") for s in path.strip("\\").split(".") if s.strip()]
    return "\\" + ".".join(segs) if segs else "\\"

SCOPED_HEADERS_RE = re.compile(
    r"^\s*(Scope|Device|Processor|ThermalZone|PowerResource)\s*\(\s*(\\?[\w.]+)\s*\)"
)
DEFINITION_HEADERS_RE = re.compile(
    r"^\s*(Method|Name|OperationRegion|Field|Mutex|Event|BankField)\s*\(\s*(\\?[\w.]+)"
)
FIELD_UNIT_RE = re.compile(r"^\s*([A-Za-z_][\w]*)\s*,\s*\d+")


def definition_paths(text: str) -> dict[str, set[str]]:
    r"""Chemins complets des objets définis dans le DSL, par feuille.

    Parse ligne à ligne : empile les Scope/Device/... (avec leur profondeur
    d'accolades), résout les chemins relatifs, enregistre Name/Method/Field
    et unités de champ à leur scope courant. `\_SB_.AAC0` -> `\_SB.AAC0`.
    """
    result: dict[str, set[str]] = {}
    stack: list[str] = []
    depths: list[int] = []
    depth = 0
    pending: str | None = None

    def record(path: str, leaf: str) -> None:
        result.setdefault(leaf_key(leaf), set()).add(normalize_path(path))

    for line in text.splitlines():
        while depths and depth < depths[-1]:
            stack.pop()
            depths.pop()
        cur = stack[-1] if stack else "\\"

        def resolve(path: str) -> str:
            if path.startswith("\\"):
                return path
            return path if cur == "\\" else cur + "." + path

        m = SCOPED_HEADERS_RE.match(line)
        if m:
            pending = resolve(m.group(2))
            if "{" in line:
                stack.append(normalize_path(pending))
                depths.append(depth + line.count("{"))
                pending = None
            depth += line.count("{") - line.count("}")
            continue
        if pending is not None:
            if "{" in line:
                stack.append(normalize_path(pending))
                depths.append(depth + line.count("{"))
            pending = None
            depth += line.count("{") - line.count("}")
            continue
        m2 = DEFINITION_HEADERS_RE.match(line)
        if m2:
            record(resolve(m2.group(2)), leaf_name(m2.group(2)))
        else:
            fu = FIELD_UNIT_RE.match(line)
            if fu:
                record(resolve(fu.group(1)), fu.group(1))
        depth += line.count("{") - line.count("}")

    return result


def defined_in_dsl(text: str, leaf: str) -> bool:
    """Vrai si `leaf` est défini quelque part (Method, Name, Device, ...,
    y compris unité de champ d'un bloc Field : `IDMN,   16,`)."""
    pat = re.compile(
        r"\b(Method|Name|Device|Scope|Processor|ThermalZone|PowerResource|"
        r"OperationRegion|Field|Mutex|Event|BankField)\s*\(\s*" + re.escape(leaf) + r"\b"
    )
    if pat.search(text):
        return True
    field_unit = re.compile(r"^\s*" + re.escape(leaf) + r"\s*,\s*\d+", re.MULTILINE)
    return bool(field_unit.search(text))


# ---------------------------------------------------------------------------
# Détection des symboles manquants
# ---------------------------------------------------------------------------

PREDEFINED_ROOT_SCOPES = {"\\_SB", "\\_TZ", "\\_GPE", "\\_PR", "\\_SI"}

EXTERNAL_RE = re.compile(
    r"External\s*\(\s*(\\?[\w.]+?)\s*,\s*(\w+Obj)"
    r"\s*(?:,\s*(\d+))?\s*\)"
)


def osc_referenced_leaves(files: list[str]) -> set[str]:
    r"""Feuilles référencées dans le corps de `Method (_OSC` des tables qui
    contiennent IETM. C'est cette méthode qui avorte en AE_NOT_FOUND au
    runtime : seuls les symboles qu'elle référence ont besoin d'un stub,
    ce qui évite de stubber des externals inter-tables normales."""
    leaves: set[str] = set()
    for f in files:
        txt = Path(f).read_text(encoding="utf-8", errors="replace")
        if "IETM" not in txt:
            continue
        m = re.search(r"Method\s*\(\s*_OSC\b", txt)
        if not m:
            continue
        try:
            i = txt.index("{", m.end())
            j = match_brace(txt, i)
        except ValueError:
            continue
        for tok in re.findall(r"[A-Za-z_][\w.]*", txt[i:j]):
            leaves.add(leaf_key(tok.split(".")[-1]))
    return leaves


def symbols_from_externals(text: str, files: list[str]) -> list[dict]:
    r"""Symboles déclarés External dans les SSDT, référencés dans le corps de
    `Method (_OSC` d'une table contenant IETM, et définis nulle part au chemin
    déclaré (ni DSDT, ni SSDT) : leurs références font avorter `_OSC`
    (cas réel : \_SB.AAC0/APSV/ACRT écrits par \_SB.IETM._OSC)."""
    texts = {f: Path(f).read_text(encoding="utf-8", errors="replace") for f in files}
    others = "".join(texts.values())
    paths_by_leaf = definition_paths(text)
    for leaf, ps in definition_paths(others).items():
        paths_by_leaf.setdefault(leaf, set()).update(ps)
    osc_leaves = osc_referenced_leaves(files)
    if not osc_leaves:
        log("Aucune méthode _OSC référençant IETM dans les SSDT : passe externals-from sans effet.")
        return []
    missing = []
    seen = set()
    unstubable = {"DeviceObj", "ThermalZoneObj", "ProcessorObj", "PowerResObj"}
    for m in EXTERNAL_RE.finditer(others):
        path, kind, argc = m.group(1), m.group(2), m.group(3)
        if kind in unstubable:
            continue
        if not path.startswith("\\"):
            path = "\\" + path
        leaf = leaf_name(path)
        key = leaf_key(leaf)
        if key in seen:
            continue
        seen.add(key)
        if key not in osc_leaves:
            continue
        defined_at = paths_by_leaf.get(key, set())
        if normalize_path(path) in defined_at:
            log(f"{path} : définition trouvée ({', '.join(sorted(defined_at))}), stub ignoré")
            continue
        missing.append({"path": path, "leaf": leaf, "kind": kind, "argc": argc})
        log(f"Symbole SSDT non défini au chemin déclaré : {path} ({kind})")
    return missing


def symbols_from_iasl_log(log_text: str) -> list[str]:
    """Extraire les symboles introuvables d'un journal d'erreurs iASL."""
    syms = []
    for m in re.finditer(r"Could not resolve symbol \[(\\[^\]\s]+)\]", log_text):
        syms.append(m.group(1))
    for m in re.finditer(r"(?:Undefined|unresolved) symbol[: ]+(\\[\w.]+)", log_text):
        syms.append(m.group(1))
    return list(dict.fromkeys(syms))


TEMP_OBJECT_RE = re.compile(r"Error\s+6163\s+[^\n]*?\(\s*(\\?[\w.]+?)\s*\)")


def temporary_objects_from_iasl_log(log_text: str) -> list[str]:
    """Chemins des objets temporaires signalés par iASL (Error 6163).

    Ces objets sont créés par `Name (...)` dans une méthode et référencés
    depuis d'autres méthodes : ACPICA l'accepte à l'exécution, iASL non."""
    return list(dict.fromkeys(m.group(1) for m in TEMP_OBJECT_RE.finditer(log_text)))


CREATOR_KEYWORDS = ("Name", "OperationRegion", "Mutex", "Event", "BankField")


def find_creator(text: str, leaf: str):
    """Première définition créant `leaf` (Name, Create*Field, ...)."""
    for kw in CREATOR_KEYWORDS:
        m = re.search(r"\b" + kw + r"\s*\(\s*" + re.escape(leaf) + r"\s*,", text)
        if m:
            return kw, m
    m = re.search(
        r"\bCreate(?:Field|ByteField|WordField|DWordField|QWordField|BitField)"
        r"\s*\([^,()]*,[^,()]*,\s*" + re.escape(leaf) + r"\s*\)",
        text,
    )
    if m:
        return "CreateField", m
    return None, None


def enclosing_method(text: str, pos: int):
    """Méthode dont le corps contient `pos`, sinon None (les méthodes ne
    s'imbriquant pas, la plus proche avant `pos` suffit)."""
    for m in reversed(list(re.finditer(r"\bMethod\s*\(", text[:pos]))):
        open_idx = text.find("{", m.end(), pos + 1)
        if open_idx == -1:
            continue
        try:
            close_idx = match_brace(text, open_idx)
        except ValueError:
            continue
        if close_idx > pos:
            return m
        return None
    return None


def rewrite_object_references(text: str, old_segs: list[str], new_segs: list[str]):
    """Réécrit toute référence à l'ancien chemin de l'objet vers le nouveau
    chemin absolu (suffixes relatifs compris, du plus long au plus court)."""
    new_path = "\\" + ".".join(new_segs)
    total = 0
    for k in range(len(old_segs), 1, -1):
        tail = old_segs[-k:]
        first = tail[0]
        first_pat = "(?:" + re.escape(first) + ")_?" if first == "_SB" else re.escape(first)
        pat = re.compile(
            r"(?<![\w.])\\?" + first_pat
            + "".join(r"\." + re.escape(s) for s in tail[1:])
            + r"\b"
        )
        text, n = pat.subn(new_path, text)
        total += n
    return text, total


def stale_external_declaration_re(segs: list[str]) -> re.Pattern:
    """External obsolète : iASL rejette la déclaration d'un objet qu'il sait
    créé à l'exécution par une méthode de la table (Error 6163 pointée sur
    la ligne External elle-même)."""
    first = segs[0]
    first_pat = "(?:" + re.escape(first) + ")_?" if first == "_SB" else re.escape(first)
    body = "".join(r"\." + re.escape(s) for s in segs[1:])
    return re.compile(
        r"(?m)^[ \t]*External\s*\(\s*\\?" + first_pat + body
        + r"\s*,\s*\w+\s*\)[ \t]*(?://[^\n]*)?\n?"
    )


def fix_temporary_objects(text: str, paths: list[str]) -> str:
    """Corrige les Error 6163 : supprime les External obsolètes pointées par
    iASL, sinon déplace la définition créant l'objet hors de la méthode qui
    la contient et réécrit les références vers le chemin absolu résultant."""
    for path in paths:
        segs = path.lstrip("\\").split(".")
        segs = [s[:-1] if len(s) == 4 and s.endswith("_") else s for s in segs]
        if len(segs) < 2:
            warn(f"6163 : chemin inattendu, ignoré : {path}")
            continue
        leaf, method_leaf = segs[-1], segs[-2]

        text, n_ext = stale_external_declaration_re(segs).subn("", text)
        if n_ext:
            log(f"6163 : {n_ext} External obsolète(s) supprimé(s) : {path}")
            continue

        kw, m = find_creator(text, leaf)
        if not m:
            warn(
                f"6163 : définition de {leaf} introuvable — envoyez "
                f"grep -n '{leaf}' work/tables/dsdt.dsl pour l'analyser"
            )
            continue

        start = text.rfind("\n", 0, m.start()) + 1
        close = _match_delim(text, text.index("(", m.start()), "(", ")")
        stmt = text[start:close + 1]

        em = enclosing_method(text, start)
        em_name = None
        if em is not None:
            nm = re.match(r"Method\s*\(\s*(\w+)", text[em.start():])
            em_name = nm.group(1) if nm else None

        if em is None:
            new_segs = segs
        elif em_name == method_leaf:
            new_segs = segs[:-2] + [leaf]
        else:
            new_segs = segs

        if em is not None:
            text = text[:start] + text[close + 1:]
            ls = text.rfind("\n", 0, em.start()) + 1
            text = text[:ls] + stmt + "\n" + text[ls:]

        text, n = rewrite_object_references(text, segs, new_segs)
        log(
            f"6163 : {leaf} ({kw}) déplacé, {n} référence(s) réécrite(s) "
            f"vers \\{'.'.join(new_segs)}"
        )
    return text


# ---------------------------------------------------------------------------
# Injection de stubs
# ---------------------------------------------------------------------------

def scope_header_re(path: str) -> re.Pattern:
    r"""Regex d'un en-tête Scope correspondant au chemin donné.

    Les chemins désassemblés paddent chaque segment sur 4 caractères
    (`\_SB_`, `\_TZ_`) alors que les en-têtes du DSL écrivent `Scope (_SB)`
    ou `Scope (\_TZ)` : backslash et underscores de padding sont optionnels.
    """
    segs = [s for s in path.strip("\\").split(".") if s]
    parts = []
    for seg in segs:
        base = seg.rstrip("_")
        pad = len(seg) - len(base)
        parts.append(re.escape(base) + "_?" * pad)
    pat = r"Scope\s*\(\s*\\?" + r"\.".join(parts) + r"(?![\w.])\s*\)"
    return re.compile(pat)


def insert_into_scope(text: str, scope_path: str, block: str) -> str:
    """Insère `block` dans Scope(scope_path) existant, sinon dans le
    DefinitionBlock (avant son accolade fermante) : ajouter du code après
    ce bloc produirait un ASL invalide."""
    if scope_path != "\\":
        m = scope_header_re(scope_path).search(text)
        if m:
            open_idx = text.index("{", m.end())
            close_idx = match_brace(text, open_idx)
            return text[:close_idx] + "\n" + block + "\n" + text[close_idx:]
    idx = text.rstrip().rfind("}")
    if scope_path == "\\":
        return text[:idx] + "\n" + block + "\n" + text[idx:]
    return text[:idx] + f"\n    Scope ({scope_path})\n    {{\n{block}\n    }}\n" + text[idx:]


def parent_scope(path: str) -> str:
    return path.rsplit(".", 1)[0] if "." in path else "\\"


def stub_block(leaf: str, is_method: bool, argc: int) -> str:
    """Bloc ASL définissant un stub pour le symbole donné."""
    if is_method:
        params = f", {argc}, NotSerialized" if argc else ", 0, NotSerialized"
        return (
            f"    Method ({leaf}{params})\n    {{\n"
            f"        // Stub : valeur neutre pour éviter AE_NOT_FOUND\n"
            f"        Return (Zero)\n    }}"
        )
    return f"    Name ({leaf}, Zero)  // Stub : évite AE_NOT_FOUND"


def call_arity_range(text: str, leaf: str) -> tuple[int | None, int]:
    """Arité (min, max) des appels de `leaf` ; (None, 0) si aucun appel."""
    pat = re.compile(r"(?<!\w)" + re.escape(leaf) + r"\s*\(")
    lo: int | None = None
    hi = 0
    for m in pat.finditer(text):
        n = count_call_args(text, m.end() - 1)
        lo = n if lo is None else min(lo, n)
        hi = max(hi, n)
    return lo, hi


def pad_call_sites(text: str, leaf: str, target: int) -> str:
    """Complète chaque appel de `leaf` avec des Zero jusqu'à `target` arguments.

    iASL rejette un appel avec moins d'arguments que la méthode déclarée
    (Error 6005) : le padding garantit la recompilation quand les appels du
    BIOS utilisent des arités inégales."""
    if target <= 0:
        return text
    pat = re.compile(r"(?<!\w)" + re.escape(leaf) + r"\s*\(")
    out: list[str] = []
    last = 0
    for m in pat.finditer(text):
        i = m.end()  # juste après '('
        depth = 1
        commas = 0
        while i < len(text) and depth:
            c = text[i]
            if c == '"':
                i += 1
                while i < len(text) and text[i] != '"':
                    i += 2 if text[i] == "\\" else 1
            elif c == "(":
                depth += 1
            elif c == ")":
                depth -= 1
                if depth == 0:
                    break
            elif c == "," and depth == 1:
                commas += 1
            i += 1
        inner = text[m.end():i].strip()
        cur = 0 if (inner == "" and commas == 0) else commas + 1
        missing = target - cur
        out.append(text[last:i])
        if missing > 0:
            out.append(", Zero" * missing)
        out.append(text[i])  # ')'
        last = i + 1
    out.append(text[last:])
    return "".join(out)


def add_stubs(text: str, symbols: list[dict]) -> tuple[str, list[str]]:
    added = []
    unstubable = {"DeviceObj", "ThermalZoneObj", "ProcessorObj", "PowerResObj"}
    for sym in symbols:
        leaf = sym["leaf"]
        if defined_in_dsl(text, leaf_key(leaf)):
            log(f"{sym['path']} : déjà défini, stub ignoré")
            continue
        if sym["kind"] in unstubable:
            warn(f"{sym['path']} : type {sym['kind']}, pas de stub possible")
            continue
        lo, hi = call_arity_range(text, leaf)
        ext_argc = int(sym["argc"]) if sym.get("argc") else 0
        argc = max(ext_argc, hi)
        is_method = sym["kind"] == "MethodObj" or hi > 0 or ext_argc > 0
        if is_method and lo is not None and lo < argc:
            log(f"Appels de {leaf} à arité inégale (min {lo}, max {argc}) : padding à {argc}")
            text = pad_call_sites(text, leaf, argc)
        block = stub_block(leaf, is_method, argc)
        parent = parent_scope(sym["path"])
        if parent != "\\" and not scope_header_re(parent).search(text):
            if normalize_path(parent) in PREDEFINED_ROOT_SCOPES:
                pass
            else:
                warn(f"{sym['path']} : scope parent {parent} absent de la DSDT, stub ignoré")
                continue
        text = insert_into_scope(text, parent, block)
        added.append(sym["path"])
        log(f"Stub injecté : {sym['path']} dans {parent} ({'method ' + str(argc) + ' args' if is_method else 'name'})")
    if added:
        text = text.rstrip() + "\n\n" + BANNER + "\n"
    return text, added


# ---------------------------------------------------------------------------
# Neutralisation de \_SB.IETM._OSC (solution radicale, opt-in)
# ---------------------------------------------------------------------------

def neuter_ietm_osc(text: str) -> str:
    r"""Neutralise Method (_OSC) de \\_SB.IETM (retour buffer neutre).

    IETM peut être déclaré Scope ou Device, avec chemin absolu (`\_SB.IETM`,
    `_SB.IETM`) ou relatif (`IETM`), éventuellement en plusieurs blocs
    (dont un vide) : la méthode _OSC est cherchée dans l'union de ces blocs,
    jamais au-delà, pour ne pas neutraliser le _OSC d'un autre périphérique."""
    spans = []
    for m in re.finditer(
        r"(?:Scope|Device)\s*\(\s*(?:\\?_?SB\.)?IETM\s*\)", text, re.IGNORECASE
    ):
        try:
            open_idx = text.index("{", m.end())
        except ValueError:
            continue
        try:
            close_idx = match_brace(text, open_idx)
        except ValueError:
            continue
        spans.append((open_idx, close_idx))
    for open_idx, close_idx in spans:
        osc = re.compile(r"Method\s*\(\s*_OSC", re.IGNORECASE).search(text, open_idx, close_idx)
        if not osc:
            continue
        body_open = text.index("{", osc.end())
        body_close = match_brace(text, body_open)
        log("Neutralisation de \\_SB.IETM._OSC (retour buffer neutre)")
        body = "        // Stub : buffer neutre, _OSC exige un Buffer\n        Return (Buffer (One) { 0x00 })\n    "
        return text[: body_open + 1] + "\n" + body + text[body_close:]
    warn("Method _OSC de \\_SB.IETM introuvable dans la table : neutralisation impossible.")
    return text


# ---------------------------------------------------------------------------
# Point d'entrée
# ---------------------------------------------------------------------------

def main() -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("input", help="Fichier DSL d'entrée (dsdt.dsl décompilée)")
    p.add_argument("-o", "--output", required=True, help="Fichier DSL de sortie")
    p.add_argument("--symbols", default="", help="Symboles manquants, séparés par des virgules (ex. \\_TZ.ETMD)")
    p.add_argument("--neuter-ietm", action="store_true",
                   help="Remplace le corps de \\_SB.IETM._OSC par Return(Zero) (radical)")
    p.add_argument("--fix-iasl-log", metavar="LOG",
                   help="Corrige les symboles introuvables signalés dans un journal iASL")
    p.add_argument("--externals-from", metavar="FICHIER1,FICHIER2",
                   help="DSL de SSDT dont les External non définies reçoivent un stub")
    p.add_argument("-v", "--verbose", action="store_true")
    args = p.parse_args()

    src = Path(args.input)
    text = src.read_text(encoding="utf-8", errors="replace")
    log(f"Lecture de {src} ({len(text.splitlines())} lignes)")

    symbols: list[dict] = []

    if args.fix_iasl_log:
        log_text = Path(args.fix_iasl_log).read_text(encoding="utf-8", errors="replace")
        for path in symbols_from_iasl_log(log_text):
            leaf = leaf_name(path)
            if not defined_in_dsl(text, leaf_key(leaf)):
                symbols.append({"path": path, "leaf": leaf, "kind": "UnknownObj", "argc": None})
                log(f"Symbole iASL manquant : {path}")
        temps = temporary_objects_from_iasl_log(log_text)
        if temps:
            log(f"Objets temporaires (Error 6163) à déplacer : {len(temps)}")
            text = fix_temporary_objects(text, temps)

    if args.symbols:
        for path in [s.strip() for s in args.symbols.split(",") if s.strip()]:
            leaf = leaf_name(path)
            if not defined_in_dsl(text, leaf_key(leaf)):
                symbols.append({"path": path, "leaf": leaf, "kind": "UnknownObj", "argc": None})

    if args.externals_from:
        files = [f.strip() for f in args.externals_from.split(",") if f.strip()]
        symbols.extend(symbols_from_externals(text, files))

    if symbols:
        text, added = add_stubs(text, symbols)
        if not added:
            warn("Aucun stub n'a été ajouté.")
    else:
        log("Aucun symbole manquant détecté automatiquement.")

    if args.neuter_ietm:
        text = neuter_ietm_osc(text)

    if not symbols and not args.neuter_ietm:
        warn("Rien à corriger : la sortie est identique à l'entrée.")

    Path(args.output).write_text(text, encoding="utf-8")
    log(f"Écrit : {args.output} ({len(text.splitlines())} lignes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
