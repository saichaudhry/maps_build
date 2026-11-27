import ActivityKit
import BackgroundTasks
import CoreLocation
import EventKit
import Foundation

/// Watches the calendar for the next event with a location, asks the backend
/// for the latest safe departure t* (ETA90 <= start time), and keeps a Live
/// Activity on the Lock Screen / Dynamic Island up to date. Re-runs itself via
/// BGAppRefreshTask so the nudge stays fresh while the app is suspended.
@MainActor
final class DepartureAgent {
    static let shared = DepartureAgent()
    nonisolated static let refreshTaskID = "com.calmdrive.departure-refresh"

    private let store = EKEventStore()
    private let api = APIClient.shared
    private var activity: Activity<LeaveNudgeAttributes>?

    struct UpcomingTrip: Sendable {
        var title: String
        var start: Date
        var destination: LatLng
    }

    // MARK: Background task plumbing

    /// Must be called before the app finishes launching.
    nonisolated static func registerBackgroundTask() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: refreshTaskID, using: nil) { @Sendable task in
            let box = TaskBox(task: task)
            Task { @MainActor in
                await DepartureAgent.shared.handleRefresh(box)
            }
        }
    }

    /// BGTask isn't Sendable; it is only touched from the main actor after this hop.
    final class TaskBox: @unchecked Sendable {
        let task: BGTask
        init(task: BGTask) { self.task = task }
    }

    /// The expiration handler fires on a background queue, so build it outside the main actor.
    private nonisolated static func makeExpirationHandler(_ work: Task<TimeInterval, Never>) -> @Sendable () -> Void {
        { work.cancel() }
    }

    func scheduleRefresh(after interval: TimeInterval = 15 * 60) {
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshTaskID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: interval)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            print("[DepartureAgent] could not schedule refresh: \(error)")
        }
    }

    private func handleRefresh(_ box: TaskBox) async {
        let work = Task { @MainActor in await self.evaluate() }
        box.task.expirationHandler = Self.makeExpirationHandler(work)
        let next = await work.value
        // Refresh more often as departure approaches.
        scheduleRefresh(after: next)
        box.task.setTaskCompleted(success: true)
    }

    // MARK: Calendar

    /// Uses its own store so no main-actor state is sent into EventKit's async API.
    nonisolated static func requestCalendarAccess() async -> Bool {
        let store = EKEventStore()
        return (try? await store.requestFullAccessToEvents()) ?? false
    }

    func nextTrip(within hours: Double = 12) async -> UpcomingTrip? {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return nil }
        let now = Date()
        let predicate = store.predicateForEvents(withStart: now, end: now.addingTimeInterval(hours * 3600), calendars: nil)
        let events = store.events(matching: predicate)
            .filter { !$0.isAllDay }
            .sorted { $0.startDate < $1.startDate }

        for event in events {
            if let geo = event.structuredLocation?.geoLocation {
                return UpcomingTrip(title: event.title ?? "Event", start: event.startDate,
                                    destination: LatLng(lat: geo.coordinate.latitude, lon: geo.coordinate.longitude))
            }
            if let address = event.location, !address.isEmpty,
               let coordinate = await geocode(address) {
                return UpcomingTrip(title: event.title ?? address, start: event.startDate, destination: coordinate)
            }
        }
        return nil
    }

    private func geocode(_ address: String) async -> LatLng? {
        let placemarks = try? await CLGeocoder().geocodeAddressString(address)
        guard let c = placemarks?.first?.location?.coordinate else { return nil }
        return LatLng(lat: c.latitude, lon: c.longitude)
    }

    // MARK: Core loop

    /// Recomputes t* and updates the Live Activity. Returns seconds until the next check.
    @discardableResult
    func evaluate() async -> TimeInterval {
        guard let trip = await nextTrip() else {
            await endActivity()
            return 30 * 60
        }
        guard let origin = CLLocationManager().location?.coordinate else { return 15 * 60 }

        do {
            let result = try await api.leaveTime(
                from: LatLng(lat: origin.latitude, lon: origin.longitude),
                to: trip.destination,
                deadline: trip.start,
                mode: .calm,
                dna: DriverDNASnapshot.load()
            )
            await present(result, for: trip)
            let untilLeave = result.leaveAt.timeIntervalSinceNow
            switch untilLeave {
            case ..<(20 * 60): return 5 * 60
            case ..<(60 * 60): return 10 * 60
            default: return 20 * 60
            }
        } catch {
            print("[DepartureAgent] leave-time failed: \(error)")
            return 15 * 60
        }
    }

    // MARK: Live Activity

    private func present(_ result: LeaveTimeResponse, for trip: UpcomingTrip) async {
        let state = LeaveNudgeAttributes.ContentState(
            leaveAt: result.leaveAt,
            arriveBy50: result.arriveBy50,
            arriveBy90: result.arriveBy90,
            phase: .from(leaveAt: result.leaveAt, feasible: result.feasible),
            routeMode: result.mode.rawValue
        )
        let content = ActivityContent(state: state, staleDate: result.leaveAt.addingTimeInterval(10 * 60))

        if let activity, activity.attributes.deadline == trip.start {
            await activity.update(content)
            return
        }
        await endActivity()

        // Only surface the nudge within two hours of departure.
        guard ActivityAuthorizationInfo().areActivitiesEnabled,
              result.leaveAt.timeIntervalSinceNow < 2 * 3600
        else { return }
        do {
            activity = try Activity.request(
                attributes: LeaveNudgeAttributes(destinationName: trip.title, deadline: trip.start),
                content: content,
                pushType: nil
            )
        } catch {
            print("[DepartureAgent] Live Activity request failed: \(error)")
        }
    }

    /// Start a nudge for a manually chosen destination (from the phone UI).
    func startManualNudge(_ result: LeaveTimeResponse, destinationName: String, deadline: Date,
                          destination: LatLng) async {
        await present(result, for: UpcomingTrip(title: destinationName, start: deadline, destination: destination))
    }

    func endActivity() async {
        guard let activity else { return }
        await activity.end(nil, dismissalPolicy: .immediate)
        self.activity = nil
    }
}
