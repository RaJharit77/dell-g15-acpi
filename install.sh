#!/usr/bin/env bash
#
# install.sh — Installe dell-g15-acpi-fix pour les Dell G-series
# (G3, G5, G7, G15, G16) sur le système, avec désinstallation propre.
#
# Usage :
#   sudo ./install.sh                 # installation système (/usr/local)
#   sudo ./install.sh --prefix=/opt   # installation dans un préfixe personnalisé
#   ./install.sh --user               # installation utilisateur (~/.local)
#   sudo ./install.sh --uninstall     # désinstallation
#
# Après installation, la commande « dell-g15-acpi-fix » est disponible
# partout (y compris en root via sudo).

set -euo pipefail

VERSION="1.0.11"
readonly VERSION
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR

readonly MAIN_SCRIPT="${SCRIPT_DIR}/dell-g15-acpi-fix.sh"
readonly PATCHER="${SCRIPT_DIR}/patch_dsdt.py"
readonly README="${SCRIPT_DIR}/README.md"
readonly ANALYSE="${SCRIPT_DIR}/docs/ANALYSE-ACPI.md"

readonly CMD_NAME="dell-g15-acpi-fix"
readonly REL_SHARE="share/dell-g15-acpi"

PREFIX="/usr/local"
USER_MODE=0
UNINSTALL=0
SKIP_DEPS=0

log()  { printf '\033[1;34m[info]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*" >&2; }
err()  { printf '\033[1;31m[err]\033[0m  %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }

usage() {
    cat <<'EOF'
install.sh — Installe dell-g15-acpi-fix (Dell G-series : G3/G5/G7/G15/G16)

Options :
  --user          Installation dans ~/.local (sans root)
  --prefix=DIR    Préfixe d'installation (défaut : /usr/local)
  --uninstall     Désinstalle les fichiers installés
  --no-deps       Ne vérifie pas les dépendances (acpica-tools, cpio, python3)
  --help          Affiche cette aide

Après installation :
  sudo dell-g15-acpi-fix all        # chaîne complète de correction
  dell-g15-acpi-fix diagnose        # diagnostic seul
EOF
}

need_root() {
    [[ ${EUID} -eq 0 ]] || die "Option requiert root : relancez avec sudo (ou utilisez --user)."
}

parse_args() {
    while (($#)); do
        case "$1" in
            --user)       USER_MODE=1 ;;
            --uninstall)  UNINSTALL=1 ;;
            --no-deps)    SKIP_DEPS=1 ;;
            --prefix=*)   PREFIX="${1#*=}" ;;
            --prefix)     shift; [[ $# -gt 0 ]] || die "--prefix attend un argument"; PREFIX="$1" ;;
            -h|--help)    usage; exit 0 ;;
            *)            err "Option inconnue : $1"; usage; exit 1 ;;
        esac
        shift
    done
    [[ ${USER_MODE} -eq 1 ]] && PREFIX="${HOME}/.local"
    readonly PREFIX
}

check_sources() {
    local f
    for f in "${MAIN_SCRIPT}" "${PATCHER}" "${README}"; do
        [[ -f "${f}" ]] || die "Fichier source manquant : ${f} (lancez install.sh depuis le dépôt)."
    done
}

check_deps() {
    local missing=()
    local d
    for d in acpidump iasl cpio python3; do
        command -v "${d}" >/dev/null 2>&1 || missing+=("${d}")
    done
    if ((${#missing[@]})); then
        err "Dépendances manquantes : ${missing[*]}"
        printf '  Debian/Ubuntu : sudo apt install acpica-tools cpio python3\n'
        printf '  Fedora        : sudo dnf install acpica-tools cpio python3\n'
        printf '  Arch          : sudo pacman -S acpica cpio python3\n'
        die "Installez-les puis relancez install.sh (ou utilisez --no-deps)."
    fi
    log "Dépendances OK : acpidump, iasl, cpio, python3"
}

install_files() {
    local bindir="${PREFIX}/bin"
    local sharedir="${PREFIX}/${REL_SHARE}"
    local docdir="${sharedir}/docs"

    log "Installation de ${CMD_NAME} v${VERSION} dans ${PREFIX}…"
    mkdir -p "${bindir}" "${sharedir}" "${docdir}"

    install -m 0755 "${MAIN_SCRIPT}" "${sharedir}/dell-g15-acpi-fix.sh"
    install -m 0644 "${PATCHER}"     "${sharedir}/patch_dsdt.py"
    install -m 0644 "${README}"      "${sharedir}/README.md"
    [[ -f "${ANALYSE}" ]] && install -m 0644 "${ANALYSE}" "${docdir}/ANALYSE-ACPI.md"

    ln -sfn "${sharedir}/dell-g15-acpi-fix.sh" "${bindir}/${CMD_NAME}"

    printf '\nInstallation terminée :\n'
    printf '  commande : %s\n' "${bindir}/${CMD_NAME}"
    printf '  fichiers : %s\n' "${sharedir}"
    printf '\nProchaines étapes :\n'
    printf '  sudo %s diagnose   # vérifier les erreurs ACPI\n' "${CMD_NAME}"
    printf '  sudo %s all        # corriger (extraction, patch, override initrd)\n' "${CMD_NAME}"
}

uninstall_files() {
    local bindir="${PREFIX}/bin"
    local sharedir="${PREFIX}/${REL_SHARE}"

    [[ -e "${bindir}/${CMD_NAME}" || -d "${sharedir}" ]] || {
        warn "Rien à désinstaller dans ${PREFIX}."
        return 0
    }
    log "Désinstallation depuis ${PREFIX}…"
    rm -f "${bindir}/${CMD_NAME}"
    rm -rf "${sharedir}"
    log "Désinstallation terminée."
    warn "L'override ACPI éventuellement ajouté à l'initrd reste actif :"
    warn "  restaurez-le avec « ${CMD_NAME} uninstall » avant suppression, ou via la sauvegarde <initrd>.bak-acpi-fix."
}

main() {
    parse_args "$@"
    check_sources

    if [[ ${UNINSTALL} -eq 1 ]]; then
        [[ ${USER_MODE} -eq 1 ]] || need_root
        uninstall_files
        return 0
    fi

    [[ ${USER_MODE} -eq 1 ]] || need_root
    if [[ ${USER_MODE} -eq 1 && ${EUID} -eq 0 ]]; then
        die "--user ne se combine pas avec sudo : lancez ./install.sh --user sans sudo, ou une installation système sans --user."
    fi
    [[ ${SKIP_DEPS} -eq 1 ]] || check_deps
    install_files
}

main "$@"
