# Changelog

Toutes les évolutions notables de ce projet sont documentées ici.
Le format s'inspire de [Keep a Changelog](https://keepachangelog.com/fr/1.1.0/)
et la numérotation suit [SemVer](https://semver.org/lang/fr/).

## [1.0.16] - 2026-12-26

### Ajouté

- Commande **`disk-health`** : santé du SSD NVMe en une commande (SMART : erreurs média, spare, usure ; et comptage des `resetting controller` du boot courant). Verdicts : `CONTROLLER_FAULT` (contrôleur NVMe défaillant → sauvegarde + garantie/remplacement), `SPARE_EXHAUSTED`, `MEDIA_WATCH`, `OK`. Née du diagnostic du G15 5511 : SSD Kioxia OEM dont le contrôleur décroche en session (« persistent internal error »), cause des freezes/plantages malgré APST/ASPM désactivés et firmware à jour.

### Variables

- `DELL_G15_ACPI_NVME_DEV` : périphérique NVMe à inspecter (défaut `/dev/nvme0`).

## [1.0.15] - 2026-12-17

### Ajouté

- Commande **`bypass-dptf`** : blacklist de `int3400_thermal` (le pilote qui évalue `\_SB.IETM._OSC`). Contournement sans override ni initrd : le pilote ne charge plus, l’erreur disparaît des journaux. Sans impact fonctionnel (ventilos/températures gérés par l’EC du firmware). Annulable par `rm /etc/modprobe.d/dptf-quiet.conf`.
- Détection **Secure Boot / lockdown** dans `diagnose` : avec Secure Boot actif, le noyau ignore l’override ACPI de l’initrd (constaté sur G15 5511 : la table « found in initrd » n’est jamais appliquée, md5 de `/sys/firmware/acpi/tables/DSDT` inchangé). Le diagnostic prévient et oriente vers `bypass-dptf`.

### Variables

- `DELL_G15_ACPI_MODPROBE_DIR` : répertoire modprobe.d cible (défaut `/etc/modprobe.d`, surcharge pour les tests).

## [1.0.14] - 2026-12-17

### Corrigé

- Fin de la passe de repli `detect_missing_symbols` dans le correcteur iASL : sur la table réelle, elle stubbait ~160 externals inter-tables normales (PF00-15, BGIA, `_TSD`…) et provoquait 14 erreurs de compilation (6105 `Package` requis, 6058 `Notify`, 6074 doublon `WMI`/`WMI_`). La passe de correction ne stubbe plus que ce que iASL signale explicitement.
- La passe `--externals-from` est restreinte aux symboles **référencés dans le corps de `Method (_OSC`** des SSDT contenant IETM (la méthode qui avorte en AE_NOT_FOUND) : rayon ~4 symboles au lieu de ~90, zéro stub parasite.
- Clés de feuilles normalisées (`WMI_` ≡ `WMI`, padding iASL à 4 caractères) dans `definition_paths`, `defined_in_dsl` et la passe externals-from.
- Diagnostic : quand un symbole `_OSC` est cru défini au chemin déclaré, l'emplacement exact de la définition est journalisé.

### Tests

- Tests 1/4/5 : symbole explicite `--symbols '\_TZ.ETMD'` (le mode auto n'existe plus).
- Tests 13/14/16 : les fixtures `_OSC` référencent les symboles stubbés (nouveau filtrage).

## [1.0.13] - 2026-12-17

### Corrigé

- Vérification des définitions **au chemin déclaré** (nouveau parseur `definition_paths` qui empile les `Scope`/`Device` et normalise le padding `\_SB_` → `_SB`) : un objet défini dans un scope différent (ex. `\_SB.DPTF.AAC0`) ne masque plus un `External (\_SB_.AAC0, …)` — c'est ce faux positif qui empêchait les stubs de `\_SB.AAC0/APSV/ACRT`, cibles réelles du bug `_OSC`.
- La passe de correction iASL ne stubbe plus les types `Device`/`ThermalZone`/`Processor`/`PowerRes` en `Name` : sur la table réelle, elle produisait ~100 stubs parasites puis 36 erreurs 6058 (`Notify` exige Device|Processor|Thermal).
- Plus de repli des stubs à la racine : si le scope parent n'existe pas dans la DSDT, le stub est ignoré (iASL refuse `Scope` vers un objet inexistant, Error 6161). Seuls les scopes prédéfinis (`\_SB`, `\_TZ`, `\_GPE`, `\_PR`, `\_SI`) peuvent être créés.

### Tests

- Test 16 : définition hors scope ignorée (stub `_SB` quand même créé), scope parent absent sans pollution racine.

## [1.0.12] - 2026-12-17

### Corrigé

- Plantage de `all` (`FileNotFoundError`) : la liste des SSDT passée à `--externals-from` était jointe par des **espaces** au lieu de virgules (`paste -sd, <<<"${tableau}"` produit une ligne unique que `paste` ne peut pas délimiter). La v1.0.11 n'a donc jamais pu injecter les stubs. Remplacé par `printf '%s\n' … | paste -sd, -`.

### Tests

- Test 15 : `cmd_patch` de bout en bout (diagnostic → externals-from → neuter-ietm), qui aurait détecté ce défaut dès la v1.0.10.

## [1.0.11] - 2026-12-17

### Corrigé

- `--externals-from` restait inopérant sur les tables réelles : les `External` désassemblées par iASL sont écrites **sans** backslash initial (`External (_SB_.AAC0, IntObj)`, `External (DDDR, IntObj)`) et l'expression régulière exigeait `\` en tête. Les stubs n'étaient donc jamais injectés (symptôme : `\_SB.IETM._OSC` toujours avorté après la v1.0.10).
- Types `External` élargis (`\w+Obj`) : `FieldUnitObj`, `DeviceObj`, `ThermalZoneObj`… étaient ignorés.
- Les `External` de type Device/ThermalZone/Processor/PowerRes ne reçoivent pas de stub `Name` (références gardées par `CondRefOf` côté DPTF).
- `leaf_name` : le backslash initial d'un nom racine (`\DDDR`) fuitait dans le stub généré (`Name (\DDDR, …)` — ASL invalide).
- `all` passe désormais **toutes** les SSDT à `--externals-from` : un symbole défini dans une autre SSDT ne reçoit plus de stub parasite.
- `defined_in_dsl` reconnaît les unités de champ (`IDMN,   16,`) : plus de stub racine en doublon d'un bloc `Field` existant.

### Tests

- Test 14 : externals SSDT sans backslash (forme réelle iASL), types variés, symbole défini dans une autre SSDT ignoré.

## [1.0.10] - 2026-12-16

### Corrigé

- `\_SB.IETM._OSC` (AE_NOT_FOUND résiduel) : la SSDT `DptfTb` écrit `\_SB.AAC0`, `\_SB.APSV` et `\_SB.ACRT` sans `CondRefOf`, mais ces symboles ne sont définis ni dans la DSDT ni dans aucune SSDT.
- Nouvelle option `--externals-from FICHIER1,FICHIER2` : les `External` des SSDT fournies qui ne sont définies nulle part reçoivent un stub dans la DSDT (bon scope, type respecté).
- `all` alimente cette option automatiquement avec les SSDT définissant `IETM._OSC` quand le diagnostic contient l'erreur `\_SB.IETM._OSC`.
- Correction de la recherche de `Scope` : backslash et underscores de padding (`\_SB_` vs `_SB`) désormais tolérés, les stubs atterrissent dans le bon scope.

### Tests

- Test 13 : stubs des symboles SSDT non définis, insertion dans `Scope (\_SB)`, recompilation iASL.

## [1.0.9] - 2026-12-16

### Ajouté
- **Override des SSDT** : `\_SB.IETM` et sa `Method (_OSC)` ne sont pas
  forcément dans la DSDT — cas réel du G15 5511 où ils viennent d'une
  SSDT (`External (\_SB_.IETM, DeviceObj)` seul dans la DSDT). `extract`
  désassemble désormais les SSDT ; quand la neutralisation est demandée,
  `patch` recherche la SSDT définissant `IETM._OSC`, la neutralise et la
  compile ; `build` inclut les SSDT neutralisées dans le cpio d'override
  à côté de la DSDT (le noyau accepte plusieurs tables)
- `collect_override_tables` factorise la construction du cpio

### Corrigé
- La neutralisation `--neuter-ietm` s'applique désormais même quand IETM
  est absent de la DSDT, via la SSDT concernée

## [1.0.8] - 2026-12-16

### Corrigé
- **Neutralisation `--neuter-ietm` échouait sur la table réelle**
  (« Périphérique IETM introuvable ») : la recherche ne gérait pas le
  chemin avec backslash (`Device (\_SB.IETM)`), ni les écritures
  relatives (`Device (IETM)`), ni une déclaration multiple de IETM
  (bloc vide + bloc complet, comme pour `Scope (_SB.PBTN)`). La méthode
  `_OSC` est désormais cherchée dans l'union des blocs `Scope`/`Device`
  IETM, jamais au-delà — le `_OSC` d'un autre périphérique ne peut pas
  être neutralisé par erreur

### Ajouté
- Test 11 : `Device (\_SB.IETM)` avec backslash, `_OSC` voisin de
  `PC00` en leurre, recompilation iASL vérifiée

## [1.0.7] - 2026-12-16

### Corrigé
- **`all` neutralise désormais automatiquement `\_SB.IETM._OSC`** quand le
  diagnostic rapporte l'erreur « Aborting method \_SB.IETM._OSC » : après
  correction du symbole `\_TZ.ETMD` (v1.0.1+) et résolution des Error 6163
  (v1.0.3 à v1.0.6), cette erreur subsistait au démarrage car `_OSC` ne
  parvenait pas à terminer son handshake DPTF ; le mode `--neuter-ietm`
  (retour d'un buffer neutre) est désormais appliqué par `all` sans
  manipulation manuelle — `patch --neuter-ietm` reste disponible

## [1.0.6] - 2026-12-16

### Corrigé
- **Error iASL 6163 pointée sur les lignes `External` elles-mêmes** (cas
  réel du G15 5511 : `External (\_SB.PC00.LPCB.ECDV.CMFC.{DLPN,EBID,IDMN,
  IDPC}, UnknownObj)`) : iASL rejette la déclaration d'un objet qu'il sait
  créé à l'exécution par une méthode de la table (`CMFC`). Ces `External`
  obsolètes sont désormais supprimées automatiquement — aucune référence
  au chemin complet n'existe ailleurs dans la table (vérifié), les
  références relatives restant couvertes par les `External` courtes

### Ajouté
- Test 10 : fixture reproduisant la structure exacte (région `DSMP`,
  `Field` racine, méthode `CMFC` dans `ECDV`, `External` complètes et
  courtes), avec recompilation iASL vérifiée

## [1.0.5] - 2026-12-16

### Corrigé
- **Error iASL 6163** avec des créateurs de type `CreateField`,
  `CreateByteField`, `CreateWordField`, `CreateDWordField`, `CreateQWordField`
  ou `CreateBitField` (typiques du contrôleur EC des Dell G-series : objets
  `DLPN`, `EBID`, `IDMN`, `IDPC` de `\_SB.PC00.LPCB.ECDV.CMFC`) : la
  recherche du créateur ne couvrait que `Name`/`OperationRegion`/`Mutex`/
  `Event`/`BankField`, elle inclut désormais les `Create*Field` et le
  déplacement au niveau du scope parent est validé par recompilation iASL

## [1.0.3] - 2026-12-16

### Corrigé
- **Error iASL 6163** (*Object is created temporarily in another method*) :
  le mode `--fix-iasl-log` localise désormais la définition créant l'objet
  (`Name`, `OperationRegion`, `Mutex`, `Event`, `BankField`) où qu'elle soit
  dans la table, la déplace hors de la méthode qui la contient et réécrit
  toutes les références (relatives et absolues) vers le chemin absolu
  résultant — cas concret : `DLPN`, `EBID`, `IDMN`, `IDPC` de
  `\_SB.PC00.LPCB.ECDV.CMFC` sur un Dell G15 5511, où `CMFC` est un scope
  contenant la méthode créatrice ; les `External` ne suffisent pas,
  validé par recompilation iASL
- `install.sh` : numéro de version aligné (affichait encore 1.0.0)

### Ajouté
- Tests 7 et 8 : fixtures reproduisant les 4 Error 6163 de la machine
  réelle (méthode créatrice directe, puis scope `CMFC` avec méthode
  interne et méthode homonyme leurres), avec recompilation iASL vérifiée

## [1.0.2] - 2026-12-16

### Corrigé
- **Répertoire de travail** : résolution du chemin **réel** du script
  (`readlink -f`) — installé via `install.sh`, `work/` atterrissait à côté du
  lien symbolique (`/usr/local/bin/work/`) au lieu de
  `/usr/local/share/dell-g15-acpi/work/`
- **Échec de compilation** : le résumé affiche maintenant les lignes
  `Error` d'iASL (précédemment seuls les `Remark` de fin étaient visibles)

### Ajouté
- **`patch`** : transmet automatiquement au patcheur les symboles manquants
  détectés par `diagnose` (`Could not resolve symbol [...]` du journal noyau),
  utile quand la DSDT réelle ne les expose pas comme la fixture de test

## [1.0.1] - 2026-12-16

### Corrigé
- **`install`** : l'override est désormais placé **en tête** de l'initrd au lieu
  d'être ajouté en fin de fichier — le noyau ne lisant les cpio qu'au début de
  l'initrd, l'override était ignoré sur les initrds compressés (toutes les
  distributions modernes)
- **`install`** : reconstruction systématique depuis la sauvegarde d'origine,
  rendant l'opération idempotente (plus de doublon d'override)
- **`patch_dsdt.py`** : le stub est inséré **dans** le `DefinitionBlock`
  (avant son accolade fermante) quand le scope parent n'existe pas ; il
  était ajouté après le bloc, produisant un ASL invalide
- **`diagnose`** : compteur « autres erreurs ACPI » toujours à zéro (regex
  BRE au lieu de ERE)

### Ajouté
- `DELL_G15_ACPI_INITRD` : chemin d'initrd explicite (tests et cas non standards)
- Tests 5 et 6 : stub sans `Scope (\_TZ)` (recompilation vérifiée) et ordre/idempotence de l'override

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
