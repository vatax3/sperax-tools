import SwiftUI

/// Rien n'est ecrit sans passer par cet ecran : chaque seance montre ce qu'elle
/// contient, ce que Sante en connait deja, et ce qui serait ajoute.
struct HistoryImportView: View {
    @ObservedObject var health: HealthStore
    let stepLength: Double

    @State private var candidates: [ImportCandidate] = []
    @State private var selected: Set<UUID> = []
    @State private var rewrite = false
    @State private var scanning = true
    @State private var working = false
    @State private var result: String?
    @State private var confirmDelete = false
    /// Seances déjà écrites pendant cette visite. HealthKit ne rend pas toujours
    /// un echantillon visible a la relecture immediate qui suit son ecriture :
    /// sans cette memoire, une seance deja traitee se reproposait comme
    /// incomplete et un second clic la dupliquait.
    @State private var processed: Set<UUID> = []

    private var incomplete: [ImportCandidate] {
        candidates.filter { !$0.isCovered && !processed.contains($0.id) }
    }
    private var covered: [ImportCandidate] {
        candidates.filter { $0.isCovered || processed.contains($0.id) }
    }
    /// En reecriture, meme les seances completes redeviennent selectionnables —
    /// sauf celles qu'on vient d'ecrire, pour ne pas doubler par inadvertance.
    private var offered: [ImportCandidate] {
        (rewrite ? candidates : incomplete).filter { !processed.contains($0.id) }
    }

