import CoreLocation
import CoreMotion
import Foundation
import Observation

/// Detects driving (CoreMotion), records trips (CoreLocation), and extracts the
/// two signals DriverDNA learns from: trip time vs. expected, and left-turn waits.
@MainActor
@Observable
final class DrivingTracker: NSObject {
    struct TripSummary: Sendable {
        var startedAt: Date
        var endedAt: Date
        var distanceM: Double
        var duration: TimeInterval { endedAt.timeIntervalSince(startedAt) }
    }

    private(set) var lastLocation: CLLocationCoordinate2D?
    private(set) var isDriving = false
    private(set) var currentSpeedMps: Double = 0
    private(set) var authorization: CLAuthorizationStatus = .notDetermined

    /// Called with seconds spent nearly stopped right before a left turn.
    var onLeftTurn: ((Double) -> Void)?
    /// Called when a drive ends.
    var onTripFinished: ((TripSummary) -> Void)?

    @ObservationIgnored private let locationManager = CLLocationManager()
    @ObservationIgnored private let activityManager = CMMotionActivityManager()

    private struct Fix {
        var time: Date
        var coordinate: CLLocationCoordinate2D
        var speed: Double
        var course: Double
    }

    @ObservationIgnored private var recent: [Fix] = []
    @ObservationIgnored private var tripStart: Date?
    @ObservationIgnored private var tripDistance: Double = 0
    @ObservationIgnored private var lastTurnAt: Date = .distantPast
    @ObservationIgnored private var stationarySince: Date?

    override init() {
        super.init()
        locationManager.delegate = self
        locationManager.activityType = .automotiveNavigation
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.distanceFilter = 5
        locationManager.pausesLocationUpdatesAutomatically = true
        authorization = locationManager.authorizationStatus
    }

    func start() {
        if authorization == .notDetermined {
            locationManager.requestWhenInUseAuthorization()
        } else if authorization == .authorizedWhenInUse {
            // Escalate so trips are learned with the app in the background.
            locationManager.requestAlwaysAuthorization()
        }
        locationManager.startUpdatingLocation()
        startMotion()
    }

    func stop() {
        locationManager.stopUpdatingLocation()
        activityManager.stopActivityUpdates()
    }

    private func startMotion() {
        guard CMMotionActivityManager.isActivityAvailable() else { return }
        activityManager.startActivityUpdates(to: .main) { [weak self] activity in
            guard let activity else { return }
            let automotive = activity.automotive && activity.confidence != .low
            let stationary = activity.stationary
            MainActor.assumeIsolated {
                self?.handleActivity(automotive: automotive, stationary: stationary)
            }
        }
    }

    private func handleActivity(automotive: Bool, stationary: Bool) {
        if automotive && !isDriving {
            isDriving = true
            tripStart = .now
            tripDistance = 0
            recent.removeAll()
            locationManager.allowsBackgroundLocationUpdates = authorization == .authorizedAlways
        } else if !automotive && !stationary && isDriving {
            // Walking / cycling after a drive = trip over. (Stationary alone is a red light.)
            finishTrip()
        }
    }

    private func finishTrip() {
        guard let start = tripStart else { return }
        isDriving = false
        tripStart = nil
        locationManager.allowsBackgroundLocationUpdates = false
        let summary = TripSummary(startedAt: start, endedAt: .now, distanceM: tripDistance)
        if summary.duration > 120 { onTripFinished?(summary) }
    }

    private func ingest(_ fix: Fix) {
        if let prev = recent.last {
            tripDistance += CLLocation(latitude: prev.coordinate.latitude, longitude: prev.coordinate.longitude)
                .distance(from: CLLocation(latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude))
        }
        lastLocation = fix.coordinate
        currentSpeedMps = max(0, fix.speed)

        if fix.speed >= 0 && fix.speed < 1.5 {
            stationarySince = stationarySince ?? fix.time
        }

        recent.append(fix)
        recent.removeAll { fix.time.timeIntervalSince($0.time) > 45 }
        if isDriving { detectLeftTurn(latest: fix) }
        if fix.speed > 3 { stationarySince = nil }
    }

    /// A left turn = heading swings 60–135° counter-clockwise within ~12 s while
    /// moving. The friction is how long we sat nearly stopped just before it.
    private func detectLeftTurn(latest: Fix) {
        guard latest.speed > 3, latest.course >= 0,
              latest.time.timeIntervalSince(lastTurnAt) > 20,
              let before = recent.last(where: {
                  latest.time.timeIntervalSince($0.time) >= 6 &&
                  latest.time.timeIntervalSince($0.time) <= 12 && $0.course >= 0
              })
        else { return }

        var delta = latest.course - before.course   // clockwise positive
        if delta > 180 { delta -= 360 }
        if delta < -180 { delta += 360 }
        guard delta <= -60 && delta >= -135 else { return }

        lastTurnAt = latest.time
        let slowFixes = recent.filter { $0.time <= before.time && $0.speed >= 0 && $0.speed < 1.5 }
        let wait: TimeInterval
        if let first = slowFixes.first, let last = slowFixes.last {
            wait = last.time.timeIntervalSince(first.time)
        } else {
            wait = 0
        }
        onLeftTurn?(wait)
    }
}

extension DrivingTracker: @preconcurrency CLLocationManagerDelegate {
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        authorization = manager.authorizationStatus
        if authorization == .authorizedWhenInUse || authorization == .authorizedAlways {
            manager.startUpdatingLocation()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        for loc in locations where loc.horizontalAccuracy >= 0 && loc.horizontalAccuracy < 50 {
            ingest(Fix(time: loc.timestamp, coordinate: loc.coordinate, speed: loc.speed, course: loc.course))
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // Transient (e.g. kCLErrorLocationUnknown); CoreLocation keeps trying.
    }
}
