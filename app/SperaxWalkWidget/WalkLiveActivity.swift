import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

struct WalkLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: WalkAttributes.self) { ctx in
            LockScreenView(ctx: ctx)
                .padding(16)
        } dynamicIsland: { ctx in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    SpeedText(mph: ctx.state.mph, kmh: ctx.state.kmh, size: 34)
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    VStack(alignment: .trailing, spacing: 2) {
                        Chrono(start: ctx.attributes.start)
                            .font(.title2.weight(.semibold))
                            .multilineTextAlignment(.trailing)
                        if let bpm = ctx.state.bpm {
                            HeartRateBadge(bpm: bpm)
                        }
                    }
                    .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 10) {
                        StatsRow(state: ctx.state, isStale: ctx.isStale)
                        Controls(state: ctx.state)
                    }
                }
            } compactLeading: {
                HStack(spacing: 3) {
                    Image(systemName: "figure.walk")
                    Text(Units.speedValue(ctx.state.mph, kmh: ctx.state.kmh)).monospacedDigit()
                }
                .foregroundStyle(.green)
            } compactTrailing: {
                if let bpm = ctx.state.bpm {
                    HStack(spacing: 2) {
                        Image(systemName: "heart.fill")
                        Text("\(bpm)").monospacedDigit()
                    }
                    .foregroundStyle(.red)
                } else {
                    Chrono(start: ctx.attributes.start)
                        .frame(maxWidth: 56)
                        .multilineTextAlignment(.trailing)
                }
            } minimal: {
                Text(Units.speedValue(ctx.state.mph, kmh: ctx.state.kmh))
                    .monospacedDigit()
                    .foregroundStyle(.green)
            }
        }
    }
}

private struct LockScreenView: View {
    let ctx: ActivityViewContext<WalkAttributes>

    var body: some View {
        VStack(spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                SpeedText(mph: ctx.state.mph, kmh: ctx.state.kmh, size: 40)
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Chrono(start: ctx.attributes.start)
                        .font(.title.weight(.semibold))
                        .multilineTextAlignment(.trailing)
                    if let bpm = ctx.state.bpm {
                        HeartRateBadge(bpm: bpm)
                    }
                }
            }
            StatsRow(state: ctx.state, isStale: ctx.isStale)
            Controls(state: ctx.state)
        }
    }
}

private struct HeartRateBadge: View {
    let bpm: Int
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "heart.fill")
            Text("\(bpm) bpm").monospacedDigit()
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.red)
    }
}

private struct SpeedText: View {
    let mph: Double
    let kmh: Bool
    let size: CGFloat

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(Units.speedValue(mph, kmh: kmh))
                .font(.system(size: size, weight: .semibold, design: .rounded))
                .monospacedDigit()
            Text(Units.speedUnit(kmh: kmh)).font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Defile seul, sans mise a jour de la Live Activity.
private struct Chrono: View {
    let start: Date
    var body: some View { Text(start, style: .timer).monospacedDigit() }
}

private struct StatsRow: View {
    let state: WalkAttributes.ContentState
    let isStale: Bool

    var body: some View {
        HStack {
            Label(String(format: "%.2f km", state.meters / 1000), systemImage: "point.topleft.down.to.point.bottomright.curvepath")
            Spacer()
            Label("\(state.steps)", systemImage: "shoeprints.fill")
            Spacer()
            status
        }
        .font(.subheadline)
        .monospacedDigit()
    }

    @ViewBuilder private var status: some View {
        if !state.connected {
            Text("Déconnecté").foregroundStyle(.orange)
        } else if isStale {
            Text("App inactive").foregroundStyle(.orange)
        } else if let stage = state.stage, !state.paused {
            Text("Palier \(stage)").foregroundStyle(.green)
        } else if state.paused {
            Text("En pause").foregroundStyle(.secondary)
        } else {
            Text("En marche").foregroundStyle(.green)
        }
    }
}

/// Les boutons declenchent des `LiveActivityIntent`, executes dans l'app.
private struct Controls: View {
    let state: WalkAttributes.ContentState

    var body: some View {
        HStack(spacing: 12) {
            Button(intent: SlowDownIntent()) {
                Image(systemName: "minus").frame(maxWidth: .infinity, minHeight: 28)
            }
            Button(intent: TogglePauseIntent()) {
                Image(systemName: state.paused ? "play.fill" : "pause.fill")
                    .frame(maxWidth: .infinity, minHeight: 28)
            }
            Button(intent: SpeedUpIntent()) {
                Image(systemName: "plus").frame(maxWidth: .infinity, minHeight: 28)
            }
        }
        .buttonStyle(.bordered)
        .tint(.green)
        .disabled(!state.connected)
    }
}