    var body: some View {
        Group {
            if scanning {
                ProgressView("Lecture de Santé…").frame(maxHeight: .infinity)
            } else if candidates.isEmpty {
                ContentUnavailableView("Aucune séance trouvée",
                                       systemImage: "figure.walk",
                                       description: Text("Aucun exercice avec une distance "
                                                         + "n'a été trouvé dans Santé."))
            } else {
                list.refreshable { await scan() }   // tirer vers le bas pour relire
            }
        }
        .navigationTitle("Importer l'historique")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) { if !candidates.isEmpty { importBar } }
        .task { await scan() }
    }

    private var list: some View {
        List {
            Section {
                Toggle("Réécrire les séances déjà traitées", isOn: $rewrite)
                HStack {
                    Button("Tout sélectionner") { selected = Set(offered.map(\.id)) }
                    Spacer()
                    Button("Aucune") { selected = [] }
                }
                .font(.subheadline)
                .buttonStyle(.borderless)
            } footer: {
                Text(rewrite
                     ? "Efface ce que l'app avait écrit pour ces séances, puis réécrit le "
                       + "total. À utiliser après avoir corrigé votre longueur de pas."
                     : "Complète ce que l'app a déjà écrit pour atteindre le total de la "
                       + "séance. Santé ne cumule pas les sources : il ne retient que la "
                       + "plus prioritaire, d'où la nécessité que SperaxWalk passe avant "
                       + "l'iPhone pour les pas et la distance.")
            }

            if !incomplete.isEmpty {
                Section {
                    ForEach(incomplete) { row($0) }
                } header: {
                    Text("Incomplètes")
                } footer: {
                    Text("Les pas sont estimés à partir de la distance et de votre longueur "
                         + "de pas (\(String(format: "%.2f", stepLength)) m) : ces séances sont "
                         + "antérieures, le compteur du tapis n'est plus consultable pour elles.")
                }
            }

            if !covered.isEmpty {
                Section {
                    ForEach(covered) { row($0) }
                } header: {
                    Text("Déjà complètes")
                } footer: {
                    Text(processed.isEmpty
                         ? (rewrite ? "Sélectionnables puisque la réécriture est active."
                                    : "Activez « Réécrire » pour les refaire quand même.")
                         : "Celles que vous venez d'importer y figurent : elles ne seront pas "
                           + "reproposées tant que cet écran reste ouvert, pour éviter tout "
                           + "doublon.")
                }
            }

            if let result {
                Section { Text(result).font(.footnote) }
            }

            Section {
                Button {
                    Task { await scan() }
                } label: {
                    Label("Relire Santé", systemImage: "arrow.clockwise")
                }
                .disabled(scanning || working)
            } footer: {
                Text("Santé met un moment à répercuter ce qui vient d'être écrit : les "
                     + "totaux « déjà dans Santé » peuvent être en retard juste après un "
                     + "import. Relisez pour voir l'état réel. Les séances déjà traitées "
                     + "restent protégées d'un second import.")
            }

            Section {
                Button("Supprimer les données écrites par cette app", role: .destructive) {
                    confirmDelete = true
                }
            } footer: {
                Text("Efface tous les échantillons de distance et de pas que SperaxWalk a "
                     + "ajoutés à Santé, y compris ceux d'imports en double. Les données de "
                     + "l'app officielle, du podomètre de l'iPhone et vos saisies manuelles "
                     + "ne sont pas touchées — Santé n'autorise une app qu'à effacer les "
                     + "siennes. Les séances redeviendront importables.")
            }
        }
        .confirmationDialog("Supprimer les données écrites par SperaxWalk ?",
                            isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Supprimer", role: .destructive) { Task { await runDelete() } }
            Button("Annuler", role: .cancel) { }
        } message: {
            Text("Cela inclut les échantillons enregistrés lors de vos séances pilotées "
                 + "par l'app, pas seulement ceux de l'import.")
        }
    }

    private func row(_ c: ImportCandidate) -> some View {
        let selectable = rewrite || !c.isCovered
        let on = selected.contains(c.id)
        return Button {
            if on { selected.remove(c.id) } else { selected.insert(c.id) }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(on ? Color.accentColor : .secondary)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 3) {
                    Text(c.start.formatted(date: .abbreviated, time: .shortened))
                        .font(.subheadline.weight(.medium))
                    detail("Séance", "\(minutes(c.duration)) · \(km(c.workoutMeters)) · "
                                     + "~\(c.estimatedSteps) pas · \(Int(c.kcal)) kcal")
                    detail("Déjà écrit par l'app",
                           "\(km(c.ownMeters)) · \(c.ownSteps) pas")
                    detail("Ajoutera", added(c), highlight: true)
                    Text(c.sourceName).font(.caption2).foregroundStyle(.tertiary)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(!selectable)
        .opacity(selectable ? 1 : 0.5)
    }

    private func detail(_ label: String, _ value: String, highlight: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.caption.monospacedDigit())
                .foregroundStyle(highlight ? Color.accentColor : .primary)
        }
    }

    private func added(_ c: ImportCandidate) -> String {
        let m = c.metersToWrite(rewrite: rewrite)
        let s = c.stepsToWrite(rewrite: rewrite)
        var parts: [String] = []
        if m > 0 { parts.append(km(m)) }
        if s > 0 { parts.append("\(s) pas") }
        return parts.isEmpty ? "rien" : parts.joined(separator: " · ")
    }

    private func km(_ m: Double) -> String { String(format: "%.2f km", m / 1000) }
    private func minutes(_ t: TimeInterval) -> String { "\(Int(t / 60)) min" }

    private var importBar: some View {
        Button {
            Task { await runImport() }
        } label: {
            Group {
                if working {
                    HStack(spacing: 8) { ProgressView(); Text("Import en cours…") }
                } else {
                    Text(selected.isEmpty ? "Sélectionnez des séances"
                                          : "Importer \(selected.count) séance(s)")
                }
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(selected.isEmpty || working)
        .padding()
        .background(.bar)
    }

    private func scan() async {
        candidates = await health.scanImportable(stepLength: stepLength)
        selected = Set(incomplete.map(\.id))   // le manque est coche, le reste non
        scanning = false
    }

    private func runImport() async {
        working = true
        let chosen = offered.filter { selected.contains($0.id) }
        let asked = chosen.count
        let r = await health.importHistory(chosen, rewrite: rewrite)

        if let e = r.error {
            result = "Échec de l'import : \(e)"
        } else {
            // Marquees traitees sur la foi de l'ecriture, pas de la relecture :
            // c'est ce qui rend un second clic inoffensif.
            processed.formUnion(chosen.map(\.id))
            selected = []
            result = "\(asked) séance(s) traitées, \(r.written) échantillons écrits."
            // Sante n'a pas encore repercute l'ecriture : lui laisser le temps
            // evite d'afficher des totaux en retard juste apres l'import.
            try? await Task.sleep(for: .seconds(2))
            await scan()
        }
        working = false
    }

    private func runDelete() async {
        working = true
        let r = await health.deleteOwnDistanceAndSteps()
        processed = []
        result = r.error.map { "Échec de la suppression : \($0)" }
            ?? "\(r.deleted) échantillon(s) écrits par l'app supprimés de Santé."
        await scan()
        working = false
    }
}
