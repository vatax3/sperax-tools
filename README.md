# sperax-tools

Outils de reverse pour le tapis de marche **SPERAX_RM01** (module wi-linktech WLT6200).

## Source

Deux sources se recoupent : les 42 trames capturees par PacketLogger, et le code de l'app
officielle **SPX Fitness 1.1.5**. C'est une app Flutter : la logique protocole est dans le
snapshot Dart AOT `libapp.so`, decompile avec [blutter](https://github.com/worawit/blutter).
Rien n'est obfusque, les chemins de source sont intacts (`blue/tools/crc_tools.dart`,
`blue/commands/fold_run_commands.dart`, `blue/repository/fold_run_repository.dart`).

Le RM01 est traite par l'app comme un **« fold run »** (`FoldRunCommands`), pas comme un
`WalkCommands` — ce dernier est un tout autre protocole, pour d'autres appareils Sperax.

## Checksum — resolu

Le CRC decrit comme « non casse » dans le doc protocole est un **CRC16 a polynome non
standard**, d'ou l'echec de la recherche contre les catalogues usuels :

| parametre | valeur |
|---|---|
| polynome | `0xE4C5` (forme normale) / `0xA327` (reflechie, celle du code) |
| init | `0xFFFF` |
| xorout | aucun |
| refin / refout | `true` / `true` |

Deux details non evidents :

- Le CRC couvre **`[F5, LEN, CMD_HI, CMD_LO, payload…]`**, `F5` et `LEN` **inclus** — mais
  avec la valeur de `LEN` **d'avant le stuffing**. L'emetteur calcule le CRC sur la trame
  non stuffee, puis corrige `LEN` en le stuffant : le CRC ne couvre donc jamais le `LEN`
  reellement transmis. `Proto.parse` reconstruit la valeur d'origine (`inner.count + 3`)
  au lieu de lire l'octet recu, et verifie `LEN` separement (`lenValid`).
