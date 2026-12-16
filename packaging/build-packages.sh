#!/usr/bin/env bash
#
# build-packages.sh — Construit les paquets de distribution pour
# dell-g15-acpi (Dell G-series : G3/G5/G7/G15/G16).
#
# Paquets produits dans dist/ :
#   .deb           Debian, Ubuntu, Mint, Pop!_OS…      (dpkg-deb)
#   .rpm           Fedora, RHEL, openSUSE…             (rpmbuild)
#   .pkg.tar.zst   Arch, Manjaro, EndeavourOS…         (tar manuel, sans makepkg)
#   .tar.gz        Archive source + installation manuelle (toutes distributions)
#   SHA256SUMS     Sommes de contrôle de tous les artefacts
#
# Usage : ./build-packages.sh [version]     (défaut : lire le tag git, sinon 1.1.0)

set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO_DIR="$(dirname "${SCRIPT_DIR}")"
readonly PKGNAME="dell-g15-acpi"
readonly CMD_NAME="dell-g15-acpi-fix"
readonly REL_SHARE="share/${PKGNAME}"

VERSION="${1:-}"
if [[ -z "${VERSION}" ]]; then
    VERSION="$(git -C "${REPO_DIR}" describe --tags --abbrev=0 2>/dev/null | sed 's/^v//' || true)"
fi
[[ -n "${VERSION}" ]] || VERSION="1.1.0"
readonly VERSION
readonly PKGREL="1"

readonly OUT="${REPO_DIR}/dist"

