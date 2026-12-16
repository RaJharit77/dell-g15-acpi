# dell-g15-acpi

Outil de correction des erreurs ACPI qui polluent les journaux noyau des
**Dell G-series** : **G3, G5, G7, G15 et G16** (3579/3779, 5587/5590,
5511/5520/5525, 7630, et modèles proches) :

```
kernel: ACPI Error: Aborting method \_SB.IETM._OSC due to previous error (AE_NOT_FOUND) (psparse-543)
kernel: ACPI BIOS Error (bug): Could not resolve symbol [\_TZ.ETMD], AE_NOT_FOUND (psargs-365)
```

La cause est un **défaut du firmware (BIOS) Dell** commun à ces gammes : la
DSDT référence la méthode `\_TZ.ETMD` (gestion thermique Intel — IETM,
*Intel Embedded Thermal Monitor* / Dynamic Tuning) qui n'existe pas dans la
table. Chaque évaluation de `\_SB.IETM._OSC` échoue alors avec
`AE_NOT_FOUND`. L'outil reconstruit la DSDT en injectant un stub pour les
symboles manquants — **quelle que soit la série G concernée** — puis la
remplace au démarrage via le mécanisme noyau **d'override ACPI par initrd**
(`CONFIG_ACPI_TABLE_UPGRADE`).

> ⚠️ **Avant tout : mettez à jour votre BIOS.** Dell a corrigé des erreurs
> IETM dans certaines versions du firmware. Si une mise à jour existe pour
> votre modèle, c'est la solution propre et elle rend cet outil inutile.
> https://www.dell.com/support/ (entrez votre Service Tag)

## Contenu du dépôt

| Fichier | Rôle |
|---|---|
| `install.sh` | Installation système (`dell-g15-acpi-fix` dans le PATH) ou utilisateur, avec désinstallation |
| `dell-g15-acpi-fix.sh` | Outil principal : diagnostic, extraction, patch, compilation, installation, désinstallation |
| `patch_dsdt.py` | Patcheur ASL : détecte tout symbole manquant et injecte des stubs |
| `docs/ANALYSE-ACPI.md` | Analyse technique des erreurs et de la correction |
| `work/` | Répertoire de travail généré (ignoré par git) |

## Prérequis

