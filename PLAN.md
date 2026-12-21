# Plan — SperaxWalk

## 1. Corrections (priorite) — fait

1. **Persister les reglages** — `stepLength`, `bodyMass`, `writeSteps`, `writeDistance`
   en `UserDefaults`. Ne recalculer la longueur de pas depuis la taille que si aucune
   valeur n'est enregistree. (Le README dit deja « reglages conserves ».)
2. **Seance demarree tapis en marche** — `WorkoutRecorder.start(currentSpeed:)` ouvre
   un palier a la vitesse actuelle si elle est > 0.
3. **Vitesse reelle du tapis** — decouper les paliers sur `telemetry.mph` et l'etat
   (`running` vs pause/arret/verrou), pas sur la vitesse commandee. Couvre telecommande,
   bouton physique, verrou de securite retire.

## 2. Live Activity + App Intents — fait et teste

- Cible Widget Extension dans `app/project.yml` (ActivityKit + WidgetKit),
  `NSSupportsLiveActivities: true` dans l'Info.plist de l'app.
- `ActivityAttributes` partage entre les deux cibles : debut, vitesse, distance, pas,
  etat (marche / pause / deconnecte).
- Ecran verrouille + Dynamic Island ; chrono via `Text(timerInterval:)`.
- Mises a jour locales (pas de push) : a chaque changement de vitesse/etat, sinon
  ~toutes les 10 s. Jamais a la cadence de la telemetrie (4/s).
- Cycle de vie : debut dans `start()`, fin dans `finish()`, reprise via
  `Activity.activities` dans `restoreIfNeeded()`, `staleDate` a la deconnexion.
- Boutons -0.1 / +0.1 / pause via `LiveActivityIntent` (iOS 17).
- Memes intents exposes a Siri / Raccourcis / bouton Action (`AppShortcutsProvider`).

## 3. Ensuite — fait et teste

- **Affichage km/h** (reglage d'affichage, le protocole reste en mph).
- **Unite de distance du tapis** — comparer distance calculee et `distanceRaw` en fin de
  seance, afficher le rapport dans Diagnostic ; mettre a jour le README une fois tranche.
- **Programmes / objectifs** — paliers enchaines (echauffement, intervalles, retour au
  calme), objectif duree/distance/pas avec vibration.
- **Historique dans l'app** — conserver les paliers des seances passees, courbe de vitesse.
- **Tests de `WorkoutRecorder`** — compteur de pas remis a zero, reprise apres mort de
  l'app, decoupage des paliers.
- **Apple Watch** — frequence cardiaque pendant la seance.

## 4. Confort, cardio BLE, suivi et integrations

- **Presets de vitesse (1 tap)** — 4 vitesses favorites configurables dans l'ecran
  principal, plus un bouton **Pause** dedie a cote d'Arret.
- **Demarrage / fin auto de seance** — demarrer automatiquement la seance des qu'une
  vitesse est demandee dans l'app ou detectee en telemetrie (telecommande), avec option
  de cloture automatique apres X minutes a l'arret.
- **Capteur cardio BLE standard (`0x180D`)** — recuperer le pouls en direct depuis un
  Fitbit Air (partage de FC) ou toute ceinture cardio BLE, avec ecriture dans Sante et
  affichage Live Activity (bascule transparente avec l'Apple Watch).
- **Apple Watch enrichie** — boutons -0,1 / pause / +0,1 depuis la montre.
- **Mode Zone cardio cible** — maintien automatique dans une plage de bpm par ajustement
  doux de la vitesse (±0,1 mph).
- **Programmes personnalises & fin d'objectif** — creer/modifier/supprimer ses propres
  enchainements de paliers, et choisir l'action quand l'objectif est atteint.
- **Stats, streaks, entretien & export** — totaux semaine/mois, serie de jours
  consecutifs, odometre de lubrification de la bande, et export CSV / TCX des seances.
- **Protocole RM01 & pont FTMS (`0x1826`)** — synchro de l'unite physique du tapis
  (`0x0013`), lecture compteurs totaux (`0x001A`) / numero de serie (`0x001D`) /
  vibration (`0x0016`), et diffusion FTMS pour Zwift / Kinomap.