log()  { printf '\033[1;34m[info]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*" >&2; }
err()  { printf '\033[1;31m[err]\033[0m  %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }

# Contenu commun installé sous <prefix>/share/dell-g15-acpi/
stage_files() {
    local root="$1"
    local share="${root}/usr/${REL_SHARE}"
    mkdir -p "${share}/docs" "${root}/usr/bin"
    install -m 0755 "${REPO_DIR}/dell-g15-acpi-fix.sh" "${share}/dell-g15-acpi-fix.sh"
    install -m 0644 "${REPO_DIR}/patch_dsdt.py"        "${share}/patch_dsdt.py"
    install -m 0644 "${REPO_DIR}/README.md"            "${share}/README.md"
    [[ -f "${REPO_DIR}/docs/ANALYSE-ACPI.md" ]] && \
        install -m 0644 "${REPO_DIR}/docs/ANALYSE-ACPI.md" "${share}/docs/ANALYSE-ACPI.md"
    ln -sfn "../${REL_SHARE}/dell-g15-acpi-fix.sh" "${root}/usr/bin/${CMD_NAME}"
}

# --- .deb (Debian, Ubuntu, Mint…) ---------------------------------------------

build_deb() {
    command -v dpkg-deb >/dev/null 2>&1 || { warn "dpkg-deb absent : paquet .deb ignoré"; return 0; }
    local root="${OUT}/deb-root"
    rm -rf "${root}"
    stage_files "${root}"
    mkdir -p "${root}/DEBIAN"
    cat > "${root}/DEBIAN/control" <<EOF
Package: ${PKGNAME}
Version: ${VERSION}
Section: utils
Priority: optional
Architecture: all
Maintainer: RaJharit77 <rajharit77@users.noreply.github.com>
Depends: python3, acpica-tools, cpio
Homepage: https://github.com/RaJharit77/${PKGNAME}
Description: Correction des erreurs ACPI des Dell G-series (G3/G5/G7/G15/G16)
 Diagnostic et correction des erreurs ACPI \_SB.IETM._OSC et \_TZ.ETMD
 (AE_NOT_FOUND) via un override de la table DSDT au démarrage.
 Commande fournie : ${CMD_NAME}.
EOF
    log "Construction du paquet .deb…"
    dpkg-deb --build "${root}" \
        "${OUT}/${PKGNAME}_${VERSION}_all.deb"
    rm -rf "${root}"
}

# --- .rpm (Fedora, RHEL, openSUSE…) --------------------------------------------

build_rpm() {
    command -v rpmbuild >/dev/null 2>&1 || { warn "rpmbuild absent : paquet .rpm ignoré"; return 0; }
    local top="${OUT}/rpmbuild"
    rm -rf "${top}"
    mkdir -p "${top}"/{BUILD,RPMS,SOURCES,SPECS,SRPMS}

    local srcdir="${top}/BUILD/${PKGNAME}-${VERSION}"
    mkdir -p "${srcdir}"
    install -m 0755 "${REPO_DIR}/dell-g15-acpi-fix.sh" "${srcdir}/"
    install -m 0644 "${REPO_DIR}/patch_dsdt.py"        "${srcdir}/"
    install -m 0644 "${REPO_DIR}/README.md"            "${srcdir}/"
    [[ -f "${REPO_DIR}/docs/ANALYSE-ACPI.md" ]] && \
        install -Dm 0644 "${REPO_DIR}/docs/ANALYSE-ACPI.md" "${srcdir}/docs/ANALYSE-ACPI.md"
    (cd "${top}/BUILD" && tar -czf "${top}/SOURCES/${PKGNAME}-${VERSION}.tar.gz" "${PKGNAME}-${VERSION}")

    cat > "${top}/SPECS/${PKGNAME}.spec" <<EOF
Name:           ${PKGNAME}
Version:        ${VERSION}
Release:        ${PKGREL}%{?dist}
Summary:        Correction des erreurs ACPI des Dell G-series (G3/G5/G7/G15/G16)
BuildArch:      noarch
License:        MIT
URL:            https://github.com/RaJharit77/${PKGNAME}
Source0:        %{name}-%{version}.tar.gz
Requires:       python3, acpica-tools, cpio

%description
Diagnostic et correction des erreurs ACPI \\_SB.IETM._OSC et \\_TZ.ETMD
(AE_NOT_FOUND) des Dell G-series via un override de la table DSDT.
Commande fournie : ${CMD_NAME}.

%prep
%setup -q

%build

%install
install -Dm 0755 %{name}-fix.sh %{buildroot}%{_datadir}/${REL_SHARE}/dell-g15-acpi-fix.sh
install -Dm 0644 patch_dsdt.py  %{buildroot}%{_datadir}/${REL_SHARE}/patch_dsdt.py
install -Dm 0644 README.md      %{buildroot}%{_datadir}/${REL_SHARE}/README.md
install -Dm 0644 docs/ANALYSE-ACPI.md %{buildroot}%{_datadir}/${REL_SHARE}/docs/ANALYSE-ACPI.md
mkdir -p %{buildroot}%{_bindir}
ln -sfn ../${REL_SHARE}/dell-g15-acpi-fix.sh %{buildroot}%{_bindir}/${CMD_NAME}

%files
%{_bindir}/${CMD_NAME}
%dir %{_datadir}/${REL_SHARE}
%{_datadir}/${REL_SHARE}/dell-g15-acpi-fix.sh
%{_datadir}/${REL_SHARE}/patch_dsdt.py
%{_datadir}/${REL_SHARE}/README.md
%{_datadir}/${REL_SHARE}/docs/ANALYSE-ACPI.md

%changelog
* $(date '+%a %b %d %Y') RaJharit77 <rajharit77@users.noreply.github.com> - ${VERSION}-${PKGREL}
- Première version stable : diagnostic, patch DSDT, override ACPI initrd
EOF
    log "Construction du paquet .rpm…"
    rpmbuild --define "_topdir ${top}" -bb "${top}/SPECS/${PKGNAME}.spec" \
        > "${OUT}/rpmbuild.log" 2>&1 || {
        tail -n 20 "${OUT}/rpmbuild.log" >&2
        die "Échec de rpmbuild (journal : ${OUT}/rpmbuild.log)"
    }
    find "${top}/RPMS" -name '*.rpm' -exec mv {} "${OUT}/" \;
    rm -rf "${top}"
}

# --- .pkg.tar.zst (Arch, Manjaro, EndeavourOS…) --------------------------------

build_arch() {
    command -v tar >/dev/null 2>&1 || { warn "tar absent : paquet Arch ignoré"; return 0; }
    local root="${OUT}/arch-root"
    rm -rf "${root}"
    stage_files "${root}"
    cat > "${root}/.PKGINFO" <<EOF
pkgname = ${PKGNAME}
pkgbase = ${PKGNAME}
pkgver = ${VERSION}-${PKGREL}
pkgdesc = Correction des erreurs ACPI des Dell G-series (G3/G5/G7/G15/G16)
url = https://github.com/RaJharit77/${PKGNAME}
builddate = $(date '+%s')
packager = RaJharit77 <rajharit77@users.noreply.github.com>
size = $(du -sk --apparent-size "${root}/usr" | cut -f1)000
arch = any
depend = python3
depend = acpica
depend = cpio
EOF
    log "Construction du paquet Arch…"
    (cd "${root}" && tar --sort=name --owner=root --group=root --numeric-owner \
        --zstd -cf "${OUT}/${PKGNAME}-${VERSION}-${PKGREL}-any.pkg.tar.zst" \
        .PKGINFO usr)
    rm -rf "${root}"
}

# --- .tar.gz (installation manuelle, toutes distributions) ----------------------

build_tarball() {
    log "Construction de l'archive tar.gz…"
    git -C "${REPO_DIR}" archive --prefix="${PKGNAME}-${VERSION}/" -o \
        "${OUT}/${PKGNAME}-${VERSION}.tar.gz" HEAD
}

# --- Sommes de contrôle ---------------------------------------------------------

write_checksums() {
    (cd "${OUT}" && sha256sum \
        "${PKGNAME}_${VERSION}_all.deb" \
        "${PKGNAME}-${VERSION}-${PKGREL}."*.rpm \
        "${PKGNAME}-${VERSION}-${PKGREL}-any.pkg.tar.zst" \
        "${PKGNAME}-${VERSION}.tar.gz" \
        > SHA256SUMS 2>/dev/null || true)
    if [[ -s "${OUT}/SHA256SUMS" ]]; then
        log "Sommes de contrôle : ${OUT}/SHA256SUMS"
    fi
}

main() {
    mkdir -p "${OUT}"
    build_deb
    build_rpm
    build_arch
    build_tarball
    write_checksums
    printf '\nArtefacts générés dans %s :\n' "${OUT}"
    ls -lh "${OUT}" | awk 'NR>1 {printf "  %s (%s)\n", $NF, $5}'
}

main "$@"
