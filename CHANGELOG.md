# Changelog

Toutes les évolutions notables de ce projet sont documentées ici.
Le format s'inspire de [Keep a Changelog](https://keepachangelog.com/fr/1.1.0/)
et la numérotation suit [SemVer](https://semver.org/lang/fr/).

## [1.0.0] - 2026-12-16

### Ajouté
- `dell-g15-acpi-fix.sh` : outil principal — diagnostic (`dmesg`/`journalctl`),
  extraction et décompilation de la DSDT (`acpidump` + `iasl -d`), patch,
  compilation iASL avec corrections automatiques, override ACPI via initrd,
  installation et restauration de l'initrd d'origine.
- `patch_dsdt.py` : patcheur ASL — détection générique des symboles AML
  référencés mais absents de la table (ex. `\_TZ.ETMD`), injection de stubs
  (`Method`/`Name`), padding automatique des appels à arité inégale, mode
  `--neuter-ietm` (retour de buffer neutre pour `_OSC`), mode `--fix-iasl-log`.
- `install.sh` : installation système (`/usr/local`), utilisateur (`~/.local`)
  ou préfixe personnalisé, avec désinstallation propre.
- `tests/run-tests.sh` : suite de tests fonctionnels sur une DSDT de test
  reproduisant le bug (recompilation iASL vérifiée).
- Workflow GitHub Actions de CI (shellcheck, `bash -n`, `py_compile`, tests).
- Documentation : `README.md` et `docs/ANALYSE-ACPI.md`.
