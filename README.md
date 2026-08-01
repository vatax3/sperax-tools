# sperax-tools

Outils de reverse pour le tapis de marche **SPERAX_RM01** (module wi-linktech WLT6200).

## Checksum — resolu

Le CRC decrit comme « non casse » dans le doc protocole est un **CRC16 a polynome non
standard**, ce qui explique l'echec de la recherche contre les catalogues CRC usuels :

| parametre | valeur (forme normale) | valeur (forme reflechie, a implementer) |
|---|---|---|
| polynome | `0xE4C5` | `0xA327` |
| init | `0xA240` | `0x0245` |
| xorout | `0xF597` | `0xF597` |
| refin / refout | `true` / `true` | — |

Deux details non evidents :

- Le CRC couvre **uniquement `[CMD_HI, CMD_LO, payload…]`**. L'octet `F5` **et le champ
  `LEN` en sont exclus** — inhabituel, la plupart des protocoles incluent la longueur.
  Consequence pratique : une erreur sur `LEN` ne fait pas echouer le CRC, donc rien ne la
  signale a l'execution (le test `sperax-test` la verifie explicitement pour cette raison).
- Il est transmis **little-endian** (octet de poids faible d'abord), *puis* byte-stuffe.

Solution unique sur l'espace de recherche complet (polynome × init × xorout × reflexions ×
etendue couverte × endianness), verifiee contre les 42 trames capturees.

La table de correspondance vitesse→trame n'est donc plus necessaire : `Proto.speed(_:)`
genere n'importe quelle trame. Les vitesses hors plage capturee (> 3.8 mph) produisent des
trames valides, mais **le comportement du tapis au-dela de 3.8 mph n'est pas teste**.

## Format de trame

```
F5  [LEN]  [CMD_HI CMD_LO]  [payload…]  [CRC lo, hi — stuffe]  FA
```

`LEN` = taille totale de la trame, `F5` et `FA` inclus, **stuffing compte**.
Byte-stuffing : tout octet ≥ `0xF0` devient `F0 (octet - 0xF0)`.

Commandes connues : `0x0001` handshake · `0x0015` vitesse/stop · `0x0019` heartbeat
(~250 ms) et telemetrie en retour · `0x00D0` acquittement.

## Fragmentation BLE

Les trames de telemetrie annoncent `LEN` = 24-25 octets, or le MTU BLE par defaut ne laisse
que **20 octets utiles** par notification ATT. Elles arrivent donc **en deux notifications**.
Ce n'etait pas un defaut de reassemblage L2CAP de PacketLogger : il faut un reassembleur
`F5`/`LEN`/`FA` cote client. `Reassembler` s'en charge, et le CRC permet de valider chaque
trame reconstituee.

## Utilisation

```sh
swiftc -O Shared/SperaxProtocol.swift sniff/main.swift -o sperax-sniff && ./sperax-sniff
swiftc -O Shared/SperaxProtocol.swift test/main.swift  -o sperax-test  && ./sperax-test
```

`sperax-sniff` se connecte, souscrit, maintient le heartbeat et affiche chaque trame
reassemblee avec validation CRC. Il **surligne les octets qui changent** d'une trame de
telemetrie a la suivante — c'est le levier pour decoder le format : reglez une vitesse
connue, regardez quels octets bougent.

Commandes interactives : `1.4` regle la vitesse · `s` stop · `q` quitte ·
`raw F5...FA` envoie une trame arbitraire.

Au premier lancement macOS demande l'autorisation Bluetooth pour le Terminal.

## Application iOS

`app/` contient **SperaxWalk**, qui pilote le tapis et ecrit la seance dans Sante. Elle
partage `Shared/SperaxProtocol.swift` avec les outils CLI — une seule source de verite pour
le CRC et les trames.

Le `.xcodeproj` n'est pas versionne, il se regenere depuis `app/project.yml` :

```sh
cd app && xcodegen generate && open SperaxWalk.xcodeproj
```

Raison d'etre : l'app officielle SPX Fitness n'ecrit qu'un `HKWorkout` (categorie
« Exercices »), sans `distanceWalkingRunning` ni `stepCount` — les totaux quotidiens de
Sante ignorent donc les seances de tapis. SperaxWalk demande ces autorisations et ecrit les
`HKQuantitySample` horodates en plus de la seance.

Distance, pas et calories sont **calcules cote app** a partir des vitesses commandees
(l'app les connait, puisque c'est elle qui les envoie), pas lus dans la telemetrie du
tapis — ce qui la rend independante du format `0x0019` non decode. Les pas viennent de la
distance divisee par la longueur de pas, reglable dans l'ecran Reglages.

Le heartbeat sert aussi de securite : s'il s'arrete (app tuee, telephone hors de portee),
le watchdog du tapis coupe.

## Telemetrie — non resolu

Trames `cmd=0x0019` du tapis vers l'app, `LEN` 0x18/0x19 soit **17 octets de payload**.
Contenu suppose : vitesse courante, distance, temps, kcal. Non decode, faute de capture
complete — c'est ce que `sperax-sniff` doit fournir.

## Acquittement 0x00D0 — hypothese

Un seul echantillon : `F5 0B 00 D0 15 01 00 F0 0F D5 FA` (le `F0 0F` est le stuffing de
l'octet bas `0xFF` du CRC), soit `cmd=0x00D0`, payload `15 01 00`.
Lecture plausible : `[octet bas de la commande acquittee, sous-code, statut]` — ici l'ACK de
`0x0015`/sous-code `0x01`. **Non confirme**, un seul exemplaire ne permet pas de trancher.

## Sous-codes stop

`0x00` et `0x02` sont tous deux observes comme « stop » avec valeur `0x00`. Les deux
produisent des CRC valides. La difference eventuelle (pause vs arret complet) reste a tester.
