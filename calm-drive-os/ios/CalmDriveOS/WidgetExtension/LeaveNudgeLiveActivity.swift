import ActivityKit
import SwiftUI
import WidgetKit

@main
struct CalmDriveWidgetsBundle: WidgetBundle {
    var body: some Widget {
        LeaveNudgeLiveActivity()
    }
}

struct LeaveNudgeLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: LeaveNudgeAttributes.self) { context in
            LeaveNudgeLockScreenView(context: context)
                .activityBackgroundTint(Color.black.opacity(0.55))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(context.state.phase.headline, systemImage: "car.fill")
                        .font(.caption)
                        .foregroundStyle(context.state.phase.tint)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    LeaveCountdown(leaveAt: context.state.leaveAt)
                        .font(.title3.monospacedDigit())
                        .frame(maxWidth: 80)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.attributes.destinationName)
                        .font(.headline)
                        .lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    ArrivalBand(state: context.state, deadline: context.attributes.deadline)
                }
            } compactLeading: {
                Image(systemName: "car.fill").foregroundStyle(context.state.phase.tint)
            } compactTrailing: {
                LeaveCountdown(leaveAt: context.state.leaveAt)
                    .font(.caption2.monospacedDigit())
                    .frame(maxWidth: 48)
            } minimal: {
                Image(systemName: "car.fill").foregroundStyle(context.state.phase.tint)
            }
        }
    }
}

private struct LeaveNudgeLockScreenView: View {
    let context: ActivityViewContext<LeaveNudgeAttributes>

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(context.state.phase.headline, systemImage: "car.fill")
                    .font(.headline)
                    .foregroundStyle(context.state.phase.tint)
                Spacer()
                LeaveCountdown(leaveAt: context.state.leaveAt)
                    .font(.title2.monospacedDigit().weight(.semibold))
            }
            Text("To \(context.attributes.destinationName) · leave by \(context.state.leaveAt.formatted(date: .omitted, time: .shortened))")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.85))
            ArrivalBand(state: context.state, deadline: context.attributes.deadline)
        }
        .padding()
        .foregroundStyle(.white)
    }
}

/// Counts down to t*; flips to "Go" once it passes.
private struct LeaveCountdown: View {
    let leaveAt: Date

    var body: some View {
        if leaveAt > .now {
            Text(timerInterval: Date.now...leaveAt, countsDown: true)
                .multilineTextAlignment(.trailing)
        } else {
            Text("Go").bold()
        }
    }
}

/// "Likely 8:52 · 90% by 8:57 · due 9:00"
private struct ArrivalBand: View {
    let state: LeaveNudgeAttributes.ContentState
    let deadline: Date

    var body: some View {
        HStack(spacing: 12) {
            stat("Likely", state.arriveBy50)
            stat("90%", state.arriveBy90)
            stat("Due", deadline)
            Spacer()
            Text(state.routeMode.capitalized)
                .font(.caption2)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.white.opacity(0.15), in: Capsule())
        }
    }

    private func stat(_ label: String, _ date: Date) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(label).font(.caption2).opacity(0.7)
            Text(date.formatted(date: .omitted, time: .shortened)).font(.caption.monospacedDigit())
        }
    }
}

extension LeaveNudgeAttributes.ContentState.Phase {
    var tint: Color {
        switch self {
        case .relaxed: return .mint
        case .leaveSoon: return .yellow
        case .leaveNow: return .orange
        case .atRisk: return .red
        }
    }
}
