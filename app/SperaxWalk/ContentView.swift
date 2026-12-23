import SwiftUI

struct ContentView: View {
    // Crees au lancement par AppModel, pas par la vue : iOS peut relancer
    // l'app en arriere-plan sans jamais l'afficher.
    @ObservedObject private var app = AppModel.shared
    @ObservedObject private var treadmill = AppModel.shared.treadmill
    @ObservedObject private var recorder = AppModel.shared.recorder
    @ObservedObject private var health = AppModel.shared.health
    @ObservedObject private var coach = AppModel.shared.coach
    @ObservedObject private var watch = AppModel.shared.watch
    @ObservedObject private var hrSensor = AppModel.shared.hrSensor
    @ObservedObject private var prefs = AppModel.shared.prefs
    @ObservedObject private var ftms = AppModel.shared.ftms
    @AppStorage(Units.kmhKey) private var kmh = false
    @Environment(\.scenePhase) private var scenePhase

    @State private var showingSettings = false
    @State private var showingProgramEditor = false
    @State private var showingHRSensor = false
    @State private var confirmingStop = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    connectionBanner
                    if prefs.needsLubrication { lubricationBanner }
                    speedDial
                    speedControls
                    presetButtons
                    sessionStats
                    dailyStepsCard
                    programSection
                    sessionButton
                    if let msg = health.lastSaveMessage {
                        Text(msg).font(.footnote).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    authorizationNotice
                }
                .padding()
            }
            .navigationTitle("Tapis")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    NavigationLink {
                        HistoryView(history: AppModel.shared.history, prefs: prefs, health: health)
                    } label: { Image(systemName: "clock.arrow.circlepath") }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showingSettings = true } label: { Image(systemName: "gearshape") }
                }
            }
            .sheet(isPresented: $showingSettings) {
                SettingsView(recorder: recorder, health: health, treadmill: treadmill,
                             diagnostics: treadmill.diagnostics,
                             prefs: prefs, hrSensor: hrSensor, coach: coach, ftms: ftms)
            }
            .sheet(isPresented: $showingProgramEditor) {
                CustomProgramEditorView(coach: coach, kmh: kmh)
            }
            .sheet(isPresented: $showingHRSensor) {
                NavigationStack {
                    HeartRateSensorView(sensor: hrSensor)
                        .toolbar { Button("OK") { showingHRSensor = false } }
                }
            }
        }
        .task {
            await health.requestAuthorization()
            let (h, m) = await health.loadBodyMetrics()
            // La longueur de pas retenue (souvent mesuree) prime sur l'estimation
            // depuis la taille ; la masse de Sante, plus recente, prime toujours.
            if let h, !recorder.hasSavedStepLength { recorder.stepLength = 0.415 * h }
            if let m { recorder.bodyMass = m }
            await app.refreshDailySteps()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task { await app.refreshDailySteps() }
            }
        }
        .onChange(of: recorder.isRunning) { _, running in
            UIApplication.shared.isIdleTimerDisabled = running && prefs.keepScreenAwake
        }
        .onChange(of: prefs.keepScreenAwake) { _, awake in
            UIApplication.shared.isIdleTimerDisabled = recorder.isRunning && awake
        }
        .onChange(of: kmh) { _, useKmh in
            if prefs.syncTreadmillUnit {
                treadmill.setDisplayUnit(imperial: !useKmh)
            }
        }
    }

    // MARK: Sous-vues

    private var connectionBanner: some View {
        HStack {
            Circle()
                .fill(treadmill.isReady ? .green : .orange)
                .frame(width: 10, height: 10)
            Text(treadmill.state.label).font(.subheadline)
            Spacer()
            if case .disconnected = treadmill.state {
                Button("Réessayer") { treadmill.reconnect() }.font(.subheadline)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }

    private var lubricationBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "drop.triangle.fill").foregroundStyle(.orange)
            Text(String(format: "Entretien : %.0f km depuis la dernière lubrification.",
                        prefs.kmSinceLubrication))
                .font(.footnote)
            Spacer()
            Button("Fait") { prefs.markLubricated() }
                .font(.footnote.weight(.semibold))
        }
        .padding(10)
        .background(.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
    }

    private var speedDial: some View {
        VStack(spacing: 2) {
            Text(Units.speedValue(treadmill.speed, kmh: kmh))
                .font(.system(size: 76, weight: .semibold, design: .rounded))
                .monospacedDigit()
            Text(Units.speedUnit(kmh: kmh)).font(.headline).foregroundStyle(.secondary)
        }
    }

    private var speedControls: some View {
        VStack(spacing: 14) {
            HStack(spacing: 16) {
                stepButton("minus", by: -0.1)
                Slider(
                    value: Binding(get: { treadmill.speed },
                                   set: { treadmill.setSpeed($0) }),
                    in: Proto.minSpeed...Proto.maxSpeed, step: 0.1)
                stepButton("plus", by: +0.1)
            }
            HStack {
                Text(Units.speedValue(Proto.minSpeed, kmh: kmh))
                Spacer()
                Text(Units.speed(Proto.maxSpeed, kmh: kmh) + " max")
            }
            .font(.caption2).foregroundStyle(.secondary)

            HStack(spacing: 12) {
                Button { treadmill.togglePause() } label: {
                    Label(treadmill.speed > 0 ? "Pause" : "Reprendre",
                          systemImage: treadmill.speed > 0 ? "pause.fill" : "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(!treadmill.isReady)

                // Hors seance uniquement (ex. demarrage auto desactive) : en seance,
                // « Arrêter et enregistrer » arrete deja le tapis en une seule etape.
                if !recorder.isRunning, treadmill.speed > 0 {
                    Button(role: .destructive) { treadmill.stop() } label: {
                        Label("Arrêt", systemImage: "stop.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .disabled(!treadmill.isReady)
    }

    private var presetButtons: some View {
        HStack(spacing: 8) {
            ForEach(prefs.presets) { preset in
                let active = abs(treadmill.speed - preset.mph) < 0.05 && treadmill.speed > 0
                Button {
                    treadmill.setSpeed(preset.mph)
                } label: {
                    VStack(spacing: 2) {
                        Text(preset.name).font(.caption.weight(.semibold)).lineLimit(1)
                        Text(Units.speedValue(preset.mph, kmh: kmh))
                            .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }
                .buttonStyle(.bordered)
                .tint(active ? .green : nil)
                .disabled(!treadmill.isReady)
            }
        }
    }

    private func stepButton(_ icon: String, by delta: Double) -> some View {
        Button {
            treadmill.nudge(delta)
        } label: {
            Image(systemName: icon).font(.title2).frame(width: 44, height: 44)
        }
        .buttonStyle(.bordered)
    }

    private var sessionStats: some View {
        Grid(horizontalSpacing: 12, verticalSpacing: 12) {
            GridRow {
                stat("Durée", format(recorder.duration))
                stat("Distance", String(format: "%.2f km", recorder.meters / 1000))
            }
            GridRow {
                stat(recorder.stepsAreFromDevice ? "Pas (tapis)" : "Pas (estimés)",
                     String(Int(recorder.steps.rounded())))
                stat("Calories", String(format: "%.0f kcal", recorder.kcal))
            }
            GridRow {
                heartRateTile.gridCellColumns(2)
            }
        }
    }

    private var heartRateTile: some View {
        Button { showingHRSensor = true } label: {
            HStack(spacing: 12) {
                Image(systemName: "heart.fill")
                    .font(.title2)
                    .foregroundStyle(AppModel.shared.currentHeartRate != nil ? .red : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    if let bpm = AppModel.shared.currentHeartRate {
                        Text("\(Int(bpm.rounded())) bpm")
                            .font(.title3.weight(.semibold)).monospacedDigit()
                            .foregroundStyle(.primary)
                        Text(AppModel.shared.heartRateSourceLabel)
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("— bpm")
                            .font(.title3.weight(.semibold)).monospacedDigit()
                            .foregroundStyle(.secondary)
                        Text(hrSensor.isConnected
                             ? (hrSensor.diagnostic.isEmpty ? "En attente du pouls…" : hrSensor.diagnostic)
                             : "Fréquence cardiaque · toucher pour connecter un capteur")
                            .font(.caption).foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer()
                if let bat = hrSensor.batteryLevel, watch.heartRate == nil {
                    Text("\(bat) %").font(.caption2).foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var dailyStepsCard: some View {
        if let total = app.todayStepsPreview {
            let goal = prefs.dailyStepGoal
            let remaining = max(0, goal - total)
            let sessionSteps = Int(recorder.steps.rounded())
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Label("Pas du jour", systemImage: "figure.walk.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(goal > 0 && total >= goal ? .green : .primary)
                    Spacer()
                    if goal > 0 {
                        Text("\(total.formatted()) / \(goal.formatted())")
                            .font(.subheadline.weight(.semibold)).monospacedDigit()
                    } else {
                        Text("\(total.formatted()) pas")
                            .font(.subheadline.weight(.semibold)).monospacedDigit()
                    }
                    if !recorder.isRunning {
                        Button {
                            Task { await app.refreshDailySteps() }
                        } label: {
                            Image(systemName: "arrow.clockwise").font(.caption)
                        }
                        .buttonStyle(.borderless)
                    }
                }

                if goal > 0 {
                    ProgressView(value: min(Double(total) / Double(goal), 1))
                        .tint(total >= goal ? .green : .accentColor)
                }

                HStack {
                    if recorder.isRunning, let base = health.todayBaseSteps {
                        Text("Santé : \(base.formatted()) + séance : \(sessionSteps.formatted())")
                            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    } else if goal > 0, remaining > 0 {
                        Text("Santé aujourd'hui · reste \(remaining.formatted()) pas")
                            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        Spacer()
                        Button("Viser") {
                            coach.goal = .steps(remaining)
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    } else if goal > 0 {
                        Text("Objectif quotidien atteint !")
                            .font(.caption).foregroundStyle(.green)
                    } else {
                        Text("Total consolidé Apple Santé")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    /// Choix du programme, de l'objectif et de la zone cardio avant la seance, suivi pendant.
    @ViewBuilder
    private var programSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            if recorder.isRunning {
                if let p = coach.program {
                    if let st = coach.currentStage, let rem = coach.stageRemaining {
                        Text("\(p.name) · palier \((coach.stageIndex ?? 0) + 1)/\(p.stages.count)")
                            .font(.subheadline.weight(.semibold))
                        Text("\(Units.speed(st.mph, kmh: kmh)) · encore \(Units.duration(rem))")
                            .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                        ProgressView(value: min(coach.programElapsed / p.duration, 1))
                    } else if coach.programDone {
                        Label("\(p.name) terminé", systemImage: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                    }
                }
                if let hrStatus = coach.hrZoneStatus {
                    Label(hrStatus, systemImage: "heart.fill")
                        .font(.subheadline).foregroundStyle(.red)
                }
                if coach.goal != .none {
                    HStack {
                        Text("Objectif \(coach.goal.label)").font(.subheadline)
                        Spacer()
                        if coach.goalReached {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        }
                    }
                    ProgressView(value: coach.goalProgress).tint(.green)
                }
            } else {
                HStack {
                    Picker("Programme", selection: $coach.program) {
                        Text("Libre").tag(WalkProgram?.none)
                        ForEach(coach.allPrograms) { p in
                            Text(p.name).tag(WalkProgram?.some(p))
                        }
                    }
                    Button { showingProgramEditor = true } label: {
                        Image(systemName: "plus.circle")
                    }
                    .buttonStyle(.borderless)
                }
                Picker("Objectif", selection: $coach.goal) {
                    ForEach(availableGoals, id: \.self) { g in Text(g.label).tag(g) }
                }
                if coach.program == nil {
                    Toggle("Zone cardio cible (\(coach.hrZoneMin)–\(coach.hrZoneMax) bpm)",
                           isOn: $coach.hrZoneEnabled)
                        .font(.subheadline)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
    }

    private static let goals: [WalkGoal] = [
        .none, .minutes(30), .minutes(45), .minutes(60),
        .km(2), .km(3), .km(5), .steps(5000), .steps(8000), .steps(10000),
    ]

    private var availableGoals: [WalkGoal] {
        Self.goals.contains(coach.goal) ? Self.goals : Self.goals + [coach.goal]
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(spacing: 4) {
            Text(value).font(.title3.weight(.semibold)).monospacedDigit()
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
    }

    private var sessionButton: some View {
        Button {
            if recorder.isRunning {
                if recorder.duration >= 120 {
                    confirmingStop = true
                } else {
                    app.finishAndSaveSession()
                }
            } else {
                app.startSession()
            }
        } label: {
            Label(recorder.isRunning ? "Arrêter et enregistrer" : "Démarrer la séance",
                  systemImage: recorder.isRunning ? "stop.circle.fill" : "figure.walk")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .tint(recorder.isRunning ? .red : .accentColor)
        .controlSize(.large)
        .disabled(app.isSaving)
        .confirmationDialog("Arrêter et enregistrer la séance ?",
                            isPresented: $confirmingStop, titleVisibility: .visible) {
            Button("Arrêter et enregistrer", role: .destructive) {
                app.finishAndSaveSession()
            }
            Button("Continuer la marche", role: .cancel) {}
        }
    }

    @ViewBuilder
    private var authorizationNotice: some View {
        switch health.status {
        case .denied(let what):
            Label("Santé refusée pour : \(what). Les totaux du jour resteront incomplets.",
                  systemImage: "exclamationmark.triangle")
                .font(.footnote).foregroundStyle(.orange)
        case .unavailable:
            Label("Santé indisponible sur cet appareil.", systemImage: "xmark.circle")
                .font(.footnote).foregroundStyle(.secondary)
        default:
            EmptyView()
        }
    }

    private func format(_ t: TimeInterval) -> String {
        String(format: "%d:%02d:%02d", Int(t) / 3600, (Int(t) % 3600) / 60, Int(t) % 60)
    }
}

// MARK: - Reglages

struct SettingsView: View {
    @ObservedObject var recorder: WorkoutRecorder
    @ObservedObject var health: HealthStore
    @ObservedObject var treadmill: TreadmillController
    @ObservedObject var diagnostics: TreadmillDiagnostics
    @ObservedObject var prefs: PreferencesStore
    @ObservedObject var hrSensor: HeartRateSensor
    @ObservedObject var coach: Coach
    @ObservedObject var ftms: FTMSBridge
    @Environment(\.dismiss) private var dismiss
    @AppStorage(Units.kmhKey) private var kmh = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Séance & Presets") {
                    Toggle("Démarrage auto à la mise en marche", isOn: $prefs.autoStart)
                    Picker("Clôture auto à l'arrêt", selection: $prefs.autoStopMinutes) {
                        Text("Désactivée").tag(0)
                        Text("Après 3 min").tag(3)
                        Text("Après 5 min").tag(5)
                        Text("Après 10 min").tag(10)
                    }
                    Picker("Quand l'objectif est atteint", selection: $coach.goalAction) {
                        ForEach(GoalAction.allCases) { a in Text(a.rawValue).tag(a) }
                    }
                    Stepper(prefs.dailyStepGoal > 0
                            ? "Objectif pas / jour : \(prefs.dailyStepGoal.formatted())"
                            : "Objectif pas / jour : désactivé",
                            value: $prefs.dailyStepGoal, in: 0...25_000, step: 500)
                    NavigationLink("Configurer les presets de vitesse") {
                        PresetsEditorView(prefs: prefs, kmh: kmh)
                    }
                    NavigationLink("Programmes personnalisés (\(coach.customPrograms.count))") {
                        CustomProgramsListView(coach: coach, kmh: kmh)
                    }
                }

                Section {
                    NavigationLink {
                        HeartRateSensorView(sensor: hrSensor)
                    } label: {
                        LabeledContent("Capteur BLE (Fitbit Air / ceinture)") {
                            if let bpm = hrSensor.heartRate {
                                Text("\(Int(bpm.rounded())) bpm").foregroundStyle(.red)
                            } else {
                                Text(hrSensor.state.label).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Stepper("Zone cardio min : \(coach.hrZoneMin) bpm",
                            value: $coach.hrZoneMin, in: 80...180, step: 5)
                    Stepper("Zone cardio max : \(coach.hrZoneMax) bpm",
                            value: $coach.hrZoneMax, in: 90...200, step: 5)
                    if let z2 = health.profile.zone2 {
                        Button {
                            coach.hrZoneMin = z2.minBpm
                            coach.hrZoneMax = z2.maxBpm
                        } label: {
                            HStack {
                                Text("Appliquer ma Zone 2 (Karvonen)")
                                Spacer()
                                Text("\(z2.minBpm)–\(z2.maxBpm) bpm")
                                    .foregroundStyle(.secondary).monospacedDigit()
                            }
                        }
                        DisclosureGroup("Zones cardio (depuis Santé)") {
                            if let age = health.profile.ageYears,
                               let maxHR = health.profile.maxHeartRate {
                                let restText = health.profile.restingHeartRate
                                    .map { "\(Int($0.rounded())) bpm" } ?? "60 bpm (défaut)"
                                LabeledContent("Base",
                                               value: "\(age) ans · repos \(restText) · max \(Int(maxHR.rounded()))")
                                    .font(.caption)
                            }
                            ForEach(health.profile.zones) { z in
                                LabeledContent(z.name, value: "\(z.minBpm)–\(z.maxBpm) bpm")
                                    .font(.subheadline).monospacedDigit()
                            }
                        }
                    } else {
                        Text("Renseignez votre date de naissance dans Apple Santé pour calculer vos zones cardio Karvonen.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Cardio")
                } footer: {
                    Text("Activez « Partage de fréquence cardiaque » sur votre Fitbit Air "
                         + "pour le détecter comme capteur BLE standard (0x180D). Le pouls "
                         + "est affiché en direct, affine les calories (Keytel) et s'enregistre dans Santé.")
                }

                Section {
                    LabeledContent("Longueur de pas") {
                        Text(String(format: "%.2f m", recorder.stepLength)).monospacedDigit()
                    }
                    Slider(value: $recorder.stepLength, in: 0.4...1.0, step: 0.01)
                    if let m = recorder.measuredStepLength {
                        LabeledContent("Mesurée sur la séance") {
                            HStack(spacing: 10) {
                                Text(String(format: "%.2f m", m)).monospacedDigit()
                                Button("Utiliser") { recorder.stepLength = m }
                                    .buttonStyle(.borderless)
                            }
                        }
                    }
                    LabeledContent("Masse") {
                        Text(String(format: "%.0f kg", recorder.bodyMass)).monospacedDigit()
                    }
                    Slider(value: $recorder.bodyMass, in: 35...150, step: 1)
                } header: {
                    Text("Calcul")
                } footer: {
                    Text("Les pas viennent du capteur du tapis. La longueur de pas sert au "
                         + "repli s'il n'en rapporte aucun, et à l'import de l'historique.")
                }

                Section("Affichage & Entretien") {
                    Toggle("Vitesse en km/h", isOn: $kmh)
                    Toggle("Synchroniser l'unité du tapis (0x0013)", isOn: $prefs.syncTreadmillUnit)
                    Toggle("Garder l'écran allumé en séance", isOn: $prefs.keepScreenAwake)
                    LabeledContent("Depuis dernière lubrification",
                                   value: String(format: "%.1f / %.0f km",
                                                 prefs.kmSinceLubrication,
                                                 prefs.lubricationThresholdKm))
                    Stepper("Seuil rappel : \(Int(prefs.lubricationThresholdKm)) km",
                            value: $prefs.lubricationThresholdKm, in: 50...500, step: 25)
                    Button("Bande lubrifiée (remettre à zéro)") { prefs.markLubricated() }
                }

                Section {
                    Toggle("Diffuser en FTMS (Zwift / Kinomap)", isOn: $ftms.isEnabled)
                    if ftms.isEnabled {
                        LabeledContent("Statut FTMS", value: ftms.statusLabel)
                    }
                } header: {
                    Text("Intégrations")
                } footer: {
                    Text("Expose le tapis comme un appareil Bluetooth FTMS (0x1826) standard.")
                }

                Section {
                    Toggle("Distance", isOn: $health.writeDistance)
                    Toggle("Pas", isOn: $health.writeSteps)
                    NavigationLink("Importer l'historique…") {
                        HistoryImportView(health: health, stepLength: recorder.stepLength)
                    }
                } header: {
                    Text("Écriture dans Santé")
                }

                Section("Diagnostic & Protocole RM01") {
                    LabeledContent("État", value: treadmill.state.label)
                    LabeledContent("Dernière trame") {
                        Text(diagnostics.lastFrame.isEmpty ? "—" : diagnostics.lastFrame)
                            .font(.caption.monospaced())
                    }
                    if treadmill.isReady {
                        Button("Lire compteurs (0x001A) et N° série (0x001D)") {
                            treadmill.queryDeviceInfo()
                        }
                        HStack {
                            Text("Test vibration (0x0016)")
                            Spacer()
                            Button("Off") { treadmill.setVibration(0) }.buttonStyle(.bordered)
                            Button("1") { treadmill.setVibration(1) }.buttonStyle(.bordered)
                        }
                    }
                    if let c = diagnostics.countersResponse {
                        LabeledContent("Réponse 0x001A", value: c).font(.caption.monospaced())
                    }
                    if let s = diagnostics.serialNumber {
                        LabeledContent("N° série (0x001D)", value: s)
                    }
                    if let t = diagnostics.telemetry {
                        LabeledContent("État tapis", value: t.state.map(String.init(describing:)) ?? "?")
                        LabeledContent("Vitesse tapis", value: String(format: "%.1f", t.mph))
                        LabeledContent("Unité tapis", value: t.imperial ? "Impérial (mph)" : "Métrique (km/h)")
                        LabeledContent("Pas", value: String(t.steps))
                        LabeledContent("Temps", value: "\(t.seconds) s")
                        LabeledContent("Distance brute", value: String(t.distanceRaw))
                        if let u = recorder.distanceUnitMeters {
                            LabeledContent("1 unité de distance") {
                                VStack(alignment: .trailing) {
                                    Text(String(format: "≈ %.2f m", u)).monospacedDigit()
                                    if let g = WorkoutRecorder.guessDistanceUnit(u) {
                                        Text(g).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        LabeledContent("Calories", value: String(format: "%.1f", t.kcal))
                        LabeledContent("Verrou / main courante",
                                       value: "\(t.safetyLock) / \(t.handrail)")
                    }
                }
            }
            .navigationTitle("Réglages")
            .toolbar { Button("OK") { dismiss() } }
        }
    }
}

// MARK: - Sous-vues de configuration

private struct PresetsEditorView: View {
    @ObservedObject var prefs: PreferencesStore
    let kmh: Bool

    var body: some View {
        Form {
            ForEach($prefs.presets) { $preset in
                Section {
                    TextField("Nom", text: $preset.name)
                    HStack {
                        Text(Units.speed(preset.mph, kmh: kmh)).monospacedDigit()
                        Slider(value: $preset.mph, in: Proto.minSpeed...Proto.maxSpeed, step: 0.1)
                    }
                }
            }
            Section {
                Button("Rétablir les valeurs par défaut", role: .destructive) {
                    prefs.resetPresets()
                }
            }
        }
        .navigationTitle("Presets de vitesse")
    }
}

private struct HeartRateSensorView: View {
    @ObservedObject var sensor: HeartRateSensor

    var body: some View {
        List {
            Section("État") {
                LabeledContent("Statut", value: sensor.state.label)
                if !sensor.diagnostic.isEmpty {
                    Text(sensor.diagnostic)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                if let bpm = sensor.heartRate {
                    LabeledContent("Pouls en direct", value: "\(Int(bpm.rounded())) bpm")
                }
                if let bat = sensor.batteryLevel {
                    LabeledContent("Batterie", value: "\(bat) %")
                }
                if sensor.isConnected {
                    Button("Déconnecter", role: .destructive) { sensor.disconnect() }
                }
                if sensor.savedName != nil {
                    Button("Oublier « \(sensor.savedName ?? "") »", role: .destructive) {
                        sensor.forgetSaved()
                    }
                }
            }

            Section("Capteurs BLE 0x180D à proximité") {
                Button(sensor.state == .scanning ? "Arrêter la recherche" : "Rechercher un capteur") {
                    sensor.state == .scanning ? sensor.stopScanning() : sensor.startScanning()
                }
                ForEach(sensor.discovered) { dev in
                    Button {
                        sensor.connect(id: dev.id)
                    } label: {
                        HStack {
                            Text(dev.name)
                            Spacer()
                            if dev.rssi != 0 {
                                Text("\(dev.rssi) dBm").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Capteur cardio BLE")
        .onDisappear { sensor.stopScanning() }
    }
}

private struct CustomProgramsListView: View {
    @ObservedObject var coach: Coach
    let kmh: Bool
    @State private var showingNew = false

    var body: some View {
        List {
            if coach.customPrograms.isEmpty {
                Text("Aucun programme personnalisé.").foregroundStyle(.secondary)
            }
            ForEach(coach.customPrograms) { p in
                VStack(alignment: .leading, spacing: 4) {
                    Text(p.name).font(.headline)
                    Text("\(p.stages.count) paliers · \(Units.duration(p.duration))")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .onDelete { offsets in
                for i in offsets { coach.deleteCustomProgram(id: coach.customPrograms[i].id) }
            }
        }
        .navigationTitle("Programmes perso")
        .toolbar {
            Button { showingNew = true } label: { Image(systemName: "plus") }
        }
        .sheet(isPresented: $showingNew) {
            CustomProgramEditorView(coach: coach, kmh: kmh)
        }
    }
}

private struct CustomProgramEditorView: View {
    @ObservedObject var coach: Coach
    let kmh: Bool
    @Environment(\.dismiss) private var dismiss

    @State private var name = "Mon programme"
    @State private var stages: [WalkProgram.Stage] = [
        .init(minutes: 5, mph: 1.5),
        .init(minutes: 15, mph: 2.4),
        .init(minutes: 5, mph: 1.5),
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section("Nom") {
                    TextField("Nom du programme", text: $name)
                }
                Section("Paliers") {
                    ForEach($stages) { $stage in
                        VStack(alignment: .leading, spacing: 6) {
                            Stepper("Durée : \(Int(stage.minutes)) min",
                                    value: $stage.minutes, in: 1...120, step: 1)
                            HStack {
                                Text(Units.speed(stage.mph, kmh: kmh)).monospacedDigit()
                                Slider(value: $stage.mph, in: Proto.minSpeed...Proto.maxSpeed, step: 0.1)
                            }
                        }
                    }
                    .onDelete { stages.remove(atOffsets: $0) }
                    Button("Ajouter un palier") {
                        stages.append(.init(minutes: 5, mph: 2.0))
                    }
                }
            }
            .navigationTitle("Nouveau programme")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Enregistrer") {
                        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        let p = WalkProgram(id: UUID().uuidString,
                                            name: trimmed.isEmpty ? "Programme perso" : trimmed,
                                            stages: stages, isCustom: true)
                        coach.saveCustomProgram(p)
                        coach.program = p
                        dismiss()
                    }
                    .disabled(stages.isEmpty)
                }
            }
        }
    }
}
