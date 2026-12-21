import Foundation

/// Une seance terminee, gardee dans l'app.
struct PastSession: Identifiable, Codable {
    var id = UUID()
    let start: Date
    let end: Date
    /// Tous les paliers, pauses comprises : courbe de vitesse.
    let segments: [Segment]
    let meters: Double
    let steps: Int
    let stepsFromDevice: Bool
    let kcal: Double
    let heartRateAverage: Double?
    let heartRateMax: Double?
    let programName: String?

    var duration: TimeInterval { end.timeIntervalSince(start) }
}

/// Historique des seances, dans un fichier JSON des Documents de l'app.
///
/// Sante garde deja les seances, mais pas les paliers : c'est ce qui permet de
/// revoir la courbe de vitesse.
@MainActor
final class SessionHistory: ObservableObject {
    @Published private(set) var sessions: [PastSession] = []

    private let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("historique.json")

    init() {
        if let data = try? Data(contentsOf: url),
           let saved = try? JSONDecoder().decode([PastSession].self, from: data) {
            sessions = saved
        }
    }

    func add(_ s: PastSession) {
        sessions.insert(s, at: 0)
        save()
    }

    func delete(at offsets: IndexSet) {
        sessions.remove(atOffsets: offsets)
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(sessions) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
