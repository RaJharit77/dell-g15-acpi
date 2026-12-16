# Analyse technique des erreurs ACPI ciblées

## Modèles concernés

Dell G-series : **G3 (3579/3779), G5 (5587/5590/5500), G7 (7588/7700),
G15 (5510/5511/5515/5520/5525), G16 (7630)**. Le défaut étant dans le
firmware commun à la gamme, tout modèle G affichant ces messages peut être
corrigé par l'outil — la correction n'est liée à aucun modèle précis.

## Les messages

```
kernel: ACPI Error: Aborting method \_SB.IETM._OSC due to previous error (AE_NOT_FOUND) (20251212/psparse-543)
kernel: ACPI BIOS Error (bug): Could not resolve symbol [\_TZ.ETMD], AE_NOT_FOUND (20251212/psargs-365)
```

## Cause racine

Les firmwares des Dell G-series (G3/G5/G7/G15/G16 notamment) contiennent un
périphérique thermique `\_SB.IETM` (*Intel Embedded Thermal Monitor*, utilisé
par la pile Intel DPTF / Dynamic Tuning). Sa méthode `_OSC` (evaluation de
capacités OS/firmware) référence l'objet `\_TZ.ETMD` défini dans le *thermal
zone* namespace `\_TZ`.

Or, dans ces firmwares, l'objet `\_TZ.ETMD` **n'est pas défini** dans la
table : le code AML pointe vers un symbole absent. À l'exécution :

1. Le noyau évalue `\_SB.IETM._OSC` (typiquement à l'initialisation de la
   pile thermique, `acpi_thermal`/DPTF).
2. L'interpréteur ACPICA doit résoudre `\_TZ.ETMD` pendant l'analyse des
   arguments (`psargs-365`) → `AE_NOT_FOUND`, remonté comme
   *ACPI BIOS Error (bug)*.
3. La méthode appelante `\_SB.IETM._OSC` est avortée
   (`psparse-543`, *Aborting method … due to previous error*).

Les deux lignes décrivent donc le **même incident** : la seconde est la cause,
la première sa conséquence. Elles se répètent à chaque évaluation, ce qui peut
represente des centaines de lignes par démarrage dans `journalctl -k`.

## Pourquoi l'outil patche la DSDT

Le défaut étant dans le firmware, trois voies existent :

| Voie | Avantage | Inconvénient |
|---|---|---|
| Mise à jour BIOS Dell | Corrige à la source | Pas toujours disponible ; dépend de Dell |
| Paramètre noyau / filtre logs | Masque le message | L'erreur reste ; aucune option ne répare la table |
| **Override de la DSDT** | Corrige réellement la table au démarrage | Maintien à refaire si le BIOS change |

L'outil implémente la troisième : il ne touche **jamais** au firmware ni au
disque de démarrage autrement que par l'initrd, avec sauvegarde et
restauration en une commande (`sudo install.sh --uninstall` retire l'outil ;
`dell-g15-acpi-fix uninstall` restaure l'initrd).

### Mécanisme d'override (CONFIG_ACPI_TABLE_UPGRADE)

1. La DSDT corrigée est compilée en AML (`dsdt.aml`).
2. Elle est empaquetée dans une archive cpio contenant
   `kernel/firmware/acpi/dsdt.aml`.
3. Cette archive est **concaténée à l'initrd** (ou fournie comme *early
   initrd* avant celui-ci dans GRUB — voir variante plus bas).
4. Très tôt au démarrage, `acpi_table_initrd_scan()` parcourt le cpio et
   remplace chaque table dont la signature correspond (`DSDT`) avant
   l'installation des tables dans l'interpréteur ACPICA.

Vérification du support :

```bash
grep CONFIG_ACPI_TABLE_UPGRADE "/boot/config-$(uname -r)"
# attendu : CONFIG_ACPI_TABLE_UPGRADE=y
```

Variante GRUB (sans toucher à l'initrd) : copier
`work/build/acpi_override.img` dans `/boot/efi/EFI/<distro>/` puis, dans
`/etc/grub.d/40_custom`, ajouter **avant** la ligne `initrd` principale :

```
initrd /EFI/<distro>/acpi_override.img
initrd /EFI/<distro>/initrd.img
```

puis `grub-mkconfig -o /boot/grub/grub.cfg`. Le script officiel de ce dépôt
utilise la méthode initrd (plus simple et indépendante du chargeur).

## Ce que fait exactement le stub

Le patcheur injecte en fin de table :

```asl
Scope (\_TZ)
{
    Method (ETMD, <n>, NotSerialized)
    {
        // Stub : valeur neutre pour éviter AE_NOT_FOUND
        Return (Zero)
    }
}
```

- `<n>` est déduit du plus grand nombre d'arguments observé aux points
  d'appel `ETMD (...)` et des déclarations `External (\_TZ.ETMD, MethodObj, n)`.
- Si le symbole est utilisé comme donnée (et non comme méthode), un
  `Name (ETMD, Zero)` est généré à la place.
- Résultat : `\_TZ.ETMD` se résout, `_OSC` s'exécute jusqu'au bout, plus
  aucune des deux erreurs n'est émise.

La valeur de retour `Zero` est volontairement neutre : la méthode manquante
n'a jamais pu s'exécuter avant le patch, le système ne « perd » donc aucun
comportement fonctionnel — il cesse simplement de planter à sa résolution.

### Option `--neuter-ietm`

Si le simple stub ne suffit pas (par exemple d'autres symboles manquants dans
le même chemin d'exécution), l'option remplace le corps entier de
`\_SB.IETM._OSC` par le retour d'un buffer neutre (la norme ACPI impose un
type Buffer pour `_OSC`, vérifié par iASL et par l'interpréteur) :

```asl
Method (_OSC, 4, NotSerialized)
{
    // Stub : buffer neutre, _OSC exige un Buffer
    Return (Buffer (One) { 0x00 })
}
```

Conséquence : le périphérique `IETM` ne négocie plus ses capacités avec l'OS.
La pile thermique standard du noyau continue de fonctionner, mais les
fonctionnalités DPTF avancées liées à ce périphérique peuvent être absentes.
C'est un dernier recours assumé, à activer explicitement.

## Vérification après redémarrage

```bash
dmesg | grep -iE 'ACPI table override|IETM|ETMD'
#   « ACPI table override requested for [DSDT] » → override actif
#   aucune nouvelle ligne IETM/ETMD en erreur → correction effective
```

## Références

- Kernel docs : *ACPI tables upgrade via initrd*
  https://docs.kernel.org/admin-guide/acpi/initrd_table_override.html
- Arch Wiki : *ACPI overlays* https://wiki.archlinux.org/title/ACPI_overlays
- ACPICA (spécification ACPI, iASL) https://www.acpica.org/
