import ActivityKit
import Foundation

/// Live Activity d'une seance : ecran verrouille et Dynamic Island.
///
/// Compile dans l'app *et* dans l'extension widget, qui doivent partager ce type.
struct WalkAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// Vitesse reelle du tapis, 0 a l'arret.
        var mph: Double
        var meters: Double
        var steps: Int
        /// Consigne nulle : en pause ou arrete.
        var paused: Bool
        var connected: Bool
    }

    /// Debut de la seance. Le chrono s'affiche avec `Text(_:style: .timer)`,
    /// que le systeme fait defiler seul : il ne coute aucune mise a jour.
    var start: Date
}
