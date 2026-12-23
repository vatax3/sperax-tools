// Verifie la logique de seance de WorkoutRecorder (sans tapis ni iPhone).
//   swiftc -O Shared/SperaxProtocol.swift app/SperaxWalk/WorkoutRecorder.swift \
//          test/recorder/main.swift -o sperax-test-recorder && ./sperax-test-recorder
//
// Attention : ecrit dans les UserDefaults de l'executable (seance en cours,
// reglages), et les nettoie en fin de test.

import Foundation

var failures = 0
func check(_ cond: Bool, _ what: String) {
    print(cond ? "ok   \(what)" : "FAIL \(what)")
    if !cond { failures += 1 }
}

@MainActor func run() {
    WorkoutRecorder().clearPersisted()

    // Compteur de pas : 1re trame = reference, increments cumules, remise a zero.
    do {
        let r = WorkoutRecorder()
        r.stepsReported(500)                 // hors seance : simple reference
        r.start()
        r.stepsReported(500)
        check(r.deviceSteps == 0, "la premiere trame ne compte pas")
        r.stepsReported(520)
        check(r.deviceSteps == 20, "increment simple")
        r.stepsReported(5)                   // le tapis a ete arrete : repart de 0
        check(r.deviceSteps == 25, "remise a zero du tapis comptee comme increment complet")
        r.stepsReported(5)
        check(r.deviceSteps == 25, "valeur identique ignoree")
        r.stepsReported(65535)
        r.stepsReported(10)
        check(r.deviceSteps == 25 + 65530 + 10, "debordement du compteur 16 bits")
        _ = r.finish()
    }

    // Distance brute : meme logique.
    do {
        let r = WorkoutRecorder()
        r.start()
        r.distanceReported(100)
        r.distanceReported(130)
        r.distanceReported(4)
        check(r.deviceDistanceRaw == 34, "distance brute cumulee par-dessus une remise a zero")
        _ = r.finish()
    }

    // Demarrage tapis deja en marche : palier ouvert d'emblee.
    do {
        let r = WorkoutRecorder()
        r.start(currentSpeed: 2.0)
        check(r.segments.count == 1 && r.segments[0].mph == 2.0,
              "seance demarree tapis en marche : palier ouvert")
        r.speedChanged(to: 2.0)
        check(r.segments.count == 1, "meme vitesse : pas de nouveau palier")
        r.speedChanged(to: 0)
        r.speedChanged(to: 2.5)
        check(r.segments.map(\.mph) == [2.0, 0, 2.5], "paliers successifs, pause comprise")
        let f = r.finish()
        check(f?.allSegments.count == 3, "finish rend tous les paliers")
        check(f?.segments.allSatisfy { $0.mph > 0 } == true, "finish ne garde que les paliers en mouvement")
        check(!r.isRunning, "seance close")
    }
    do {
        let r = WorkoutRecorder()
        r.start()
        check(r.segments.isEmpty, "seance demarree tapis a l'arret : aucun palier")
        _ = r.finish()
    }

    // Reprise apres terminaison de l'app.
    do {
        let a = WorkoutRecorder()
        a.start(currentSpeed: 1.5)
        a.stepsReported(10)
        a.stepsReported(110)
        a.heartRateReported(120)
        a.persistNow()
        let b = WorkoutRecorder()            // « relancement » : relit la seance sauvee
        b.restoreIfNeeded()
        check(b.isRunning, "seance restauree")
        check(b.deviceSteps == 100, "pas restaures")
        check(b.heartRates.count == 1, "pouls restaure")
        check(b.segments.last?.mph == 0, "reprise a l'arret, sans inventer de distance")
        b.stepsReported(3)                   // compteur reparti de zero entre-temps
        b.stepsReported(13)
        check(b.deviceSteps == 110, "comptage repris apres restauration")
        _ = b.finish()
        let c = WorkoutRecorder()
        c.restoreIfNeeded()
        check(!c.isRunning, "rien a restaurer apres finish")
    }

    // Hors seance, rien ne s'accumule.
    do {
        let r = WorkoutRecorder()
        r.speedChanged(to: 2)
        r.heartRateReported(100)
        check(r.segments.isEmpty && r.heartRates.isEmpty, "rien n'est enregistre hors seance")
    }

    // Sous-echantillonnage cardio sur fenetre de 5 s.
    do {
        let r = WorkoutRecorder()
        r.start(currentSpeed: 2.0)
        let t0 = Date()
        r.heartRateReported(100, at: t0)
        r.heartRateReported(110, at: t0.addingTimeInterval(2))
        r.heartRateReported(130, at: t0.addingTimeInterval(5))
        check(r.heartRates.count == 2, "cardio sous-echantillonne (1er point + moyenne 5 s)")
        check(r.heartRates.last?.bpm == 120, "moyenne de la fenetre 5 s (110+130)/2 = 120")
        _ = r.finish()
    }

    // Unite de distance.
    check(WorkoutRecorder.guessDistanceUnit(10.3) == "décamètre (1/100 km)", "unite : decametre")
    check(WorkoutRecorder.guessDistanceUnit(16.5) == "1/100 mile", "unite : 1/100 mile")
    check(WorkoutRecorder.guessDistanceUnit(4) == nil, "unite : aucune si trop loin")

    WorkoutRecorder().clearPersisted()
}

MainActor.assumeIsolated { run() }
print(failures == 0 ? "\nTous les tests passent." : "\n\(failures) echec(s).")
exit(failures == 0 ? 0 : 1)
