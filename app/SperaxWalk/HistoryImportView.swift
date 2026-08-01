import SwiftUI

/// Rien n'est ecrit sans passer par cet ecran : on montre d'abord ce qui serait
/// ajoute a chaque seance, et ce qui est deja couvert et pourquoi.
struct HistoryImportView: View {
    @ObservedObject var health: HealthStore
    let stepLength: Double

    @State private var candidates: [ImportCandidate] = []
    @State private var selected: Set<UUID> = []
    @State private var scanning = true
    @State private var working = false
    @State private var result: String?

    private var importable: [ImportCandidate] { candidates.filter(\.isUseful) }
    private var covered: [ImportCandidate] { candidates.filter { !$0.isUseful } }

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
        .safeAreaInset(edge: .bottom) { if !importable.isEmpty { importBar } }
        .task { await scan() }
    }

    private var list: some View {
        List {
            if !importable.isEmpty {
                Section {
                    ForEach(importable) { c in row(c) }
                } header: {
                    Text("À importer")
                } footer: {
                    Text("Les pas sont estimés à partir de la distance et de votre longueur "
                         + "de pas : ces séances sont antérieures, le compteur du tapis n'est "
                         + "plus consultable pour elles.")
                }
            }
            if !covered.isEmpty {
                Section {
                    ForEach(covered) { c in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(title(c)).font(.subheadline)
                            Text(c.skipped ?? "").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Ignorées")
                } footer: {
                    Text("Déjà couvertes par des données existantes — les réimporter les "
                         + "compterait deux fois.")
                }
            }
            if let result {
                Section { Text(result).font(.footnote) }
            }
        }
    }

    private func row(_ c: ImportCandidate) -> some View {
        Button {
            if selected.contains(c.id) { selected.remove(c.id) } else { selected.insert(c.id) }
        } label: {
            HStack {
                Image(systemName: selected.contains(c.id) ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected.contains(c.id) ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title(c)).font(.subheadline)
                    Text(c.summary).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .buttonStyle(.plain)
    }

    private var importBar: some View {
        Button {
            Task { await runImport() }
        } label: {
            Text(selected.isEmpty ? "Sélectionnez des séances"
                                  : "Importer \(selected.count) séance(s)")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(selected.isEmpty || working)
        .padding()
        .background(.bar)
    }

    private func title(_ c: ImportCandidate) -> String {
        let d = c.start.formatted(date: .abbreviated, time: .shortened)
        let mn = Int(c.duration / 60)
        return "\(d) · \(mn) min · \(c.sourceName)"
    }

    private func scan() async {
        candidates = await health.scanImportable(stepLength: stepLength)
        selected = Set(candidates.filter(\.isUseful).map(\.id))   // tout coche par defaut
        scanning = false
    }

    private func runImport() async {
        working = true
        let chosen = importable.filter { selected.contains($0.id) }
        result = await health.importHistory(chosen)
        await scan()          // relit Sante : les seances importees passent en « Ignorées »
        selected = []
        working = false
    }
}
