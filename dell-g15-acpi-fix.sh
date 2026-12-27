#!/usr/bin/env bash
#
# dell-g15-acpi-fix.sh — Diagnostic et correction des erreurs ACPI des Dell G-series
#
# Modèles concernés : G3, G5, G7, G15, G16 (3579/3779, 5587/5590, 5511/5520/5525, 7630…)
#
# Erreurs ciblées :
#   - ACPI Error: Aborting method \_SB.IETM._OSC due to previous error (AE_NOT_FOUND)
#   - ACPI BIOS Error (bug): Could not resolve symbol [\_TZ.ETMD], AE_NOT_FOUND
#   - et plus généralement tout symbole AML référencé mais absent de la table
#
# Méthode : reconstruction de la table DSDT (override via initrd,
# CONFIG_ACPI_TABLE_UPGRADE) avec un stub pour les symboles manquants du BIOS.
#
# Usage : ./dell-g15-acpi-fix.sh <commande>
# Voir ./dell-g15-acpi-fix.sh help

# Typographie française : apostrophes courbes volontaires dans les chaînes
# simple-quoted (une apostrophe droite y terminerait la chaîne).
# shellcheck disable=SC1112
set -euo pipefail

VERSION="1.0.16"
readonly VERSION
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
readonly SCRIPT_DIR
readonly WORKDIR="${DELL_G15_ACPI_WORKDIR:-${SCRIPT_DIR}/work}"

readonly TABLES_DIR="${WORKDIR}/tables"
readonly PATCHED_DIR="${WORKDIR}/patched"
readonly BUILD_DIR="${WORKDIR}/build"
readonly DSDT_SRC="${TABLES_DIR}/dsdt.dsl"
readonly DSDT_PATCHED="${PATCHED_DIR}/dsdt.dsl"
readonly AML_FILE="${BUILD_DIR}/dsdt.aml"
readonly OVERRIDE_IMG="${BUILD_DIR}/acpi_override.img"
readonly DIAG_FILE="${WORKDIR}/diagnostic.txt"
readonly MODPROBE_DIR="${DELL_G15_ACPI_MODPROBE_DIR:-/etc/modprobe.d}"
readonly BYPASS_CONF="dptf-quiet.conf"
readonly NVME_DEV="${DELL_G15_ACPI_NVME_DEV:-/dev/nvme0}"

# Avertissements iASL couramment produits par la décompilation de tables OEM
# (non bloquants pour la validité de l'AML recompilé).
# shellcheck disable=SC2054  # iASL accepte une liste d'IDs séparés par des virgules
readonly IASL_FLAGS=(-vw 2085,2098,2118,2123,2130,2183,2184,3079,3082,3083)

