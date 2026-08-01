import SwiftUI

/// Rien n'est ecrit sans passer par cet ecran : chaque seance montre ce qu'elle
/// contient, ce que Sante en connait deja, et ce qui serait ajoute.
struct HistoryImportView: View {
    @ObservedObject var health: HealthStore
    let stepLength: Double

    @State private var candidates: [ImportCandidate] = []
    @State private var selected: Set<UUID> = []
    @State private var force = false
    @State private var scanning = true
    @State private var working = false
    @State private var result: String?

    private var incomplete: [ImportCandidate] { candidates.filter { !$0.isCovered } }
    private var covered: [ImportCandidate] { candidates.filter(\.isCovered) }
    /// En mode force, meme les seances completes redeviennent selectionnables.
    private var offered: [ImportCandidate] { force ? candidates : incomplete }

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
                list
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
                Toggle("Forcer l'import", isOn: $force)
                HStack {
                    Button("Tout sélectionner") { selected = Set(offered.map(\.id)) }
                    Spacer()
                    Button("Aucune") { selected = [] }
                }
                .font(.subheadline)
                .buttonStyle(.borderless)
            } footer: {
                Text(force
                     ? "Réécrit la séance entière, y compris ce que Santé contient déjà. "
                       + "Les totaux du jour peuvent être comptés deux fois."
                     : "Seul ce qui manque est ajouté. Une séance déjà couverte à plus de "
                       + "95 % est considérée comme complète.")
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
                    Text(force ? "Sélectionnables puisque l'import est forcé."
                               : "Activez « Forcer l'import » pour les inclure quand même.")
                }
            }

            if let result {
                Section { Text(result).font(.footnote) }
            }
        }
    }

    private func row(_ c: ImportCandidate) -> some View {
        let selectable = force || !c.isCovered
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
                    detail("Déjà dans Santé",
                           "\(km(c.existingMeters)) · \(c.existingSteps) pas")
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
        let m = c.metersToWrite(force: force)
        let s = c.stepsToWrite(force: force)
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
        let r = await health.importHistory(chosen, force: force)
        await scan()          // relit Sante : ce qui vient d'etre ecrit y apparait

        // Le compte-rendu dit ce que Sante contient *apres* relecture, pas ce
        // qu'on croit avoir ecrit : si des seances restent incompletes malgre
        // l'ecriture, c'est visible ici plutot que de passer pour un import
        // partiel qu'il faudrait relancer.
        if let e = r.error {
            result = "Échec de l'import : \(e)"
        } else if r.written == 0 {
            result = "Rien à écrire : ces séances étaient déjà couvertes."
        } else {
            let rest = incomplete.count
            result = "\(asked) séance(s) traitées, \(r.written) échantillons écrits. "
                   + (rest == 0 ? "Tout est désormais complet."
                                : "\(rest) séance(s) restent incomplètes — "
                                  + "si ce sont les mêmes, Santé refuse la lecture "
                                  + "de la distance ou des pas (Réglages → Santé → "
                                  + "SperaxWalk).")
        }
        working = false
    }
}
