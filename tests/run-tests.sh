#!/usr/bin/env bash
#
# run-tests.sh — Tests fonctionnels de patch_dsdt.py sur une DSDT de test
# reproduisant le bug Dell G-series (\_SB.IETM._OSC / \_TZ.ETMD absents).
#
# Prérequis : python3, iasl (paquet acpica-tools).
# Usage : ./tests/run-tests.sh   (depuis la racine du dépôt)

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly ROOT
readonly PATCHER="${ROOT}/patch_dsdt.py"

pass() { printf '\033[1;32m[PASS]\033[0m %s\n' "$*"; }
fail() { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

command -v python3 >/dev/null 2>&1 || fail "python3 requis"
command -v iasl >/dev/null 2>&1 || fail "iasl requis (paquet acpica-tools)"
command -v cpio >/dev/null 2>&1 || fail "cpio requis"

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

# Archive cpio d'override factice (pour le test de apply_override)
mkdir -p "${TMP}/cpio/kernel/firmware/acpi"
printf "DSDT-FAKE-CONTENT" > "${TMP}/cpio/kernel/firmware/acpi/dsdt.aml"
(cd "${TMP}/cpio" && find kernel | cpio -H newc --create) > "${TMP}/override.img"

# DSDT de test : symbole \_TZ.ETMD déclaré mais jamais défini, appels à arité
# inégale (2 et 3 arguments) pour valider le padding automatique.
cat > "${TMP}/dsdt.dsl" <<'EOF'
DefinitionBlock ("", "DSDT", 2, "DELL  ", "G15DSDT", 0x00000001)
{
    External (\_TZ.ETMD, MethodObj)
    Scope (\_SB)
    {
        Device (IETM)
        {
            Name (_HID, "INTC1044")
            Method (_OSC, 4, NotSerialized)
            {
                Local0 = \_TZ.ETMD (Arg0, Arg1)
                If (Local0 > 0x02)
                {
                    \_TZ.ETMD (Arg0, Arg1, Arg2)
                }
                Return (Local0)
            }
        }
    }
    Scope (\_TZ)
    {
        Method (TVRT, 0, NotSerialized)
        {
            Return (0x0F)
        }
    }
}
EOF

compile() {
    iasl -p "${TMP}/$1" "${TMP}/$2" > "${TMP}/$1.log" 2>&1 || {
        cat "${TMP}/$1.log" >&2
        fail "compilation iASL de $2"
    }
    [[ -f "${TMP}/$1.aml" ]] || fail "AML non produit pour $2"
}

# --- Test 1 : détection automatique + stub + padding + recompilation ---------

python3 "${PATCHER}" "${TMP}/dsdt.dsl" -o "${TMP}/t1.dsl" --symbols '\_TZ.ETMD' \
    > "${TMP}/t1.log" 2>&1 || fail "patch_dsdt.py (--symbols)"
grep -q "Method (ETMD, 3, NotSerialized)" "${TMP}/t1.dsl" \
    || fail "stub Method(ETMD, 3) absent du résultat (test 1)"
grep -q '\\_TZ\.ETMD (Arg0, Arg1, Zero)' "${TMP}/t1.dsl" \
    || fail "padding de l'appel à 2 arguments absent (test 1)"
grep -q "Scope (\\\\_TZ)" "${TMP}/t1.dsl" \
    || fail "Scope (\\_TZ) absent (test 1)"
compile t1 t1.dsl
pass "test 1 : stub auto + padding + recompilation iASL"

# --- Test 2 : option --neuter-ietm --------------------------------------------

python3 "${PATCHER}" "${TMP}/dsdt.dsl" -o "${TMP}/t2.dsl" --neuter-ietm \
    --symbols '\_TZ.ETMD' > "${TMP}/t2.log" 2>&1 || fail "patch_dsdt.py (--neuter-ietm)"
python3 - "${TMP}/t2.dsl" <<'PYEOF' || fail "corps de _OSC non neutralisé (test 2)"
import sys
t = open(sys.argv[1]).read()
i = t.index("_OSC")
o = t.index("{", i)
depth, j = 0, o
while True:
    if t[j] == "{":
        depth += 1
    elif t[j] == "}":
        depth -= 1
        if depth == 0:
            break
    j += 1
body = t[o:j]
assert "Return (Buffer (One)" in body, body
assert "ETMD (Arg0" not in body, body
PYEOF
compile t2 t2.dsl
pass "test 2 : --neuter-ietm neutralise _OSC et recompile"

# --- Test 3 : mode --fix-iasl-log ----------------------------------------------

cat > "${TMP}/iasl.log" <<'EOF'
dsdt.dsl 10:                 Local0 = \_TZ.ETMD (Arg0, Arg1)
Error    6126 -                     syntax error, unexpected PARSEOP_NAMESEG ^

Undefined symbol: \_TZ.ETMD
EOF
python3 "${PATCHER}" "${TMP}/dsdt.dsl" -o "${TMP}/t3.dsl" \
    --fix-iasl-log "${TMP}/iasl.log" > "${TMP}/t3.log" 2>&1 \
    || fail "patch_dsdt.py (--fix-iasl-log)"
grep -q "Method (ETMD" "${TMP}/t3.dsl" \
    || fail "stub non créé depuis le journal iASL (test 3)"
compile t3 t3.dsl
pass "test 3 : stub créé depuis un journal iASL"

# --- Test 4 : idempotence (repatcher un fichier déjà patché ne double rien) ----

python3 "${PATCHER}" "${TMP}/t1.dsl" -o "${TMP}/t4.dsl" --symbols '\_TZ.ETMD' \
    > "${TMP}/t4.log" 2>&1 || fail "patch_dsdt.py (2e passage)"
[[ "$(grep -c "Method (ETMD" "${TMP}/t4.dsl")" -eq 1 ]] \
    || fail "stub dupliqué au second passage (test 4)"
compile t4 t4.dsl
pass "test 4 : idempotence du patch"

# --- Test 5 : table SANS Scope (\_TZ) — le stub doit rester dans le block ------

sed '/^    Scope (\\_TZ)$/,/^    }$/d' "${TMP}/dsdt.dsl" > "${TMP}/t5-in.dsl"
grep -q "Scope (\\\\_TZ)" "${TMP}/t5-in.dsl" \
    && fail "le fixture du test 5 contient encore Scope (\\_TZ)"
python3 "${PATCHER}" "${TMP}/t5-in.dsl" -o "${TMP}/t5.dsl" --symbols '\_TZ.ETMD' \
    > "${TMP}/t5.log" 2>&1 || fail "patch_dsdt.py (sans Scope \\_TZ)"
python3 - "${TMP}/t5.dsl" <<'PYEOF' || fail "stub placé hors DefinitionBlock (test 5)"
import sys
t = open(sys.argv[1]).read()
last_brace = t.rstrip().rfind("}")
assert "Scope (\\_TZ)" in t[:last_brace], "Scope (\\_TZ) hors DefinitionBlock"
PYEOF
compile t5 t5.dsl
pass "test 5 : stub inséré dans le DefinitionBlock quand Scope (\\_TZ) est absent"

# --- Test 6 : apply_override — override EN TÊTE d'initrd et idempotence --------

bash -c '
    set -euo pipefail
    source "'"${ROOT}"'/dell-g15-acpi-fix.sh"
    base="'"${TMP}"'/initrd-base"
    printf "INITRD-PRISTINE-CONTENT" > "'"${TMP}"'/initrd"
    cp "'"${TMP}"'/initrd" "'"${TMP}"'/initrd.bak-acpi-fix"
    cp "'"${TMP}"'/initrd" "${base}"
    apply_override "'"${TMP}"'/override.img" "'"${TMP}"'/initrd" "'"${TMP}"'/initrd.bak-acpi-fix"
    apply_override "'"${TMP}"'/override.img" "'"${TMP}"'/initrd" "'"${TMP}"'/initrd.bak-acpi-fix"
' || fail "apply_override en échec (test 6)"
cmp -s <(head -c "$(wc -c < "${TMP}/override.img")" "${TMP}/initrd") "${TMP}/override.img" \
    || fail "l'override n'est pas en tête de l'initrd (test 6)"
grep -qa "INITRD-PRISTINE-CONTENT" "${TMP}/initrd" \
    || fail "contenu d'origine perdu (test 6)"
expected=$(( $(wc -c < "${TMP}/override.img") + $(wc -c < "${TMP}/initrd-base") ))
actual=$(wc -c < "${TMP}/initrd")
[[ "${actual}" -eq "${expected}" ]] \
    || fail "initrd non idempotent (doublon après 2e install) (test 6)"
pass "test 6 : override en tête d'initrd, contenu d'origine intact, idempotent"

# --- Test 7 : Error 6163 — objets temporaires déplacés hors de leur méthode ----

cat > "${TMP}/t7-in.dsl" <<'EOF'
DefinitionBlock ("", "DSDT", 2, "DELL  ", "G15DSDT", 0x00000001)
{
    Scope (\_SB)
    {
        Device (ECDV)
        {
            Name (_HID, "PNP0C09")
            Method (CMFC, 2, NotSerialized)
            {
                Name (DLPN, 0x00)
                Name (EBID, 0x00)
                Name (IDMN, 0x00)
                Name (IDPC, 0x00)
                Store (0x01, DLPN)
            }
            Method (GTK, 0, NotSerialized)
            {
                Return (\_SB.ECDV.CMFC.DLPN)
            }
            Method (GT2, 0, NotSerialized)
            {
                Return (CMFC.DLPN + \_SB.ECDV.CMFC.EBID)
            }
        }
    }
}
EOF
cat > "${TMP}/t7.log" <<'EOF'
Error    6163 -                Object is created temporarily in another method and cannot be accessed ^  (_SB_.ECDV.CMFC.DLPN)
Error    6163 -                Object is created temporarily in another method and cannot be accessed ^  (_SB_.ECDV.CMFC.EBID)
Error    6163 -                Object is created temporarily in another method and cannot be accessed ^  (_SB_.ECDV.CMFC.IDMN)
Error    6163 -                Object is created temporarily in another method and cannot be accessed ^  (_SB_.ECDV.CMFC.IDPC)
EOF
python3 "${PATCHER}" "${TMP}/t7-in.dsl" -o "${TMP}/t7.dsl" \
    --fix-iasl-log "${TMP}/t7.log" > "${TMP}/t7.patch.log" 2>&1 \
    || fail "patch_dsdt.py (--fix-iasl-log, Error 6163)"
! grep -q "CMFC\.DLPN\|CMFC\.EBID\|CMFC\.IDMN\|CMFC\.IDPC" "${TMP}/t7.dsl" \
    || fail "références 6163 non réécrites (test 7)"
python3 - "${TMP}/t7.dsl" <<'PYEOF' || fail "Name non déplacés hors de CMFC (test 7)"
import re, sys
t = open(sys.argv[1]).read()
m = re.search(r"Method\s*\(\s*CMFC[^)]*\)\s*\{", t)
o = t.rindex("{", m.start(), m.end())
depth, j = 0, o
while True:
    if t[j] == "{":
        depth += 1
    elif t[j] == "}":
        depth -= 1
        if depth == 0:
            break
    j += 1
body = t[o:j]
for n in ("DLPN", "EBID", "IDMN", "IDPC"):
    assert f"Name ({n}" not in body, f"{n} encore dans CMFC"
PYEOF
compile t7 t7.dsl
pass "test 7 : objets temporaires 6163 déplacés et recompilation iASL"


# --- Test 8 : Error 6163 réelle — créateur dans une méthode interne d'un ----
# scope CMFC (structure Dell G15 5511 réelle : \_SB.PC00.LPCB.ECDV.CMFC),
# avec une méthode homonyme CMFC ailleurs pour piéger la recherche naive.

cat > "${TMP}/t8-in.dsl" <<'EOF'
DefinitionBlock ("", "DSDT", 2, "DELL  ", "G15DSDT", 0x00000001)
{
    Scope (\_SB)
    {
        Device (PC00)
        {
            Name (_HID, "PNP0A08")
            Device (LPCB)
            {
                Name (_HID, "PNP0C01")
                Device (ECDV)
                {
                    Name (_HID, "PNP0C09")
                    Device (CMFC)
                    {
                        Name (_HID, "ABC00000")
                        Method (XMFR, 2, NotSerialized)
                        {
                            Name (DLPN, 0x00)
                            Name (EBID, 0x00)
                            Name (IDMN, 0x00)
                            Name (IDPC, 0x00)
                            Store (0x01, DLPN)
                        }
                    }
                    Method (GTK, 0, NotSerialized)
                    {
                        Return (\_SB.PC00.LPCB.ECDV.CMFC.DLPN)
                    }
                    Method (GT2, 0, NotSerialized)
                    {
                        Return (CMFC.EBID + \PC00.LPCB.ECDV.CMFC.IDMN)
                    }
                }
            }
        }
    }
    Method (CMFC, 1, NotSerialized)
    {
        Return (0x00)
    }
}
EOF
cat > "${TMP}/t8.log" <<'EOF'
Error    6163 -                Object is created temporarily in another method and cannot be accessed ^  (_SB_.PC00.LPCB.ECDV.CMFC.DLPN)
Error    6163 -                Object is created temporarily in another method and cannot be accessed ^  (_SB_.PC00.LPCB.ECDV.CMFC.EBID)
Error    6163 -                Object is created temporarily in another method and cannot be accessed ^  (_SB_.PC00.LPCB.ECDV.CMFC.IDMN)
Error    6163 -                Object is created temporarily in another method and cannot be accessed ^  (_SB_.PC00.LPCB.ECDV.CMFC.IDPC)
EOF
python3 "${PATCHER}" "${TMP}/t8-in.dsl" -o "${TMP}/t8.dsl" \
    --fix-iasl-log "${TMP}/t8.log" > "${TMP}/t8.patch.log" 2>&1 \
    || fail "patch_dsdt.py (--fix-iasl-log, structure réelle 6163)"
! grep -Eq '(^|[^_A-Za-z0-9.\\])CMFC\.(DLPN|EBID|IDMN|IDPC)' "${TMP}/t8.dsl" \
    || fail "références 6163 relatives non réécrites (test 8)"
python3 - "${TMP}/t8.dsl" <<'PYEOF' || fail "Name non sortis de XMFR (test 8)"
import re, sys
t = open(sys.argv[1]).read()
m = re.search(r"Method\s*\(\s*XMFR[^)]*\)\s*\{", t)
o = t.rindex("{", m.start(), m.end())
depth, j = 0, o
while True:
    if t[j] == "{":
        depth += 1
    elif t[j] == "}":
        depth -= 1
        if depth == 0:
            break
    j += 1
body = t[o:j]
for n in ("DLPN", "EBID", "IDMN", "IDPC"):
    assert f"Name ({n}" not in body, f"{n} encore dans XMFR"
scope = re.search(r"Device\s*\(\s*CMFC[^)]*\)\s*\{", t)
assert scope, "Device (CMFC) disparu"
o = t.rindex("{", scope.start(), scope.end())
depth, j = 0, o
while True:
    if t[j] == "{":
        depth += 1
    elif t[j] == "}":
        depth -= 1
        if depth == 0:
            break
    j += 1
scbody = t[o:j]
for n in ("DLPN", "EBID", "IDMN", "IDPC"):
    assert f"Name ({n}" in scbody, f"{n} absent du device CMFC"
PYEOF
compile t8 t8.dsl
pass "test 8 : structure réelle 6163 (scope CMFC + méthode interne) corrigée"


# --- Test 9 : Error 6163 — créateurs Create*Field dans la méthode CMFC ------

cat > "${TMP}/t9-in.dsl" <<'EOF'
DefinitionBlock ("", "DSDT", 2, "DELL  ", "G15DSDT", 0x00000001)
{
    Scope (\_SB)
    {
        Device (ECDV)
        {
            Name (_HID, "PNP0C09")
            Name (EBUF, Buffer (0x20) {})
            Method (CMFC, 2, NotSerialized)
            {
                CreateDWordField (EBUF, 0x00, DLPN)
                CreateDWordField (EBUF, 0x04, EBID)
                CreateDWordField (EBUF, 0x08, IDMN)
                CreateDWordField (EBUF, 0x0C, IDPC)
                Store (0x01, DLPN)
            }
            Method (GTK, 0, NotSerialized)
            {
                Return (\_SB.ECDV.CMFC.DLPN)
            }
            Method (GT2, 0, NotSerialized)
            {
                Return (CMFC.DLPN + \_SB.ECDV.CMFC.EBID)
            }
        }
    }
}
EOF
cat > "${TMP}/t9.log" <<'EOF'
Error    6163 -                Object is created temporarily in another method and cannot be accessed ^  (_SB_.ECDV.CMFC.DLPN)
Error    6163 -                Object is created temporarily in another method and cannot be accessed ^  (_SB_.ECDV.CMFC.EBID)
Error    6163 -                Object is created temporarily in another method and cannot be accessed ^  (_SB_.ECDV.CMFC.IDMN)
Error    6163 -                Object is created temporarily in another method and cannot be accessed ^  (_SB_.ECDV.CMFC.IDPC)
EOF
python3 "${PATCHER}" "${TMP}/t9-in.dsl" -o "${TMP}/t9.dsl" \
    --fix-iasl-log "${TMP}/t9.log" > "${TMP}/t9.patch.log" 2>&1 \
    || fail "patch_dsdt.py (--fix-iasl-log, Create*Field 6163)"
grep -q "CreateDWordField (EBUF, 0x00, DLPN)" "${TMP}/t9.dsl" \
    || fail "Create*Field non déplacés (test 9)"
! grep -Eq '(^|[^_A-Za-z0-9.\\])CMFC\.(DLPN|EBID|IDMN|IDPC)' "${TMP}/t9.dsl" \
    || fail "références Create*Field non réécrites (test 9)"
compile t9 t9.dsl
pass "test 9 : créateurs Create*Field déplacés et recompilation iASL"


# --- Test 10 : Error 6163 sur les External elles-mêmes (cas réel G15 5511) ---
# Les objets sont créés à l'exécution par la méthode CMFC (Field interne
# rehoisé par le désassembleur) ; iASL rejette les External qui les
# déclarent : elles doivent être supprimées.

cat > "${TMP}/t10-in.dsl" <<'EOF'
DefinitionBlock ("", "DSDT", 2, "DELL  ", "G15DSDT", 0x00000001)
{
    External (_SB_.PC00.LPCB.ECDV.CMFC.DLPN, UnknownObj)
    External (_SB_.PC00.LPCB.ECDV.CMFC.EBID, UnknownObj)
    External (_SB_.PC00.LPCB.ECDV.CMFC.IDMN, UnknownObj)
    External (_SB_.PC00.LPCB.ECDV.CMFC.IDPC, UnknownObj)
    External (IDMN, IntObj)
    External (IDPC, IntObj)
    External (EBID, IntObj)
    External (DLPN, IntObj)
    OperationRegion (DSMP, SystemMemory, 0x67CC0000, 0x030D)
    Field (DSMP, AnyAcc, Lock, Preserve)
    {
        DSPH,   32,
        IDMN,   16,
        IDPC,   16,
        DLPN,   40,
        EBID,   8
    }
    Scope (\_SB)
    {
        Device (PC00)
        {
            Name (_HID, "PNP0A08")
            Device (LPCB)
            {
                Name (_HID, "PNP0C01")
                Device (ECDV)
                {
                    Name (_HID, "PNP0C09")
                    Method (CMFC, 4, Serialized)
                    {
                        Name (RTVL, Package (0x04) { Zero, Zero, Zero, Zero })
                        RTVL [One] = IDMN
                        RTVL [0x02] = (DLPN >> 0x08)
                        RTVL [0x03] = EBID
                    }
                }
            }
        }
    }
}
EOF
cat > "${TMP}/t10.log" <<'EOF'
Error    6163 -                Object is created temporarily in another method and cannot be accessed ^  (_SB_.PC00.LPCB.ECDV.CMFC.DLPN)
Error    6163 -                Object is created temporarily in another method and cannot be accessed ^  (_SB_.PC00.LPCB.ECDV.CMFC.EBID)
Error    6163 -                Object is created temporarily in another method and cannot be accessed ^  (_SB_.PC00.LPCB.ECDV.CMFC.IDMN)
Error    6163 -                Object is created temporarily in another method and cannot be accessed ^  (_SB_.PC00.LPCB.ECDV.CMFC.IDPC)
EOF
python3 "${PATCHER}" "${TMP}/t10-in.dsl" -o "${TMP}/t10.dsl" \
    --fix-iasl-log "${TMP}/t10.log" > "${TMP}/t10.patch.log" 2>&1 \
    || fail "patch_dsdt.py (--fix-iasl-log, External obsolètes)"
! grep -q "External (_SB_.PC00.LPCB.ECDV.CMFC." "${TMP}/t10.dsl" \
    || fail "External obsolètes non supprimées (test 10)"
grep -q "External (IDMN, IntObj)" "${TMP}/t10.dsl" \
    || fail "External courtes supprimées par erreur (test 10)"
compile t10 t10.dsl
pass "test 10 : External obsolètes supprimées et recompilation iASL"


# --- Test 11 : neutralisation de _OSC avec chemin \\_SB.IETM et leurres -----

cat > "${TMP}/t11-in.dsl" <<'EOF'
DefinitionBlock ("", "DSDT", 2, "DELL  ", "G15DSDT", 0x00000001)
{
    Scope (\_SB)
    {
        Device (PC00)
        {
            Name (_HID, "PNP0A08")
            Method (_OSC, 4, NotSerialized)
            {
                Return (Buffer (One) { 0x01 })
            }
        }
        Device (\_SB.IETM)
        {
            Name (_HID, "INTC1044")
            Method (_OSC, 4, NotSerialized)
            {
                Return (\_SB.PC00.LPCB.ECDV.CMFC.DLPN)
            }
        }
    }
    Scope (\_SB.IETM)
    {
    }
}
EOF
cat > "${TMP}/t11.log" <<'EOF'
Error    6163 - x ^  (_SB_.PC00.LPCB.ECDV.CMFC.DLPN)
EOF
python3 "${PATCHER}" "${TMP}/t11-in.dsl" -o "${TMP}/t11.dsl" \
    --neuter-ietm --fix-iasl-log "${TMP}/t11.log" > "${TMP}/t11.patch.log" 2>&1 \
    || fail "patch_dsdt.py (--neuter-ietm, Device \\_SB.IETM)"
grep -q "Return (Buffer (One) { 0x00 })" "${TMP}/t11.dsl" \
    || fail "_OSC de IETM non neutralisé (test 11)"
[[ "$(grep -c "Return (Buffer (One) { 0x00 })" "${TMP}/t11.dsl")" -eq 1 ]] \
    || fail "plusieurs _OSC neutralisés (test 11)"
grep -q "Return (Buffer (One) { 0x01 })" "${TMP}/t11.dsl" \
    || fail "le _OSC de PC00 a été altéré (test 11)"
python3 - "${TMP}/t11.dsl" <<'PYEOF2' || fail "mauvais _OSC neutralisé (test 11)"
import re, sys
t = open(sys.argv[1]).read()
pc = re.search(r"Device\s*\(\s*PC00[^)]*\)\s*\{", t)
o = t.rindex("{", pc.start(), pc.end())
depth, j = 0, o
while True:
    if t[j] == "{":
        depth += 1
    elif t[j] == "}":
        depth -= 1
        if depth == 0:
            break
    j += 1
assert "0x00" not in t[o:j], "le stub a atterri dans PC00"
PYEOF2
python3 - "${TMP}/t11.patch.log" <<'PYEOF' || fail "Neutralisation non confirmée dans le journal (test 11)"
import sys
log = open(sys.argv[1]).read()
assert "Neutralisation de" in log, log
assert "neutralisation impossible" not in log, log
PYEOF
compile t11 t11.dsl
pass "test 11 : _OSC de \\_SB.IETM neutralisé, leurres intacts"


# --- Test 12 : IETM défini dans une SSDT — neutralisation + override multi-tables

cat > "${TMP}/t12-ssdt.dsl" <<'EOF'
DefinitionBlock ("", "SSDT", 2, "DELL  ", "IetmAcm", 0x00001000)
{
    External (_SB_.PC00.LPCB.ECDV.CMFC.DLPN, UnknownObj)
    Scope (\_SB)
    {
        Device (IETM)
        {
            Name (_HID, "INTC1044")
            Method (_OSC, 4, Serialized)
            {
                Return (\_SB.PC00.LPCB.ECDV.CMFC.DLPN)
            }
        }
    }
}
EOF
mkdir -p "${TMP}/work/tables" "${TMP}/work/patched" "${TMP}/work/build"
cp "${TMP}/t12-ssdt.dsl" "${TMP}/work/tables/ssdt3.dsl"
printf 'DefinitionBlock ("", "DSDT", 2, "DELL  ", "G15DSDT", 0x00000001)\n{\n}\n' \
    > "${TMP}/work/patched/dsdt.dsl"
iasl -p "${TMP}/work/build/dsdt" "${TMP}/work/patched/dsdt.dsl" >/dev/null 2>&1 \
    || fail "compilation DSDT factice (test 12)"
bash -c '
    set -euo pipefail
    export DELL_G15_ACPI_WORKDIR="'"${TMP}"'/work"
    source "'"${ROOT}"'/dell-g15-acpi-fix.sh"
    neuter_ssdt_ietm
    mkdir -p "'"${TMP}"'/work/build/cpio/kernel/firmware/acpi"
    collect_override_tables "'"${TMP}"'/work/build/cpio"
' || fail "neuter_ssdt_ietm / collect_override_tables (test 12)"
[[ -s "${TMP}/work/patched/ssdt3.aml" ]] \
    || fail "ssdt3.aml non produit (test 12)"
grep -q "Return (Buffer (One) { 0x00 })" "${TMP}/work/patched/ssdt3.dsl" \
    || fail "_OSC de la SSDT non neutralisé (test 12)"
[[ -s "${TMP}/work/build/cpio/kernel/firmware/acpi/ssdt3.aml" ]] \
    || fail "ssdt3.aml absent du cpio (test 12)"
[[ -s "${TMP}/work/build/cpio/kernel/firmware/acpi/dsdt.aml" ]] \
    || fail "dsdt.aml absent du cpio (test 12)"
pass "test 12 : IETM en SSDT — _OSC neutralisé et override multi-tables"


# --- Test 13 : stubs des symboles SSDT déclarés External mais définis nulle part ---

mkdir -p "${TMP}/t13"
cat > "${TMP}/t13/dsdt.dsl" <<'EOF'
DefinitionBlock ("", "DSDT", 2, "DELL  ", "G15DSDT", 0x00000001)
{
    Scope (\_SB)
    {
        Device (IETM)
        {
            Name (_HID, "INTC1040")
        }
    }
}
EOF
cat > "${TMP}/t13/ssdt3.dsl" <<'EOF'
DefinitionBlock ("", "SSDT", 2, "DptfTb", "DptfTabl", 0x00001000)
{
    External (\_SB_.IETM, DeviceObj)
    External (\_SB_.AAC0, IntObj)
    External (\_SB_.APSV, IntObj)
    External (\_SB_.ACRT, IntObj)
    External (\_SB_.ETMD, IntObj)
    External (\_TZ_.ETMD, IntObj)
    Scope (\_SB)
    {
        Device (IETM)
        {
            Method (_OSC, 4, Serialized)
            {
                \_SB.AAC0 = One
                \_SB.APSV = 0x6E
                \_SB.ACRT = 0xD2
                \_TZ.ETMD = One
                Return (Arg3)
            }
        }
    }
    Scope (\_TZ)
    {
        Method (TZUP, 0)
        {
            \_TZ.ETMD = One
        }
    }
}
EOF
mkdir -p "${TMP}/t13/patched"
python3 "${ROOT}/patch_dsdt.py" "${TMP}/t13/dsdt.dsl" -o "${TMP}/t13/patched/dsdt.dsl" \
    --externals-from "${TMP}/t13/ssdt3.dsl" \
    || fail "patch --externals-from (test 13)"
grep -q "Name (AAC0" "${TMP}/t13/patched/dsdt.dsl" \
    || fail "stub AAC0 absent (test 13)"
grep -q "Name (APSV" "${TMP}/t13/patched/dsdt.dsl" \
    || fail "stub APSV absent (test 13)"
grep -q "Name (ACRT" "${TMP}/t13/patched/dsdt.dsl" \
    || fail "stub ACRT absent (test 13)"
grep -q "Name (ETMD" "${TMP}/t13/patched/dsdt.dsl" \
    || fail "stub ETMD absent (test 13)"
grep -q "Name (IETM" "${TMP}/t13/patched/dsdt.dsl" \
    && fail "symbole défini dans la DSDT réinjecté (test 13)"
scope_line=$(grep -n 'Scope (\\_SB)' "${TMP}/t13/patched/dsdt.dsl" | head -1 | cut -d: -f1)
stub_line=$(grep -n 'Name (AAC0' "${TMP}/t13/patched/dsdt.dsl" | head -1 | cut -d: -f1)
if [[ -z "${scope_line}" || -z "${stub_line}" || "${stub_line}" -le "${scope_line}" ]]; then
    fail "stub AAC0 hors de Scope (_SB) (test 13)"
fi
iasl -p "${TMP}/t13/patched/dsdt" "${TMP}/t13/patched/dsdt.dsl" >/dev/null 2>&1 \
    || fail "compilation avec stubs SSDT (test 13)"
pass "test 13 : stubs des symboles SSDT non définis (--externals-from)"


# --- Test 14 : externals SSDT sans backslash initial (forme réelle iASL) -------

mkdir -p "${TMP}/t14"
cat > "${TMP}/t14/dsdt.dsl" <<'EOF'
DefinitionBlock ("", "DSDT", 2, "DELL  ", "G15DSDT", 0x00000001)
{
    Scope (\_SB)
    {
        Device (IETM)
        {
            Name (_HID, "INTC1040")
        }
    }
}
EOF
cat > "${TMP}/t14/ssdt3.dsl" <<'EOF'
DefinitionBlock ("", "SSDT", 2, "DptfTb", "DptfTabl", 0x00001000)
{
    External (_SB_.IETM, DeviceObj)
    External (_SB_.AAC0, IntObj)
    External (DDDR, IntObj)
    External (CHGE, FieldUnitObj)
    External (_SB_.TPWR, DeviceObj)
    External (_TZ_.TZ00, ThermalZoneObj)
    Scope (\_SB)
    {
        Device (IETM)
        {
            Method (_OSC, 4, Serialized)
            {
                \_SB.AAC0 = One
                DDDR = One
                CHGE = One
                Return (Arg3)
            }
        }
    }
}
EOF
cat > "${TMP}/t14/ssdt7.dsl" <<'EOF'
DefinitionBlock ("", "SSDT", 2, "DptfTb", "DptfTab7", 0x00001000)
{
    Scope (\_SB)
    {
        Device (TPWR)
        {
            Name (_HID, "INT33A2")
        }
    }
}
EOF
mkdir -p "${TMP}/t14/patched"
python3 "${ROOT}/patch_dsdt.py" "${TMP}/t14/dsdt.dsl" -o "${TMP}/t14/patched/dsdt.dsl" \
    --externals-from "${TMP}/t14/ssdt3.dsl,${TMP}/t14/ssdt7.dsl" \
    || fail "patch --externals-from sans backslash (test 14)"
grep -q "Name (AAC0" "${TMP}/t14/patched/dsdt.dsl" \
    || fail "stub AAC0 absent (test 14)"
grep -q "Name (DDDR" "${TMP}/t14/patched/dsdt.dsl" \
    || fail "stub DDDR absent (test 14)"
grep -q "Name (CHGE" "${TMP}/t14/patched/dsdt.dsl" \
    || fail "stub CHGE absent (test 14)"
grep -q "Name (TPWR" "${TMP}/t14/patched/dsdt.dsl" \
    && fail "TPWR défini dans une autre SSDT a reçu un stub (test 14)"
grep -q "Name (IETM" "${TMP}/t14/patched/dsdt.dsl" \
    && fail "IETM défini dans la DSDT a reçu un stub (test 14)"
scope_line=$(grep -n 'Scope (\\_SB)' "${TMP}/t14/patched/dsdt.dsl" | head -1 | cut -d: -f1)
stub_line=$(grep -n 'Name (AAC0' "${TMP}/t14/patched/dsdt.dsl" | head -1 | cut -d: -f1)
if [[ -z "${scope_line}" || -z "${stub_line}" || "${stub_line}" -le "${scope_line}" ]]; then
    fail "stub AAC0 hors de Scope (_SB) (test 14)"
fi
iasl -p "${TMP}/t14/patched/dsdt" "${TMP}/t14/patched/dsdt.dsl" >/dev/null 2>&1 \
    || fail "compilation avec externals sans backslash (test 14)"
pass "test 14 : externals SSDT sans backslash, stubs aux bons endroits"


# --- Test 15 : cmd_patch de bout en bout (liste SSDT jointe par des virgules) --

mkdir -p "${TMP}/t15/work/tables" "${TMP}/t15/work/patched"
cp "${TMP}/t14/dsdt.dsl" "${TMP}/t15/work/tables/dsdt.dsl"
cp "${TMP}/t14/ssdt3.dsl" "${TMP}/t15/work/tables/ssdt3.dsl"
cp "${TMP}/t14/ssdt7.dsl" "${TMP}/t15/work/tables/ssdt7.dsl"
cat > "${TMP}/t15/work/diagnostic.txt" <<'EOF'
kernel: ACPI Error: Aborting method \_SB.IETM._OSC due to previous error (AE_NOT_FOUND) (psparse-543)
kernel: ACPI BIOS Error (bug): Could not resolve symbol [\_TZ.ETMD], AE_NOT_FOUND (psargs-365)
EOF
bash -c '
    set -euo pipefail
    export DELL_G15_ACPI_WORKDIR="'"${TMP}"'/t15/work"
    source "'"${ROOT}"'/dell-g15-acpi-fix.sh"
    cmd_patch
' > "${TMP}/t15/cmd.log" 2>&1 || { cat "${TMP}/t15/cmd.log"; fail "cmd_patch (test 15)"; }
grep -q "Name (AAC0" "${TMP}/t15/work/patched/dsdt.dsl" \
    || fail "stub AAC0 absent via cmd_patch (test 15)"
grep -q "Name (ETMD" "${TMP}/t15/work/patched/dsdt.dsl" \
    || fail "stub ETMD absent via cmd_patch (test 15)"
iasl -p "${TMP}/t15/work/patched/dsdt" "${TMP}/t15/work/patched/dsdt.dsl" >/dev/null 2>&1 \
    || fail "compilation après cmd_patch (test 15)"
pass "test 15 : cmd_patch complet — diagnostic, externals-from, neuter-ietm"


# --- Test 16 : vérification au chemin déclaré + scope parent absent ------------

mkdir -p "${TMP}/t16"
cat > "${TMP}/t16/dsdt.dsl" <<'EOF'
DefinitionBlock ("", "DSDT", 2, "DELL  ", "G15DSDT", 0x00000001)
{
    Scope (\_SB)
    {
        Device (IETM)
        {
            Name (_HID, "INTC1040")
        }
    }
}
EOF
cat > "${TMP}/t16/ssdt3.dsl" <<'EOF'
DefinitionBlock ("", "SSDT", 2, "DptfTb", "DptfTabl", 0x00001000)
{
    External (_SB_.IETM, DeviceObj)
    External (_SB_.AAC0, IntObj)
    External (_SB_.PC00.PAUD.PUAM, MethodObj)
    Scope (\_SB)
    {
        Device (IETM)
        {
            Method (_OSC, 4, Serialized)
            {
                \_SB.AAC0 = One
                \_SB.PC00.PAUD.PUAM (One)
                Return (Arg3)
            }
        }
        Device (DPTF)
        {
            Name (AAC0, 0x05)
        }
    }
}
EOF
mkdir -p "${TMP}/t16/patched"
python3 "${ROOT}/patch_dsdt.py" "${TMP}/t16/dsdt.dsl" -o "${TMP}/t16/patched/dsdt.dsl" \
    --externals-from "${TMP}/t16/ssdt3.dsl" \
    || fail "patch --externals-from chemin déclaré (test 16)"
scope_line=$(grep -n 'Scope (\\_SB)' "${TMP}/t16/patched/dsdt.dsl" | head -1 | cut -d: -f1)
stub_line=$(grep -n 'Name (AAC0' "${TMP}/t16/patched/dsdt.dsl" | head -1 | cut -d: -f1)
if [[ -z "${scope_line}" || -z "${stub_line}" || "${stub_line}" -le "${scope_line}" ]]; then
    fail "AAC0 défini dans un autre scope n'a pas reçu de stub en _SB (test 16)"
fi
grep -q "Name (PUAM" "${TMP}/t16/patched/dsdt.dsl" \
    && fail "stub créé pour un scope parent absent (test 16)"
iasl -p "${TMP}/t16/patched/dsdt" "${TMP}/t16/patched/dsdt.dsl" >/dev/null 2>&1 \
    || fail "compilation chemin déclaré (test 16)"
pass "test 16 : chemin déclaré strict, scope parent absent ignoré"

# --- Test 17 : bypass-dptf — blacklist idempotent -----------------------------

mkdir -p "${TMP}/t17/modprobe.d"
bash -c '
    set -euo pipefail
    export DELL_G15_ACPI_MODPROBE_DIR="'"${TMP}"'/t17/modprobe.d"
    source "'"${ROOT}"'/dell-g15-acpi-fix.sh"
    cmd_bypass_dptf > /dev/null
    cmd_bypass_dptf > /dev/null
' || fail "cmd_bypass_dptf (test 17)"
grep -q '^blacklist int3400_thermal$' "${TMP}/t17/modprobe.d/dptf-quiet.conf" \
    || fail "fichier de blacklist absent ou incorrect (test 17)"
[[ "$(grep -c '^blacklist int3400_thermal$' "${TMP}/t17/modprobe.d/dptf-quiet.conf")" -eq 1 ]] \
    || fail "blacklist dupliqué au second passage (test 17)"
pass "test 17 : bypass-dptf installe un blacklist idempotent"


# --- Test 18 : check_secure_boot — alerte quand Secure Boot est actif --------

mkdir -p "${TMP}/t18/bin"
cat > "${TMP}/t18/bin/mokutil" <<'EOF'
#!/bin/sh
echo "SecureBoot enabled"
EOF
chmod +x "${TMP}/t18/bin/mokutil"
bash -c '
    set -euo pipefail
    export PATH="'"${TMP}"'/t18/bin:${PATH}"
    source "'"${ROOT}"'/dell-g15-acpi-fix.sh"
    if check_secure_boot; then
        echo "SECURE_BOOT_PASSED"
    else
        echo "SECURE_BOOT_WARNED"
    fi
' > "${TMP}/t18/out.txt" 2>&1
grep -q "SECURE_BOOT_WARNED" "${TMP}/t18/out.txt" \
    || fail "Secure Boot actif non détecté (test 18)"
grep -q "bypass-dptf" "${TMP}/t18/out.txt" \
    || fail "l\u2019alerte ne propose pas bypass-dptf (test 18)"
pass "test 18 : check_secure_boot avertit et oriente vers bypass-dptf"


# --- Test 19 : disk-health — verdict contrôleur défaillant (bout en bout) -----

mkdir -p "${TMP}/t19/bin" "${TMP}/t19/dev"
cat > "${TMP}/t19/bin/smartctl" <<'EOF'
#!/bin/sh
cat <<'SMART'
Model Number:                       OM3PGP4-AD NVMe KDI 512GB
Firmware Version:                   41300004
Critical Warning:                   0x00
Available Spare:                    100%
Available Spare Threshold:          50%
Percentage Used:                    16%
Media and Data Integrity Errors:    1 221
SMART
EOF
cat > "${TMP}/t19/bin/dmesg" <<'EOF'
#!/bin/sh
echo "[   64.289917] nvme nvme0: resetting controller due to persistent internal error"
echo "[  666.443217] nvme nvme0: resetting controller due to persistent internal error"
echo "unrelated line"
EOF
chmod +x "${TMP}/t19/bin/smartctl" "${TMP}/t19/bin/dmesg"
touch "${TMP}/t19/dev/nvme0"
bash -c '
    set -euo pipefail
    export PATH="'"${TMP}"'/t19/bin:${PATH}"
    export DELL_G15_ACPI_NVME_DEV="'"${TMP}"'/t19/dev/nvme0"
    source "'"${ROOT}"'/dell-g15-acpi-fix.sh"
    disk_verdict 3 1221 100
' > "${TMP}/t19/v.txt"
grep -q "CONTROLLER_FAULT" "${TMP}/t19/v.txt" || fail "disk_verdict ne détecte pas le défaut contrôleur (test 19)"
bash -c '
    set -euo pipefail
    export PATH="'"${TMP}"'/t19/bin:${PATH}"
    export DELL_G15_ACPI_NVME_DEV="'"${TMP}"'/t19/dev/nvme0"
    source "'"${ROOT}"'/dell-g15-acpi-fix.sh"
    cmd_disk_health
' > "${TMP}/t19/out.txt" 2>&1
grep -q "Resets contrôleur (boot)   : 2" "${TMP}/t19/out.txt" \
    || fail "comptage des resets incorrect (test 19)"
grep -q "Media and Data Integrity   : 1221" "${TMP}/t19/out.txt" \
    || fail "parsing du compteur média incorrect (test 19)"
grep -q "garantie Dell" "${TMP}/t19/out.txt" \
    || fail "conseil garantie absent (test 19)"
pass "test 19 : disk-health détecte le défaut contrôleur et conseille garantie/remplacement"


printf '\nTous les tests sont passés.\n'




