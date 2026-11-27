import ActivityKit
import Foundation

/// Shared between the app (which starts/updates the activity) and the widget
/// extension (which renders it on the Lock Screen and in the Dynamic Island).
struct LeaveNudgeAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable, Sendable {
        enum Phase: String, Codable, Hashable, Sendable {
            case relaxed    // more than 15 min of slack
            case leaveSoon  // within 15 min of t*
            case leaveNow   // at or past t*
            case atRisk     // even leaving now, p90 misses the deadline
        }

        var leaveAt: Date
        var arriveBy50: Date
        var arriveBy90: Date
        var phase: Phase
        var routeMode: String
    }

    var destinationName: String
    var deadline: Date
}

extension LeaveNudgeAttributes.ContentState.Phase {
    static func from(leaveAt: Date, feasible: Bool, now: Date = .now) -> Self {
        guard feasible else { return .atRisk }
        let minutes = leaveAt.timeIntervalSince(now) / 60
        if minutes <= 0 { return .leaveNow }
        if minutes <= 15 { return .leaveSoon }
        return .relaxed
    }

    var headline: String {
        switch self {
        case .relaxed: return "No rush"
        case .leaveSoon: return "Leave soon"
        case .leaveNow: return "Time to go"
        case .atRisk: return "Running tight"
        }
    }
}