- Un Dell de la gamme G (G3/G5/G7/G15/G16) sous Linux avec un noyau compilé
  avec `CONFIG_ACPI_TABLE_UPGRADE=y` (activé par défaut sur Debian, Ubuntu,
  Fedora, Arch, etc. — l'outil le vérifie).
- `python3` et les outils ACPI :

```bash
# Debian / Ubuntu
sudo apt install acpica-tools cpio python3
# Fedora
sudo dnf install acpica-tools cpio python3
# Arch
sudo pacman -S acpica cpio python3
```

## Installation

### Via les paquets de la [page Releases](https://github.com/RaJharit77/dell-g15-acpi/releases)

```bash
# Debian, Ubuntu, Mint, Pop!_OS… (résout automatiquement acpica-tools, cpio, python3)
sudo apt install ./dell-g15-acpi_1.1.0_all.deb

# Fedora, RHEL, CentOS, openSUSE
sudo dnf install ./dell-g15-acpi-1.1.0-1.noarch.rpm
# ou : sudo zypper install ./dell-g15-acpi-1.1.0-1.noarch.rpm

# Arch, Manjaro, EndeavourOS
sudo pacman -U dell-g15-acpi-1.1.0-1-any.pkg.tar.zst

# Toute autre distribution : archive + installation manuelle
tar -xzf dell-g15-acpi-1.1.0.tar.gz
cd dell-g15-acpi-1.1.0 && sudo ./install.sh
```

Vérifiez les fichiers avec `SHA256SUMS` fourni dans la release.

### Depuis le dépôt (git)

```bash
git clone https://github.com/RaJharit77/dell-g15-acpi.git
cd dell-g15-acpi

# Installation système : la commande « dell-g15-acpi-fix » devient globale
sudo ./install.sh

# Variante sans root : installation dans ~/.local
./install.sh --user

# Préfixe personnalisé
sudo ./install.sh --prefix=/opt

# Vérifier les dépendances uniquement, sans installer
sudo ./install.sh --no-deps   # (échoue si des dépendances manquent)

# Désinstallation
sudo ./install.sh --uninstall
```

`install.sh` vérifie les dépendances, copie les scripts dans
`<prefix>/share/dell-g15-acpi/`, crée le lien `<prefix>/bin/dell-g15-acpi-fix`
et installe la documentation. L'outil installé retrouve `patch_dsdt.py`
automatiquement (variable `DELL_G15_ACPI_PATCHER` également disponible).

### Reconstruire les paquets

Les paquets sont régénérables depuis le dépôt avec
`packaging/build-packages.sh` (nécessite `dpkg-deb`, `rpmbuild`, `tar` + `zstd`
selon les formats souhaités — les formats dont l'outil manque sont ignorés) :

```bash
./packaging/build-packages.sh          # → dist/ (.deb .rpm .pkg.tar.zst .tar.gz)
```

Les releases sont aussi produites **automatiquement** par GitHub Actions
(`.github/workflows/release.yml`) : pousser un tag `v*` (ex. `git tag v1.1.1
&& git push origin v1.1.1`) construit les paquets et publie la release avec
les artefacts.

## Utilisation rapide

```bash
# 1. Vérifier que les erreurs ciblées sont bien présentes (affiche le modèle détecté)
sudo dell-g15-acpi-fix diagnose

# 2. Chaîne complète : extraction de la DSDT, patch, compilation, installation
sudo dell-g15-acpi-fix all

# 3. Redémarrer, puis revérifier
sudo reboot
# …après redémarrage :
sudo dell-g15-acpi-fix diagnose
```

Sans installation, utilisez `./dell-g15-acpi-fix.sh` depuis le dépôt.
La commande `all` exécute `deps → diagnose → extract → patch → build → install`.

## Commandes détaillées

| Commande | Description |
|---|---|
| `deps` | Vérifie (et installe si possible) les dépendances |
| `diagnose` | Analyse `dmesg` + `journalctl -k`, détecte le modèle G-series, écrit `work/diagnostic.txt` |
| `extract` | `acpidump -b` puis `iasl -d` : produit `work/tables/dsdt.dsl` (root requis) |
| `patch` | Applique `patch_dsdt.py` à la DSDT décompilée → `work/patched/dsdt.dsl` |
| `build` | Compile avec iASL (avec corrections automatiques en cas d'échec) et construit `work/build/acpi_override.img` |
| `install` | Sauvegarde l'initrd courant puis y ajoute l'override (root requis) |
| `uninstall` | Restaure l'initrd depuis la sauvegarde `.bak-acpi-fix` (root requis) |
| `all` | Chaîne complète |
| `help` | Aide |

Exemples :

```bash
# Étape par étape
sudo dell-g15-acpi-fix extract
dell-g15-acpi-fix patch
dell-g15-acpi-fix build
sudo dell-g15-acpi-fix install

# Passer des options au patcheur
dell-g15-acpi-fix patch --symbols '\_TZ.ETMD' --neuter-ietm
```

## Comment ça marche

1. **Extraction** — `acpidump -b` copie les tables ACPI de la machine en
   binaire ; `iasl -d` décompile la DSDT en ASL lisible (`dsdt.dsl`).
2. **Patch** — `patch_dsdt.py` repère les objets déclarés mais jamais définis
   (ici `\_TZ.ETMD`, référencé par `\_SB.IETM._OSC`) et injecte à la fin de la
   table un stub neutre :
   ```asl
   Scope (\_TZ)
   {
       Method (ETMD, 0, NotSerialized)
       {
           Return (Zero)
       }
   }
   ```
   Le nombre d'arguments du stub est déduit des appels présents dans la table
   et des déclarations `External`. La détection est **générique** : si votre
   G3/G5/G7/G16 présente un autre symbole manquant, il est traité de la même
   façon. Avec `--neuter-ietm`, le corps entier de `\_SB.IETM._OSC` est
   remplacé par `Return (Zero)` : solution radicale si le stub simple ne
   suffit pas (voir limites plus bas).
3. **Compilation** — iASL recompile l'ASL en AML (`dsdt.aml`). Les avertissements
   de décompilation classiques sont filtrés ; si des symboles résiduels sont
   signalés, ils sont corrigés automatiquement (jusqu'à 3 tentatives).
4. **Override** — l'AML est placé dans une archive cpio
   `kernel/firmware/acpi/dsdt.aml`, ajoutée à l'initrd. Au démarrage, le noyau
   charge la table de l'initrd **à la place** de celle du BIOS
   ([doc noyau : initrd_table_override](https://docs.kernel.org/admin-guide/acpi/initrd_table_override.html)).

Le fichier d'origine est conservé : `<initrd>.bak-acpi-fix`, restaurable avec
`sudo dell-g15-acpi-fix uninstall`.

## Options de `patch_dsdt.py`

| Option | Effet |
|---|---|
| `--symbols '\_TZ.ETMD,...'` | Force la création de stubs pour les symboles listés |
| `--neuter-ietm` | Neutralise complètement `\_SB.IETM._OSC` (`Return (Zero)`) |
| `--fix-iasl-log iasl.log` | Crée des stubs pour les symboles signalés par un journal iASL |

## Dépannage

**Les erreurs réapparaissent après un `update-initramfs` / `dracut` / `mkinitcpio`.**
Normal : la régénération de l'initrd efface l'override. Relancez
`sudo dell-g15-acpi-fix install`.

**`install` répond « CONFIG_ACPI_TABLE_UPGRADE » manquant.**
Votre noyau ne supporte pas l'override par initrd. Utilisez un noyau de votre
distribution (tous les noyaux génériques l'ont) ou l'alternative GRUB décrite
dans `docs/ANALYSE-ACPI.md`.

**iASL échoue à compiler malgré les corrections automatiques.**
Consultez `work/build/iasl.log`. Les tables OEM décompilées produisent parfois
des erreurs non liées à notre patch ; ouvrez une issue avec ce journal.

**La gestion thermique / le mode performance semble différent après le patch.**
Le stub renvoie une valeur neutre : il supprime l'erreur mais ne réimplémente
pas la logique BIOS manquante. Si cela pose problème, utilisez `uninstall`.
Le comportement par défaut du BIOS étant de toute façon erroné (méthode
absente), aucun fonctionnement correct n'est perdu.

**Mon modèle G n'est pas dans la liste.**
L'outil ne dépend pas du modèle : il corrige les symboles manquants de la
table extraite de *votre* machine. Lancez `diagnose` : le modèle détecté est
affiché, et tout symbole absent est corrigé automatiquement. Si les erreurs
persistent, ouvrez une issue avec `work/diagnostic.txt` et
`work/build/iasl.log`.

**Vérifier que l'override est bien actif après redémarrage :**

```bash
dmesg | grep -i 'ACPI table override'
# ou
sudo dell-g15-acpi-fix diagnose   # plus de nouvelles erreurs IETM/ETMD
```

## Limites et avertissements

- Le patch **ne répare pas le firmware** : il masque proprement des références
  cassées. Une mise à jour Dell restant la vraie solution, vérifiez-la d'abord.
- `--neuter-ietm` désactive l'échange _OSC du périphérique thermique Intel :
  certains mécanismes de régulation fine (Intel DPTF/Dynamic Tuning) peuvent
  s'en trouver affectés. À réserver aux cas où le stub simple ne suffit pas.
- Testez toujours un redémarrage avec l'initrd de secours à portée de main
  (la sauvegarde `.bak-acpi-fix` + un live USB suffisent en pratique).

## Références

- [Noyau Linux — ACPI table upgrade via initrd](https://docs.kernel.org/admin-guide/acpi/initrd_table_override.html)
- [Arch Wiki — ACPI overlays](https://wiki.archlinux.org/title/ACPI_overlays)
- [ACPICA / iASL](https://www.acpica.org/)
- Détection des erreurs : `ACPI Error: Aborting method \_SB.IETM._OSC`,
  `Could not resolve symbol [\_TZ.ETMD]` (rapports présents sur les Dell
  G3/G5/G7 et G15 5511/5520 sous noyaux ≥ 5.x)
