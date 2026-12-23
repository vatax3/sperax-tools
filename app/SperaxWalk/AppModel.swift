import Foundation
import UIKit

/// Les modeles de l'app, crees une seule fois au lancement.
///
/// Ils vivent ici et non dans `ContentView` pour deux raisons : iOS peut
/// relancer l'app en arriere-plan (restauration BLE, intent Siri ou Live
/// Activity) sans jamais creer de vue, et les intents doivent atteindre le tapis.
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    let treadmill = TreadmillController()
    let recorder = WorkoutRecorder()
    let health: HealthStore
    let activity = WalkActivityController()
    let history = SessionHistory()
    let coach = Coach()
    let prefs = PreferencesStore()
    let hrSensor = HeartRateSensor()
    let ftms = FTMSBridge()
    let watch: WatchLink

    @Published private(set) var isSaving = false

    /// Moment ou le tapis est passe a l'arret pendant une seance, pour la
    /// cloture automatique si configuree.
    private var idleSince: Date?
    private var backgroundObserver: NSObjectProtocol?
    private var dailyGoalNotifiedDay: Date?

    /// Apercu du total de pas du jour : Sante (avant seance) + seance en cours.
    var todayStepsPreview: Int? {
        let sessionSteps = recorder.isRunning ? Int(recorder.steps.rounded()) : 0
        guard let base = health.todayBaseSteps else {
            return recorder.isRunning ? sessionSteps : nil
        }
        return base + sessionSteps
    }

    /// Frequence cardiaque active : Apple Watch prioritaire si connectee, sinon
    /// capteur BLE standard (Fitbit Air / ceinture cardio).
    var currentHeartRate: Double? { watch.heartRate ?? hrSensor.heartRate }

    var heartRateSourceLabel: String {
        if watch.heartRate != nil { return "Pouls (montre)" }
        if let name = hrSensor.savedName, hrSensor.heartRate != nil { return "Pouls (\(name))" }
        return "Pouls (BLE)"
    }

    private init() {
        let h = HealthStore()
        health = h
        watch = WatchLink(store: h.store)

        // Demarrage auto des qu'une vitesse est demandee dans l'app.
        treadmill.onCommandSpeed = { [unowned self] mph in
            if prefs.autoStart, !recorder.isRunning, mph > 0 {
                startSession(initialSpeed: mph)
            }
        }

        // Ces rappels partent des evenements BLE : ils tournent aussi en
        // arriere-plan, contrairement a la vue.
        treadmill.onSpeedChange = { [unowned self] mph in
            if prefs.autoStart, !recorder.isRunning, mph > 0 {
                startSession(initialSpeed: mph)
            } else {
                recorder.speedChanged(to: mph)
            }
            idleSince = (recorder.isRunning && mph == 0) ? Date() : nil
            watch.sendSpeed(mph)
            refreshActivity()
        }

        treadmill.onTelemetry = { [unowned self] t in
            recorder.stepsReported(t.steps)
            recorder.distanceReported(t.distanceRaw)
            recorder.tick()
            coach.tick(recorder: recorder, beltSpeed: treadmill.beltSpeed,
                       heartRate: currentHeartRate,
                       setSpeed: { [unowned self] in treadmill.setSpeed($0) },
                       pause: { [unowned self] in treadmill.pause() })
            ftms.broadcast(mph: treadmill.beltSpeed,
                           totalMeters: recorder.meters,
                           elapsedSeconds: recorder.duration)
            checkDailyStepGoal()
            checkAutoStop()
            refreshActivity()
        }

        watch.onHeartRate = { [unowned self] bpm in
            recorder.heartRateReported(bpm)
            refreshActivity()
        }
        watch.onNudge = { [unowned self] d in treadmill.nudge(d) }
        watch.onTogglePause = { [unowned self] in treadmill.togglePause() }

        hrSensor.onHeartRate = { [unowned self] bpm in
            // Evite les doublons si la Watch fournit deja le pouls.
            guard watch.heartRate == nil else { return }
            recorder.heartRateReported(bpm)
            refreshActivity()
        }

        ftms.onSetSpeedMph = { [unowned self] mph in treadmill.setSpeed(mph) }
        ftms.onResume = { [unowned self] in treadmill.resume() }
        ftms.onPause = { [unowned self] in treadmill.pause() }
        ftms.onStop = { [unowned self] in treadmill.stop() }

        treadmill.onStateChange = { [unowned self] in
            if treadmill.isReady, prefs.syncTreadmillUnit {
                treadmill.setDisplayUnit(imperial: !Units.useKmh)
            }
            refreshActivity()
        }

        WalkControl.nudge = { [unowned self] d in treadmill.nudge(d) }
        WalkControl.togglePause = { [unowned self] in treadmill.togglePause() }

        Notifier.requestAuthorization()
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.recorder.persistNow() }
        }
        recorder.restoreIfNeeded()   // seance interrompue par une terminaison
        if recorder.isRunning, let s = recorder.startDate {
            activity.start(at: s, state: activityState)
            Task { await health.refreshTodaySteps(until: s) }
        } else if activity.isActive {
            activity.end(nil)        // activite orpheline d'une execution precedente
        }
    }

    func refreshDailySteps() async {
        await health.refreshTodaySteps(until: recorder.isRunning ? recorder.startDate : nil)
    }

    private func checkDailyStepGoal() {
        let goal = prefs.dailyStepGoal
        guard goal > 0, recorder.isRunning,
              let base = health.todayBaseSteps, base < goal,
              let total = todayStepsPreview, total >= goal else { return }
        let today = Calendar.current.startOfDay(for: Date())
        guard dailyGoalNotifiedDay != today else { return }
        dailyGoalNotifiedDay = today
        Notifier.post("Objectif du jour atteint",
                      "\(total.formatted()) pas aujourd'hui (Santé + séance) !")
    }

    var activityState: WalkAttributes.ContentState {
        .init(mph: treadmill.beltSpeed,
              meters: recorder.meters,
              steps: Int(recorder.steps.rounded()),
              paused: treadmill.speed == 0,
              connected: treadmill.isReady,
              kmh: Units.useKmh,
              bpm: currentHeartRate.map { Int($0.rounded()) },
              stage: coach.currentStage.map { _ in
                  "\((coach.stageIndex ?? 0) + 1)/\(coach.program?.stages.count ?? 0)" })
    }

    private func refreshActivity() {
        guard recorder.isRunning else { return }
        activity.update(activityState)
    }

    private func checkAutoStop() {
        guard prefs.autoStopMinutes > 0, recorder.isRunning, treadmill.beltSpeed == 0 else {
            idleSince = nil
            return
        }
        if idleSince == nil { idleSince = Date(); return }
        guard let since = idleSince,
              Date().timeIntervalSince(since) >= Double(prefs.autoStopMinutes * 60) else { return }
        idleSince = nil
        let mins = prefs.autoStopMinutes
        finishAndSaveSession(notification: ("Séance enregistrée",
                                            "Clôturée automatiquement après \(mins) min d'arrêt."))
    }

    func startSession(initialSpeed: Double? = nil) {
        guard !recorder.isRunning else { return }
        idleSince = nil
        recorder.start(currentSpeed: initialSpeed ?? treadmill.beltSpeed)
        coach.sessionStarted()
        watch.startOnWatch()
        hrSensor.reconnectSaved()
        if let s = recorder.startDate {
            activity.start(at: s, state: activityState)
            Task { await health.refreshTodaySteps(until: s) }
        }
    }

    /// Arrete le tapis, clot la seance et enregistre dans Sante de maniere
    /// fiable (independant du cycle de vie des vues, utilisable depuis Siri).
    func finishAndSaveSession(notification: (String, String)? = nil) {
        guard let s = finishSession() else { return }
        let stepLength = recorder.stepLength
        let bodyMass = recorder.bodyMass
        isSaving = true
        Task {
            await health.save(start: s.start, end: s.end,
                              segments: s.segments, allSegments: s.allSegments,
                              stepLength: stepLength,
                              bodyMass: bodyMass,
                              deviceSteps: s.deviceSteps,
                              heartRates: s.heartRates)
            await health.refreshTodaySteps()
            isSaving = false
            if let (title, body) = notification {
                Notifier.post(title, body)
            }
        }
    }

    /// Arrete le tapis et clot la seance ; rend les paliers a ecrire dans Sante.
    func finishSession() -> FinishedSession? {
        treadmill.stop()
        idleSince = nil
        let acsmKcal = recorder.kcal, meters = recorder.meters, bodyMass = recorder.bodyMass
        let steps = Int(recorder.steps.rounded()), fromDevice = recorder.stepsAreFromDevice
        let result = recorder.finish()
        coach.sessionEnded()
        watch.stopOnWatch()
        prefs.recordDistance(meters)
        if let r = result, r.end.timeIntervalSince(r.start) >= 60 {
            let thinnedHR = SessionHistory.downsampleHeartRates(r.heartRates, interval: 15)
            // Coherence avec Sante : utilise Keytel si pouls + age disponibles.
            let finalKcal: Double = {
                guard !r.heartRates.isEmpty, let age = health.profile.ageYears else { return acsmKcal }
                let total = r.segments.reduce(0.0) { acc, seg in
                    let segHR = r.heartRates.filter { $0.date >= seg.start && $0.date <= seg.end }
                    if !segHR.isEmpty {
                        let avg = segHR.reduce(0) { $0 + $1.bpm } / Double(segHR.count)
                        if let k = HealthStore.keytelActiveKcal(
                            avgBpm: avg, durationSeconds: seg.duration,
                            bodyMassKg: bodyMass, ageYears: age,
                            sex: health.profile.biologicalSex
                        ), k > 0 { return acc + k }
                    }
                    return acc + seg.kcal(bodyMassKg: bodyMass)
                }
                return total > 0 ? total : acsmKcal
            }()
            history.add(PastSession(
                start: r.start, end: r.end, segments: r.allSegments, meters: meters,
                steps: steps, stepsFromDevice: fromDevice, kcal: finalKcal,
                heartRateAverage: r.heartRates.isEmpty ? nil
                    : r.heartRates.reduce(0) { $0 + $1.bpm } / Double(r.heartRates.count),
                heartRateMax: r.heartRates.map(\.bpm).max(),
                heartRateSamples: thinnedHR.isEmpty ? nil : thinnedHR,
                programName: coach.program?.name))
        }
        var final = activityState
        final.mph = 0
        final.paused = true
        activity.end(final)
        return result
    }
}
