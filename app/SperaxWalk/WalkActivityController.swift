import ActivityKit
import Foundation

/// Demarre, met a jour et termine la Live Activity de la seance.
///
/// Mises a jour **locales**, sans push : l'app reste vivante en arriere-plan
/// pendant la seance (mode `bluetooth-central`), c'est elle qui pousse. Le tapis
/// envoie 4 trames par seconde, mais iOS limite la frequence des mises a jour :
/// on ne pousse qu'a un changement de vitesse ou d'etat, sinon toutes les 10 s.
@MainActor
final class WalkActivityController {

    private var activity: Activity<WalkAttributes>?
    private var last: WalkAttributes.ContentState?
    private var lastPush = Date.distantPast

    /// Au-dela, sans nouvelle de l'app (tuee), la Live Activity se signale
    /// comme perimee plutot que d'afficher des chiffres figes.
    private let staleAfter: TimeInterval = 60

    var isActive: Bool { activity != nil }

    /// Reprend l'activite laissee par une execution precedente de l'app.
    init() {
        activity = Activity<WalkAttributes>.activities.first
    }

    func start(at date: Date, state: WalkAttributes.ContentState) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        if let old = activity, old.attributes.start == date { return }
        end(nil)
        activity = try? Activity.request(attributes: WalkAttributes(start: date),
                                         content: content(state), pushType: nil)
        last = state
        lastPush = Date()
    }

    func update(_ state: WalkAttributes.ContentState) {
        guard let a = activity, state != last else { return }
        let important = last.map {
            $0.mph != state.mph || $0.paused != state.paused
                || $0.connected != state.connected
                || ($0.bpm == nil) != (state.bpm == nil)
        } ?? true
        let minInterval: TimeInterval = (state.bpm != last?.bpm) ? 5 : 10
        guard important || Date().timeIntervalSince(lastPush) >= minInterval else { return }
        last = state
        lastPush = Date()
        let c = content(state)
        Task { await a.update(c) }
    }

    /// Le resume final reste quelques minutes sur l'ecran verrouille.
    func end(_ state: WalkAttributes.ContentState?) {
        let all = Activity<WalkAttributes>.activities
        activity = nil
        last = nil
        let c = state.map { ActivityContent(state: $0, staleDate: nil) }
        Task {
            for a in all {
                await a.end(c, dismissalPolicy: .after(Date().addingTimeInterval(5 * 60)))
            }
        }
    }

    private func content(_ s: WalkAttributes.ContentState) -> ActivityContent<WalkAttributes.ContentState> {
        ActivityContent(state: s, staleDate: Date().addingTimeInterval(staleAfter))
    }
}