log()  { printf '\033[1;34m[info]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*" >&2; }
err()  { printf '\033[1;31m[err]\033[0m  %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }

# Localise patch_dsdt.py : à côté du script, via variable d'environnement,
# ou à son emplacement installé par install.sh.
resolve_patcher() {
    local candidate
    for candidate in \
        "${SCRIPT_DIR}/patch_dsdt.py" \
        "${DELL_G15_ACPI_PATCHER:-}" \
        "/usr/local/share/dell-g15-acpi/patch_dsdt.py" \
        "/usr/share/dell-g15-acpi/patch_dsdt.py" \
        "${HOME}/.local/share/dell-g15-acpi/patch_dsdt.py"; do
        [[ -n "${candidate}" && -f "${candidate}" ]] && { printf '%s' "${candidate}"; return 0; }
    done
    printf '%s' "${SCRIPT_DIR}/patch_dsdt.py"
}

PATCHER="$(resolve_patcher)"
readonly PATCHER

need_root() {
    [[ ${EUID} -eq 0 ]] || die "Cette opération requiert les privilèges root (relancez avec sudo)."
}

# Avec Secure Boot actif, le noyau ignore l'override ACPI de l'initrd (mode
# lockdown) : la DSDT corrigée n'est jamais appliquée au boot. Il vaut alors
# mieux le contournement bypass-dptf.
check_secure_boot() {
    local sb=""
    if command -v mokutil >/dev/null 2>&1; then
        sb="$(mokutil --sb-state 2>/dev/null || true)"
    fi
    if grep -qi 'enabled' <<<"${sb}"; then
        warn "Secure Boot actif : le noyau bloque l'override ACPI de l'initrd (lockdown),"
        warn "la DSDT corrigée ne sera PAS appliquée au redémarrage."
        warn "Contournement sans risque : sudo dell-g15-acpi-fix bypass-dptf"
        return 1
    fi
    return 0
}

check_patcher() {
    [[ -f "${PATCHER}" ]] || die "patch_dsdt.py introuvable à côté de ce script."
    command -v python3 >/dev/null 2>&1 || die "python3 est requis."
}

# --- Dépendances -------------------------------------------------------------

DEPS=(acpidump iasl cpio python3)

check_deps() {
    local missing=()
    local d
    for d in "${DEPS[@]}"; do
        command -v "${d}" >/dev/null 2>&1 || missing+=("${d}")
    done
    if ((${#missing[@]})); then
        err "Dépendances manquantes : ${missing[*]}"
        printf 'Installation :\n'
        printf '  Debian/Ubuntu : sudo apt install acpica-tools cpio python3\n'
        printf '  Fedora        : sudo dnf install acpica-tools cpio python3\n'
        printf '  Arch          : sudo pacman -S acpica cpio python3\n'
        return 1
    fi
    log "Dépendances OK : acpidump, iasl, cpio, python3"
}

cmd_deps() {
    check_deps || {
        if command -v apt-get >/dev/null 2>&1; then
            need_root
            log "Installation via apt…"
            apt-get update && apt-get install -y acpica-tools cpio python3
        elif command -v dnf >/dev/null 2>&1; then
            need_root
            log "Installation via dnf…"
            dnf install -y acpica-tools cpio python3
        elif command -v pacman >/dev/null 2>&1; then
            need_root
            log "Installation via pacman…"
            pacman -Sy --needed --noconfirm acpica cpio python3
        else
            die "Aucun gestionnaire de paquets reconnu ; installez les dépendances manuellement."
        fi
        check_deps
    }
}

# --- Diagnostic --------------------------------------------------------------

cmd_diagnose() {
    mkdir -p "${WORKDIR}"
    log "Collecte des journaux noyau dans ${DIAG_FILE}"
    {
        echo "=== Diagnostic ACPI — $(date -Is) — noyau $(uname -r) ==="
        if [[ -r /sys/class/dmi/id/product_name ]]; then
            echo "Modèle : $(cat /sys/class/dmi/id/product_name 2>/dev/null)"
        fi
        echo "--- dmesg ---"
        dmesg 2>/dev/null || true
        echo "--- journalctl -k (démarrage courant) ---"
        journalctl -k -b --no-pager 2>/dev/null || true
        echo "--- information BIOS ---"
        if command -v dmidecode >/dev/null 2>&1 && [[ ${EUID} -eq 0 ]]; then
            dmidecode -s system-product-name 2>/dev/null || true
            dmidecode -s bios-version 2>/dev/null || true
        fi
    } > "${DIAG_FILE}"

    local model
    model="$(grep -m1 '^Modèle :' "${DIAG_FILE}" | cut -d: -f2- | xargs || true)"
    local ietm etmd other
    ietm=$(grep -c 'Aborting method \\_SB\.IETM\._OSC' "${DIAG_FILE}" || true)
    etmd=$(grep -c 'Could not resolve symbol \[\\_TZ\.ETMD\]' "${DIAG_FILE}" || true)
    other=$(grep -cE 'ACPI (BIOS )?Error' "${DIAG_FILE}" || true)

    printf '\nRésumé du diagnostic (Dell G-series)%s :\n' "${model:+ — ${model}}"
    printf '  \\_SB.IETM._OSC abandonné (AE_NOT_FOUND) : %s occurrence(s)\n' "${ietm}"
    printf '  Symbole manquant \\_TZ.ETMD              : %s occurrence(s)\n' "${etmd}"
    printf '  Autres erreurs ACPI                     : %s ligne(s)\n' "${other}"

    if ((etmd > 0)); then
        printf '\nVerdict : bug connu du firmware des Dell G-series (méthode \\_TZ.ETMD absente).\n'
        printf 'Ce dépôt corrige ce problème via un override de la DSDT.\n'
        printf 'Lancez : sudo dell-g15-acpi-fix all   (ou ./dell-g15-acpi-fix.sh all)\n'
    elif ((ietm > 0)); then
        printf '\nVerdict : erreurs \\_SB.IETM._OSC présentes ; lancez « diagnose » sur la\n'
        printf 'machine cible pour confirmer le symbole manquant, puis « all ».\n'
    else
        printf '\nAucune des erreurs ciblées n’a été trouvée dans les journaux.\n'
        printf 'Si des erreurs « Could not resolve symbol » d’une autre forme apparaissent,\n'
        printf 'le patcheur les traite aussi automatiquement : lancez « all ».\n'
    fi
    check_secure_boot || true
    log "Rapport complet : ${DIAG_FILE}"
}

# --- Contournement : désactiver DPTF (pilote appelant _OSC) -------------------

# int3400_thermal est le pilote qui évalue \_SB.IETM._OSC au chargement.
# Blacklisté, il ne charge plus et l'erreur disparaît des journaux. Sur ces
# portables, DPTF ne gère rien sous Linux : ventilos et températures restent
# pilotés par l'EC du firmware (et dell_smm_hwmon).
cmd_bypass_dptf() {
    local conf="${MODPROBE_DIR}/${BYPASS_CONF}"
    if [[ ! -w "${MODPROBE_DIR}" ]]; then
        need_root
    fi
    if [[ -f "${conf}" ]] && grep -q '^blacklist int3400_thermal$' "${conf}"; then
        log "Blacklist déjà en place : ${conf}"
    else
        printf 'blacklist int3400_thermal\n' > "${conf}"
        chmod 644 "${conf}"
        log "Blacklist installé : ${conf}"
    fi
    log "Effet : le pilote DPTF (int3400_thermal) ne charge plus, \_SB.IETM._OSC n'est plus évalué."
    log "Sans impact : ventilos et températures restent gérés par l'EC du firmware."
    log "Prend effet au prochain redémarrage. Pour annuler : sudo rm ${conf}"
    log "Vérification après reboot : sudo dmesg | grep -iE 'ACPI (BIOS )?Error|IETM'"
}

# --- Santé du disque NVMe ------------------------------------------------------

# Verdict à partir des indicateurs collectés :
#   resets    : "resetting controller" dans le boot courant (contrôleur NVMe)
#   media_err : compteur SMART "Media and Data Integrity Errors"
#   spare     : "Available Spare" en %
disk_verdict() {
    local resets="$1" media_err="$2" spare="$3"
    if ((resets > 0)); then
        printf 'CONTROLLER_FAULT'
    elif ((spare < 10)); then
        printf 'SPARE_EXHAUSTED'
    elif ((media_err > 0)); then
        printf 'MEDIA_WATCH'
    else
        printf 'OK'
    fi
}

cmd_disk_health() {
    command -v smartctl >/dev/null 2>&1 || die "smartctl requis : sudo apt install smartmontools"
    [[ -e "${NVME_DEV}" ]] || die "Périphérique ${NVME_DEV} introuvable (ajustez DELL_G15_ACPI_NVME_DEV)."

    local smart_out
    smart_out="$(smartctl -a "${NVME_DEV}" 2>/dev/null || true)"

    local model firmware media_err spare pct_used resets
    model="$(grep -m1 'Model Number' <<<"${smart_out}" | cut -d: -f2- | xargs || true)"
    firmware="$(grep -m1 'Firmware Version' <<<"${smart_out}" | cut -d: -f2- | xargs || true)"
    media_err="$(grep -m1 'Media and Data Integrity' <<<"${smart_out}" | grep -oE '[0-9][0-9 ]*' | tr -d ' ' || true)"
    spare="$(grep -m1 'Available Spare:' <<<"${smart_out}" | grep -oE '[0-9]+' || true)"
    pct_used="$(grep -m1 'Percentage Used' <<<"${smart_out}" | grep -oE '[0-9]+' || true)"
    resets="$(dmesg 2>/dev/null | grep -c 'resetting controller' || true)"
    media_err="${media_err:-0}"; spare="${spare:-100}"; pct_used="${pct_used:-0}"
    [[ "${resets}" =~ ^[0-9]+$ ]] || resets=0

    printf '\nSanté du disque NVMe (%s) :\n' "${NVME_DEV}"
    printf '  Modèle                     : %s (firmware %s)\n' "${model:-?}" "${firmware:-?}"
    printf '  Media and Data Integrity   : %s\n' "${media_err}"
    printf '  Available Spare            : %s %%\n' "${spare}"
    printf '  Percentage Used            : %s %%\n' "${pct_used}"
    printf '  Resets contrôleur (boot)   : %s\n' "${resets}"

    local verdict
    verdict="$(disk_verdict "${resets}" "${media_err}" "${spare}")"
    case "${verdict}" in
        CONTROLLER_FAULT)
            err "Verdict : contrôleur NVMe défaillant (${resets} reset(s) durant cette session)."
            warn "Chaque reset gèle les I/O plusieurs secondes (frees, plantages en jeu) et"
            warn "peut corrompre les écritures en cours. Ce défaut matériel ne se corrige"
            warn "pas par logiciel (APST/ASPM/firmware déjà couverts)."
            printf 'Actions : 1) sauvegarde immédiate des données\n'
            printf '          2) vérification garantie Dell avec le Service Tag\n'
            printf '          3) sinon remplacement du SSD (M.2 2280 NVMe)\n'
            ;;
        SPARE_EXHAUSTED)
            err "Verdict : réserve de rechange du SSD épuisée (${spare} %%)."
            printf 'Actions : sauvegarde immédiate puis remplacement du SSD.\n'
            ;;
        MEDIA_WATCH)
            warn "Verdict : ${media_err} erreur(s) média cumulée(s), sans reset contrôleur."
            printf 'Actions : surveiller (ce chiffre doit rester stable), sauvegarde régulière.\n'
            ;;
        *)
            log "Verdict : disque sain (aucun reset, aucune alerte SMART)."
            ;;
    esac
}

# --- Extraction des tables ACPI ----------------------------------------------

cmd_extract() {
    check_deps
    mkdir -p "${TABLES_DIR}"
    log "Extraction des tables ACPI (acpidump) dans ${TABLES_DIR}"
    (cd "${TABLES_DIR}" && acpidump -b)
    [[ -f "${TABLES_DIR}/dsdt.dat" ]] || die "dsdt.dat introuvable après acpidump."
    log "Décompilation de la DSDT (iasl -d)…"
    (cd "${TABLES_DIR}" && iasl -d dsdt.dat) || die "Échec de la décompilation de la DSDT."
    [[ -f "${DSDT_SRC}" ]] || die "${DSDT_SRC} introuvable."
    log "DSDT décompilée : ${DSDT_SRC} ($(wc -l < "${DSDT_SRC}") lignes)"

    local ssdt
    for ssdt in "${TABLES_DIR}"/ssdt*.dat; do
        [[ -e "${ssdt}" ]] || return 0
        (cd "${TABLES_DIR}" && iasl -d "$(basename "${ssdt}")") >/dev/null 2>&1 || true
    done
    log "SSDT décompilées (si présentes) pour la recherche IETM."
}

neuter_ssdt_ietm() {
    # \_SB.IETM et sa méthode _OSC peuvent être définis dans une SSDT (cas
    # réel du G15 5511 : SSDT3) et non dans la DSDT : la neutralisation doit
    # alors se faire dans cette table, incluse dans l'override à côté de la
    # DSDT (le noyau accepte plusieurs tables dans le cpio).
    local dsl name patched logf
    shopt -s nullglob
    for dsl in "${TABLES_DIR}"/ssdt*.dsl; do
        name="$(basename "${dsl%.dsl}")"
        patched="${PATCHED_DIR}/${name}.dsl"
        logf="${PATCHED_DIR}/${name}.neuter.log"
        if python3 "${PATCHER}" "${dsl}" -o "${patched}" --neuter-ietm > "${logf}" 2>&1 \
                && grep -q "Neutralisation de" "${logf}"; then
            if iasl -p "${PATCHED_DIR}/${name}" "${patched}" \
                    > "${PATCHED_DIR}/${name}.iasl.log" 2>&1 \
                    && [[ -s "${PATCHED_DIR}/${name}.aml" ]]; then
                log "SSDT ${name} neutralisée (IETM._OSC) : ${PATCHED_DIR}/${name}.aml"
            else
                warn "SSDT ${name} : compilation impossible après neutralisation (journal : ${PATCHED_DIR}/${name}.iasl.log)."
                rm -f "${PATCHED_DIR}/${name}.aml"
            fi
        else
            rm -f "${patched}" "${logf}"
        fi
    done
    shopt -u nullglob
}

collect_override_tables() {
    local cpio_root="${1}" aml
    cp "${AML_FILE}" "${cpio_root}/kernel/firmware/acpi/dsdt.aml"
    shopt -s nullglob
    for aml in "${PATCHED_DIR}"/ssdt*.aml; do
        cp "${aml}" "${cpio_root}/kernel/firmware/acpi/$(basename "${aml}")"
        log "Table ajoutée à l'override : $(basename "${aml}")"
    done
    shopt -u nullglob
}

# --- Patch -------------------------------------------------------------------

cmd_patch() {
    check_patcher
    [[ -f "${DSDT_SRC}" ]] || die "DSDT non extraite : lancez d'abord « extract »."
    mkdir -p "${PATCHED_DIR}"

    local pass_args=("$@")
    if [[ -f "${DIAG_FILE}" ]] && ! printf '%s\n' "${pass_args[@]+"${pass_args[@]}"}" | grep -q -- '--symbols'; then
        local diag_syms
        diag_syms="$(sed -n 's/.*Could not resolve symbol \[\([^]]*\)\].*/\1/p' "${DIAG_FILE}" 2>/dev/null | sort -u | paste -sd, - || true)"
        if [[ -n "${diag_syms}" ]]; then
            log "Symboles manquants issus du diagnostic : ${diag_syms}"
            pass_args+=(--symbols "${diag_syms}")
        fi
    fi
    if [[ -f "${DIAG_FILE}" ]] && ! printf '%s\n' "${pass_args[@]+"${pass_args[@]}"}" | grep -q -- '--externals-from'; then
        if grep -q 'Aborting method .*IETM\._OSC' "${DIAG_FILE}" 2>/dev/null; then
            local ssdt_files=()
            local f
            for f in "${TABLES_DIR}"/ssdt*.dsl; do
                [[ -f "${f}" ]] || continue
                ssdt_files+=("${f}")
            done
            if ((${#ssdt_files[@]} > 0)); then
                log "Stubs des symboles SSDT non définis (--externals-from, ${#ssdt_files[@]} SSDT)"
                pass_args+=(--externals-from "$(printf '%s\n' "${ssdt_files[@]}" | paste -sd, -)")
            fi
        fi
    fi
    if [[ -f "${DIAG_FILE}" ]] && ! printf '%s\n' "${pass_args[@]+"${pass_args[@]}"}" | grep -q -- '--neuter-ietm'; then
        if grep -q 'Aborting method .*IETM\._OSC' "${DIAG_FILE}" 2>/dev/null; then
            log "Erreur \\_SB.IETM._OSC détectée : neutralisation automatique (--neuter-ietm)"
            pass_args+=(--neuter-ietm)
        fi
    fi

    log "Application du patch Python…"
    python3 "${PATCHER}" "${DSDT_SRC}" -o "${DSDT_PATCHED}" "${pass_args[@]+"${pass_args[@]}"}"
    [[ -s "${DSDT_PATCHED}" ]] || die "Le patch n'a produit aucun fichier."
    log "DSDT patchée : ${DSDT_PATCHED}"

    if printf '%s\n' "${pass_args[@]+"${pass_args[@]}"}" | grep -q -- '--neuter-ietm'; then
        neuter_ssdt_ietm
    fi
}

# --- Compilation + image d'override -------------------------------------------

cmd_build() {
    check_deps
    [[ -f "${DSDT_PATCHED}" ]] || die "DSDT patchée absente : lancez d'abord « patch »."
    mkdir -p "${BUILD_DIR}"

    local attempt
    for attempt in 1 2 3; do
        log "Compilation iASL (tentative ${attempt}/3)…"
        if iasl "${IASL_FLAGS[@]}" -p "${BUILD_DIR}/dsdt" "${DSDT_PATCHED}" \
                > "${BUILD_DIR}/iasl.log" 2>&1; then
            break
        fi
        if ((attempt == 3)); then
            err "Compilation iASL en échec après 3 tentatives. Journal : ${BUILD_DIR}/iasl.log"
            grep -E 'Error +[0-9]+' "${BUILD_DIR}/iasl.log" | head -20 >&2 || true
            tail -n 5 "${BUILD_DIR}/iasl.log" >&2 || true
            exit 1
        fi
        log "Tentative de correction automatique des symboles signalés par iASL…"
        python3 "${PATCHER}" "${DSDT_PATCHED}" -o "${DSDT_PATCHED}.fix" \
            --fix-iasl-log "${BUILD_DIR}/iasl.log" || break
        mv "${DSDT_PATCHED}.fix" "${DSDT_PATCHED}"
    done

    [[ -f "${AML_FILE}" ]] || die "${AML_FILE} introuvable après compilation."
    log "AML compilé : ${AML_FILE}"

    log "Construction de l'image cpio d'override…"
    local cpio_root="${BUILD_DIR}/cpio"
    rm -rf "${cpio_root}"
    mkdir -p "${cpio_root}/kernel/firmware/acpi"
    collect_override_tables "${cpio_root}"
    (cd "${cpio_root}" && find kernel | cpio -H newc --create) > "${OVERRIDE_IMG}"
    log "Image d'override prête : ${OVERRIDE_IMG} ($(wc -c < "${OVERRIDE_IMG}") octets)"
    printf '\nPour l’appliquer : sudo ./dell-g15-acpi-fix.sh install\n'
}

# --- Installation / désinstallation -------------------------------------------

find_initrd() {
    if [[ -n "${DELL_G15_ACPI_INITRD:-}" && -f "${DELL_G15_ACPI_INITRD}" ]]; then
        printf '%s' "${DELL_G15_ACPI_INITRD}"
        return 0
    fi
    local krel
    krel="$(uname -r)"
    local candidate
    for candidate in \
        "/boot/initrd.img-${krel}" \
        "/boot/initramfs-${krel}.img" \
        "/boot/initramfs-linux.img" \
        "/boot/initrd"; do
        [[ -f "${candidate}" ]] && { printf '%s' "${candidate}"; return 0; }
    done
    return 1
}

check_kernel_support() {
    local krel conf
    krel="$(uname -r)"
    conf="/boot/config-${krel}"
    local ok=unknown
    if [[ -r "${conf}" ]]; then
        grep -q '^CONFIG_ACPI_TABLE_UPGRADE=y' "${conf}" && ok=yes || ok=no
    elif [[ -r /proc/config.gz ]]; then
        zgrep -q '^CONFIG_ACPI_TABLE_UPGRADE=y' /proc/config.gz && ok=yes || ok=no
    fi
    if [[ "${ok}" == "no" ]]; then
        die "Le noyau ${krel} n'a pas CONFIG_ACPI_TABLE_UPGRADE : l'override via initrd est impossible."
    fi
    [[ "${ok}" == "yes" ]] && log "Noyau compatible (CONFIG_ACPI_TABLE_UPGRADE=y)."
}

# Applique l'override à l'initrd : le cpio est placé EN TÊTE de l'initrd.
# Le noyau (acpi_table_upgrade) ne lit les cpio qu'au début de l'initrd et
# s'arrête au premier segment non-cpio (l'image compressée) : un override
# ajouté en fin de fichier serait ignoré. La reconstruction se fait depuis
# la sauvegarde d'origine, ce qui rend l'opération idempotente.
apply_override() {
    local override="$1" initrd="$2" backup="$3" tmp
    if [[ ! -f "${backup}" ]]; then
        cp -a "${initrd}" "${backup}"
    fi
    tmp="${initrd}.new-acpi-fix"
    cat "${override}" "${backup}" > "${tmp}"
    chmod --reference="${backup}" "${tmp}"
    chown --reference="${backup}" "${tmp}"
    mv "${tmp}" "${initrd}"
}

cmd_install() {
    need_root
    check_deps
    check_kernel_support
    [[ -f "${OVERRIDE_IMG}" ]] || die "Image d'override absente : lancez d'abord « build »."

    local initrd
    initrd="$(find_initrd)" || die "initrd introuvable sous /boot pour le noyau $(uname -r)."
    local backup="${initrd}.bak-acpi-fix"
    if [[ -f "${backup}" ]]; then
        log "Sauvegarde existante conservée : ${backup}"
    fi

    log "Installation de l'override en tête de ${initrd} (idempotent)…"
    apply_override "${OVERRIDE_IMG}" "${initrd}" "${backup}"
    log "Installation terminée. Redémarrez, puis vérifiez avec « diagnose »."
    warn "Toute régénération de l'initrd (update-initramfs, dracut, mkinitcpio)"
    warn "retirera l'override : relancez « install » ensuite."
}

cmd_uninstall() {
    need_root
    local initrd
    initrd="$(find_initrd)" || die "initrd introuvable sous /boot pour le noyau $(uname -r)."
    local backup="${initrd}.bak-acpi-fix"
    [[ -f "${backup}" ]] || die "Aucune sauvegarde (${backup}) : rien à restaurer."
    log "Restauration de ${initrd} depuis ${backup}"
    cp -a "${backup}" "${initrd}"
    log "Désinstallation terminée. Redémarrez pour revenir à la DSDT d'origine."
}

# --- Aide ---------------------------------------------------------------------

usage() {
    cat <<EOF
dell-g15-acpi-fix.sh v${VERSION} — Correction des erreurs ACPI des Dell G-series
Modèles : G3, G5, G7, G15, G16 (et modèles proches)
Cible : \_SB.IETM._OSC (AE_NOT_FOUND), \_TZ.ETMD (AE_NOT_FOUND)
        et tout symbole AML référencé mais absent de la table

Commandes :
  deps        Vérifie et installe les dépendances (acpica-tools, cpio, python3)
  diagnose    Analyse dmesg/journalctl et produit work/diagnostic.txt
  extract     Extrait et décompile la DSDT depuis la machine courante (root requis)
  patch       Corrige la DSDT décompilée (arguments transmis à patch_dsdt.py)
  build       Compile la DSDT corrigée et construit l'image d'override cpio
  install     Ajoute l'override à l'initrd du noyau courant (root requis)
  uninstall   Restaure l'initrd depuis la sauvegarde (root requis)
  bypass-dptf Désactive le pilote DPTF (contournement sans override, root requis)
  disk-health Vérifie la santé du SSD NVMe (SMART + resets contrôleur)
  all         deps + diagnose + extract + patch + build + install (root requis)
  help        Affiche cette aide

Exemples :
  sudo ./dell-g15-acpi-fix.sh diagnose
  sudo ./dell-g15-acpi-fix.sh all
  ./dell-g15-acpi-fix.sh patch --neuter-ietm     # automatique via « all » si le diagnostic détecte l'erreur

Variables d'environnement :
  DELL_G15_ACPI_WORKDIR   Répertoire de travail (défaut : ./work)
  DELL_G15_ACPI_PATCHER   Chemin alternatif vers patch_dsdt.py
  DELL_G15_ACPI_INITRD    Chemin d'initrd explicite (défaut : autodétection)
  DELL_G15_ACPI_MODPROBE_DIR  Répertoire modprobe.d (défaut : /etc/modprobe.d)
  DELL_G15_ACPI_NVME_DEV  Périphérique NVMe à inspecter (défaut : /dev/nvme0)

Installation système (commande « dell-g15-acpi-fix ») :
  sudo ./install.sh       puis : sudo dell-g15-acpi-fix all
EOF
}

cmd_all() {
    check_deps || cmd_deps
    cmd_diagnose
    need_root
    cmd_extract
    cmd_patch
    cmd_build
    cmd_install
    log "Terminé. Redémarrez puis relancez : sudo ./dell-g15-acpi-fix.sh diagnose"
}

main() {
    local cmd="${1:-help}"
    shift || true
    case "${cmd}" in
        deps)       cmd_deps ;;
        diagnose)   cmd_diagnose ;;
        extract)    need_root; cmd_extract ;;
        patch)      cmd_patch "$@" ;;
        build)      cmd_build ;;
        install)    cmd_install ;;
        uninstall)  cmd_uninstall ;;
        bypass-dptf) cmd_bypass_dptf ;;
        disk-health) cmd_disk_health ;;
        all)        cmd_all "$@" ;;
        help|-h|--help) usage ;;
        *) err "Commande inconnue : ${cmd}"; usage; exit 1 ;;
    esac
}

# Exécution directe uniquement : le script peut être sourcé pour les tests
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
