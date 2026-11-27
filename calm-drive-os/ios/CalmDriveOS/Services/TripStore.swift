import CoreLocation
import Foundation
import Observation

/// Single source of truth shared by the phone UI and the CarPlay scene.
@MainActor
@Observable
final class TripStore {
    static let shared = TripStore()

    var destinationName: String = "Destination"
    var destination: LatLng?
    var plan: PlanResponse?
    var selectedMode: RouteMode = .calm
    var leave: LeaveTimeResponse?
    var errands: ErrandsResponse?
    var lastError: String?
    var isLoading = false

    let api = APIClient.shared
    let tracker = DrivingTracker()

    var currentLocation: LatLng? {
        tracker.lastLocation.map { LatLng(lat: $0.latitude, lon: $0.longitude) }
    }

    /// Shape currently shown on the map: errand route if present, else the selected plan.
    var activeShape: String? {
        errands?.route?.shape ?? plan?.route(selectedMode).shape
    }

    func refreshPlan(dna: DriverDNAPayload) async {
        guard let origin = currentLocation, let destination else {
            lastError = "Need a current location and a destination"
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            let p = try await api.plan(from: origin, to: destination, dna: dna)
            plan = p
            selectedMode = p.recommended
            errands = nil
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    func addErrands(_ text: String) async {
        guard let origin = currentLocation, let destination else {
            lastError = "Pick a destination before adding errands"
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            errands = try await api.errands(text, from: origin, to: destination, mode: selectedMode)
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }
}
