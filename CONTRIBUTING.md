# Contribuer à dell-g15-acpi

Merci de votre intérêt ! Ce projet corrige un défaut de firmware précis des
Dell G-series ; les contributions bienvenues sont : corrections de bugs,
nouveaux tests, documentation, et prise en charge de variantes du bug
constatées sur d'autres modèles.

## Signaler un bug

Ouvrez une [issue](https://github.com/RaJharit77/dell-g15-acpi/issues) avec :

1. Le modèle exact (`cat /sys/class/dmi/id/product_name`) et la version du BIOS.
2. Le résultat de `sudo ./dell-g15-acpi-fix.sh diagnose` (fichier
   `work/diagnostic.txt`) — **retirez toute information personnelle**.
3. Si la compilation échoue : `work/build/iasl.log`.
4. Votre distribution et la version du noyau (`uname -r`).

## Proposer une modification

1. Forkez, créez une branche dédiée (`feat/…` ou `fix/…`).
2. Vérifiez localement avant de pousser :
   ```bash
   shellcheck -S warning dell-g15-acpi-fix.sh install.sh tests/run-tests.sh
   bash -n dell-g15-acpi-fix.sh install.sh tests/run-tests.sh
   python3 -m py_compile patch_dsdt.py
   sudo apt install acpica-tools   # si absent
   ./tests/run-tests.sh
   ```
3. La CI (`.github/workflows/ci.yml`) exécute ces mêmes vérifications : le PR
   doit passer au vert.
4. Commits clairs, en français ou en anglais, un sujet par commit.

## Bonnes pratiques spécifiques au projet

- Ne modifiez jamais la logique d'extraction/compilation sans ajouter un cas
  de test dans `tests/run-tests.sh` (la DSDT de test y reproduit le bug).
- Le patcheur doit rester **générique** : pas de codage en dur de modèles ;
  la détection des symboles manquants doit continuer de fonctionner pour
  toute la gamme G.
- Toute option du patcher doit être documentée dans le README et, si elle
  change le comportement AML produit, dans `docs/ANALYSE-ACPI.md`.
- Les chaînes bash simple-quoted ne doivent pas contenir d'apostrophe droite
  (typographie française avec apostrophes courbes, voir `SC1112`).

## Licence

En contribuant, vous acceptez que vos contributions soient publiées sous la
[licence MIT](LICENSE) du projet.
