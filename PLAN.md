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

## 2. Live Activity + App Intents — fait, a tester sur l'iPhone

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
- A verifier au premier `./install.sh` : signature de l'extension avec le compte gratuit
  (1 App ID de plus, limite 10 / 7 jours).

## 3. Ensuite — fait, a tester sur l'iPhone et la montre

- **Affichage km/h** (reglage d'affichage, le protocole reste en mph).
- **Unite de distance du tapis** — comparer distance calculee et `distanceRaw` en fin de
  seance, afficher le rapport dans Diagnostic ; mettre a jour le README une fois tranche.
- **Programmes / objectifs** — paliers enchaines (echauffement, intervalles, retour au
  calme), objectif duree/distance/pas avec vibration.
- **Historique dans l'app** — conserver les paliers des seances passees, courbe de vitesse.
- **Tests de `WorkoutRecorder`** — compteur de pas remis a zero, reprise apres mort de
  l'app, decoupage des paliers.
- **Apple Watch** (gros chantier) — frequence cardiaque pendant la seance.