- Il est transmis **little-endian** (octet de poids faible d'abord), *puis* byte-stuffe.

Une recherche exhaustive sur les 42 trames avait d'abord donne un jeu de parametres
different (`init 0xA240`, `xorout 0xF597`, CRC limite a `[CMD, payload]`). Il regenere les
42 trames a l'octet pres — les longueurs capturees ne suffisent pas a les departager — mais
il **diverge des la premiere trame d'une autre forme**, dont la telemetrie `0x0019` : elle
aurait ete rejetee en silence. Ce sont les parametres ci-dessus, lus dans `CrcTools.getCRC`,
qui font foi.

La table de correspondance vitesse→trame n'est plus necessaire : `Proto.speed(_:incline:)`
genere n'importe quelle trame. Les vitesses hors plage capturee (> 3.8 mph) produisent des
trames valides, mais **le comportement du tapis au-dela de 3.8 mph n'est pas teste**.

## Format de trame

```
F5  [LEN]  [CMD_HI CMD_LO]  [payload…]  [CRC lo, hi]  FA
    \_______________________________________________/
                 stuffe, sauf F5 et FA
```

`LEN` = taille totale de la trame, `F5` et `FA` inclus, **stuffing compte** (voir ci-dessus
pour la subtilite au calcul du CRC). `CMD_HI` vaut toujours `00`.
Byte-stuffing : tout octet ≥ `0xF0` devient `F0 (octet - 0xF0)`.

Commandes connues : `0x0001` handshake · `0x0015` controle · `0x0019` requete de telemetrie
(~250 ms) et reponse du tapis · `0x00D0` acquittement. L'app en connait d'autres, non
utilisees ici : `0x0013` unites metrique/imperial · `0x0016` vibration · `0x0017` remise a
zero des compteurs · `0x001A` lecture de tous les compteurs · `0x001D` numero de serie ·
`0x000C` renommage BLE · `0x0002` restart.

## Commande 0x0015 — controle

Payload de 3 octets : `[sous-code, vitesse × 10, inclinaison]`.

| sous-code | effet |
|---|---|
| `0x00` | arret — **les compteurs du tapis sont remis a zero** |
| `0x01` | reglage vitesse + inclinaison |
| `0x02` | pause — compteurs conserves |
| `0x03` | marche arriere (`倒走` dans l'app) — non teste sur le RM01 |

Ceci tranche la question laissee ouverte : les deux trames captees comme « stop » sont deux
commandes differentes. Le 3e octet n'est pas un remplissage mais l'**inclinaison** (0-10 sur
les modeles motorises) ; l'app envoie 0 sur le RM01, qui n'en a pas.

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
swiftc -O Shared/SperaxProtocol.swift app/SperaxWalk/WorkoutRecorder.swift \
       test/recorder/main.swift -o sperax-test-recorder && ./sperax-test-recorder
```

Le second teste la logique de seance de l'app : cumul des pas par-dessus les remises a
zero du tapis, paliers, reprise apres terminaison de l'app.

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

### Installation sur un iPhone

```sh
./install.sh
```

Compile, installe et lance sur l'iPhone appaire. Le `.xcodeproj` n'est pas
versionne : il est regenere a chaque fois depuis `app/project.yml`.

Un **compte Apple gratuit suffit** — l'entitlement HealthKit est accorde, contrairement a
ce qu'on pourrait craindre. Seule contrainte : le profil de provisionnement **expire au bout
de 7 jours** et l'app cesse alors de se lancer. Il n'y a rien a reparer, il suffit de
relancer `./install.sh` : l'app est reinstallee par-dessus et ses reglages sont conserves.
Un compte payant porte cette limite a un an.

Si vous forkez, remplacez `DEVELOPMENT_TEAM` dans `app/project.yml` par votre propre Team ID
(Xcode → Settings → Accounts). Il vit la et non dans l'interface de Xcode, car le
`.xcodeproj` genere ecraserait toute selection faite dans « Signing & Capabilities ».

Raison d'etre : l'app officielle SPX Fitness n'ecrit qu'un `HKWorkout` (categorie
« Exercices »), sans `distanceWalkingRunning` ni `stepCount` — les totaux quotidiens de
Sante ignorent donc les seances de tapis. SperaxWalk demande ces autorisations et ecrit les
`HKQuantitySample` horodates en plus de la seance.

Les **pas viennent du capteur du tapis** (telemetrie `0x0019`). Comme le tapis remet son
compteur a zero a chaque arret, `WorkoutRecorder` cumule les increments plutot que de lire
un total. HealthKit voulant des echantillons horodates alors que le tapis ne donne qu'un
cumul, le total est reparti entre les paliers au prorata de leur distance : les totaux du
jour sont justes, seule la repartition intra-seance est approchee.

Distance et calories restent **calculees cote app** a partir des vitesses commandees (l'app
les connait, puisque c'est elle qui les envoie) : la distance du tapis est dans une unite
non encore determinee. La longueur de pas reglable dans l'ecran Reglages ne sert plus que de
repli, si le tapis ne rapporte aucun pas.

Le heartbeat sert aussi de securite : s'il s'arrete (app tuee, telephone hors de portee),
le watchdog du tapis coupe.

Distance et calories suivent la vitesse **reelle** du tapis, lue dans la telemetrie, et
non la consigne : une pause par la telecommande, les boutons du tapis ou le verrou de
securite est donc bien comptee comme un arret. La consigne affichee se recale d'elle-meme
sur le tapis quand il est regle hors de l'app.

### Live Activity, Siri et bouton Action

Pendant une seance, une Live Activity affiche vitesse, chrono, distance et pas sur l'ecran
verrouille et dans la Dynamic Island, avec des boutons −0,1 / pause / +0,1. Elle est
mise a jour par l'app elle-meme, sans serveur push : l'app reste vivante en
arriere-plan grace au Bluetooth. Le chrono defile seul ; le reste est pousse a chaque
changement de vitesse, sinon toutes les 10 s. Si l'app est tuee, la Live Activity
s'affiche « App inactive » au bout d'une minute.

Les boutons sont des `LiveActivityIntent`, executes dans l'app. Les memes actions sont
proposees a Siri (« Accélère avec SperaxWalk », « Pause avec SperaxWalk »), a l'app
Raccourcis et au bouton Action ; Raccourcis propose en plus « Régler la vitesse du tapis ».

Elle vit dans une extension widget (`app/SperaxWalkWidget`). Avec un compte gratuit, cette
extension consomme un App ID de plus — la limite est de 10 par 7 jours.

### Programmes, objectifs et historique

Avant la seance, on peut choisir un **programme** (Progressif 20 min, Intervalles 30 min,
Endurance 45 min, Bureau 60 min) : l'app enchaine elle-meme les paliers de vitesse, et
une pause suspend le programme. On peut aussi fixer un **objectif** de duree, de distance
ou de pas. Changements de palier et objectif atteint donnent une notification et un
retour haptique, y compris ecran eteint : tout avance sur la telemetrie du tapis, pas
sur un `Timer`.

L'**historique** (icone horloge) garde chaque seance de plus d'une minute avec sa courbe
de vitesse, dans `Documents/historique.json`.

Reglages → Affichage → **Vitesse en km/h** : l'affichage seul change, le tapis reste
pilote en mph et les boutons font toujours ±0,1 mph.

### Apple Watch

L'app montre (`app/SperaxWalkWatch`) mesure le pouls pendant la seance. L'iPhone la
lance au demarrage d'une seance ; elle ouvre une `HKWorkoutSession` mirroree vers
l'iPhone (iOS 17 / watchOS 10), par laquelle elle envoie le pouls et recoit la vitesse.
Le pouls s'affiche dans l'app et la Live Activity, et il est ecrit dans Sante avec la
seance. La montre abandonne sa propre seance pour ne pas la doubler. Sans montre, rien ne
change. Encore un App ID de plus avec un compte gratuit (app, widget, montre : 3).

### Priorite des sources dans Sante — indispensable

Sante **n'additionne pas les sources**. Sur un intervalle donne il n'en retient qu'une, la
plus prioritaire, et ignore les autres — c'est sa protection contre le double comptage. Le
podometre de l'iPhone couvrant les memes creneaux, il gagne par defaut, et sous-compte
lourdement une marche sur tapis (le telephone ne balance pas au bout du bras).

Il faut donc, une fois pour toutes : Sante → Parcourir → Activite → **Pas** → *Sources de
donnees et acces* → **Modifier** → faire passer SperaxWalk **au-dessus de l'iPhone**. Idem
pour **Distance a pied et a velo**. Rien a faire pour « Exercices » : les seances ne sont pas
dedoublonnees par priorite, elles coexistent toutes.

L'app ecrit en consequence le total complet de chaque seance, sans soustraire ce que les
autres sources ont compte.

### Longueur de pas

Elle ne sert qu'a l'import de l'historique et de repli, mais elle y determine directement la
justesse du resultat. Inutile de la deviner : en seance l'app connait la distance parcourue
et le tapis compte les vrais pas, donc leur rapport la **mesure**. Elle est affichee dans les
reglages avec un bouton pour l'adopter, au-dela de 200 pas.

### Arriere-plan

Une marche longue se poursuit ecran eteint ou dans une autre app. Deux mecanismes le
permettent : le mode `bluetooth-central`, et un heartbeat **auto-entretenu** — chaque trame
de telemetrie declenche la suivante. Un `Timer` ne se declenche pas quand l'app est
suspendue, alors qu'un evenement BLE la reveille, et le tapis en fournit 4 par seconde. La
seance est en outre ecrite sur disque a chaque changement : si iOS tue l'app malgre tout,
elle est rechargee au lancement.

### Import de l'historique

L'app officielle ecrit un `HKWorkout` par seance, mais aucun `HKQuantitySample` : ces seances
sont visibles dans « Exercices » sans jamais compter dans les totaux quotidiens. Reglages →
**Importer l'historique** comble ce trou a posteriori, en ecrivant distance et pas pour
chaque seance passee. Les pas y sont forcement **estimes** depuis la distance — le tapis ne
peut plus etre interroge pour une seance passee, d'ou l'importance de la longueur de pas.

L'ecran ne compare que **les echantillons ecrits par l'app elle-meme**, jamais ceux des
autres sources : puisque Sante n'en retient qu'une, soustraire ce que l'iPhone a compte
donnerait un total faux. « Reecrire » efface nos echantillons d'une seance avant de la
reecrire — necessaire apres avoir corrige la longueur de pas, car les echantillons d'une
meme source, eux, s'additionnent.

## Telemetrie 0x0019 — resolu

Le tapis repond a chaque requete `0x0019` par une trame `LEN` 0x18/0x19, soit **17 octets de
payload**. Decoupage lu dans `FoldRUnRepository.handleCharacteristic`, noms de champs
recuperes en croisant avec la page de diagnostic de l'app (`free_fold_page.dart`), qui les
etiquette en clair.

| octet(s) du payload | taille | champ |
|---|---|---|
| 0 | u8 | inutilise par l'app |
| 1 | u8 | verrou de securite |
| 2 | u8 | etat (table ci-dessous) |
| 3 | u8 | etat de la main courante |
| 4 | u8 | unites : 0 metrique, 1 imperial |
| 5-6 | u16 BE | temps ecoule, en secondes |
| 7-8 | u16 BE | distance, **unite non determinee** (affichee brute par l'app) |
| 9-10 | u16 BE | calories × 10 |
| 11-12 | u16 BE | **pas** |
| 13 | u8 | vitesse × 10 |
| 14 | u8 | inclinaison |
| 15 | u8 | lu mais inutilise par l'app |
| 16 | u8 | palier de vibration |

Les entiers 16 bits sont **big-endian**, a l'inverse du CRC.

Etats (octet 2) : `0x00` arret (compteurs remis a zero) · `0x01` pause (compteurs conserves)
· `0x02` pause avec remise a zero differee · `0x03` erreur · `0x04` verrou de securite
retire · `0x0F` deceleration · `0x10` en marche · `0x11`-`0x13` decompte de depart 1-2-3 ·
`0x20` marche arriere · `0x50` vibration · `0xF0` veille (ecran eteint).

**Le tapis compte donc bien les pas lui-meme** — c'est un capteur, pas une estimation.
Reste a determiner sur le materiel : l'unite de la distance, et si le compteur de pas est
remis a zero par autre chose que la commande `0x00`.

## Acquittement 0x00D0 — hypothese

Un seul echantillon : `F5 0B 00 D0 15 01 00 F0 0F D5 FA` (le `F0 0F` est le stuffing de
l'octet bas `0xFF` du CRC), soit `cmd=0x00D0`, payload `15 01 00`.
Lecture plausible : `[octet bas de la commande acquittee, sous-code, statut]` — ici l'ACK de
`0x0015`/sous-code `0x01`. **Non confirme** : l'app ne decode pas cette commande, et un seul
exemplaire ne permet pas de trancher.

L'app mesure desormais cette unite : Reglages → Diagnostic → « 1 unite de distance »
compare, sur la seance en cours, la distance calculee au compteur brut du tapis, et
propose l'unite plausible la plus proche. Une seance de quelques centaines de metres
suffit a trancher.

## Sniff de la telemetrie

`sperax-sniff` decode et affiche desormais les champs `0x0019` en clair. Reste a lever sur
le materiel :

- l'unite de la distance (octets 7-8) — marcher une distance connue et lire la valeur ;
- ce que valent les octets 0 et 15, que l'app lit sans les utiliser ;
- si le sous-code `0x03` (marche arriere) fait quoi que ce soit sur le RM01.
