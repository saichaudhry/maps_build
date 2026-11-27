import Foundation
import SwiftData

/// What the backend needs to personalize ETAs (mirrors backend `DriverDNA`).
struct DriverDNAPayload: Codable, Sendable, Equatable {
    var speedFactor: Double
    var leftTurnPenaltySec: Double

    static let neutral = DriverDNAPayload(speedFactor: 1.0, leftTurnPenaltySec: 0)
}

enum DriveTimeBucket: Int, CaseIterable, Sendable {
    case overnight = 0, amPeak, midday, pmPeak, evening

    init(date: Date, calendar: Calendar = .current) {
        let h = calendar.component(.hour, from: date)
        switch h {
        case 7..<9: self = .amPeak
        case 9..<16: self = .midday
        case 16..<19: self = .pmPeak
        case 19..<23: self = .evening
        default: self = .overnight
        }
    }
}

/// On-device model of how *this* driver deviates from the router.
/// Everything is an exponentially weighted moving average so recent habits
/// matter most and a single weird trip can't swing the numbers.
@Model
final class DriverDNA {
    /// observed / expected travel time, per time-of-day bucket.
    var speedFactors: [Double] = Array(repeating: 1.0, count: DriveTimeBucket.allCases.count)
    var speedSamples: [Int] = Array(repeating: 0, count: DriveTimeBucket.allCases.count)
    /// Seconds lost per unprotected left turn.
    var leftTurnPenaltySec: Double = 0
    var leftTurnSamples: Int = 0
    var updatedAt: Date = Date.distantPast

    init() {}

    /// Faster adaptation while we know little, settling to `floorAlpha`.
    private static func alpha(samples: Int, floorAlpha: Double = 0.1) -> Double {
        max(floorAlpha, 1.0 / Double(samples + 1))
    }

    func recordTrip(observedSec: Double, expectedSec: Double, startedAt: Date) {
        guard expectedSec > 120, observedSec > 0 else { return }
        let ratio = min(1.6, max(0.7, observedSec / expectedSec))
        let b = DriveTimeBucket(date: startedAt).rawValue
        let a = Self.alpha(samples: speedSamples[b])
        speedFactors[b] = (1 - a) * speedFactors[b] + a * ratio
        speedSamples[b] += 1
        updatedAt = .now
    }

    func recordLeftTurn(waitSec: Double) {
        guard waitSec >= 0, waitSec < 180 else { return }
        let a = Self.alpha(samples: leftTurnSamples, floorAlpha: 0.05)
        leftTurnPenaltySec = (1 - a) * leftTurnPenaltySec + a * waitSec
        leftTurnSamples += 1
        updatedAt = .now
    }

    func speedFactor(at date: Date) -> Double {
        let b = DriveTimeBucket(date: date).rawValue
        // Shrink toward 1.0 until the bucket has a handful of samples.
        let confidence = min(1.0, Double(speedSamples[b]) / 5.0)
        return 1.0 + (speedFactors[b] - 1.0) * confidence
    }

    func payload(at date: Date = .now) -> DriverDNAPayload {
        let turnConfidence = min(1.0, Double(leftTurnSamples) / 10.0)
        return DriverDNAPayload(
            speedFactor: speedFactor(at: date),
            leftTurnPenaltySec: leftTurnPenaltySec * turnConfidence
        )
    }
}

/// Lightweight snapshot so background code (BGAppRefreshTask) can personalize
/// requests without opening a SwiftData container.
enum DriverDNASnapshot {
    private static let key = "calmdrive.dna.snapshot"

    static func save(_ payload: DriverDNAPayload) {
        if let data = try? JSONEncoder().encode(payload) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    static func load() -> DriverDNAPayload {
        guard let data = UserDefaults.standard.data(forKey: key),
              let payload = try? JSONDecoder().decode(DriverDNAPayload.self, from: data)
        else { return .neutral }
        return payload
    }
}
