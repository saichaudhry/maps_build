import CoreLocation
import SwiftData
import SwiftUI

struct ContentView: View {
    @Environment(\.modelContext) private var modelContext
    @Query private var dnaRecords: [DriverDNA]

    @State private var store = TripStore.shared
    @State private var voice = VoiceErrandCapture()
    @State private var destLat = "40.4433"
    @State private var destLon = "-79.9436"
    @State private var deadline = Date().addingTimeInterval(90 * 60)
    @State private var errandText = ""

    private var dna: DriverDNA {
        if let existing = dnaRecords.first { return existing }
        let created = DriverDNA()
        modelContext.insert(created)
        return created
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            CalmMapView(
                mainShape: store.activeShape,
                altShape: store.errands == nil ? store.plan?.route(store.selectedMode == .calm ? .fastest : .calm).shape : nil,
                stops: store.errands?.stops.map {
                    CLLocationCoordinate2D(latitude: $0.place.location.lat, longitude: $0.place.location.lon)
                } ?? []
            )
            .ignoresSafeArea()

            panel
                .padding()
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
        }
        .task {
            store.tracker.onLeftTurn = { wait in dna.recordLeftTurn(waitSec: wait); persist() }
            store.tracker.onTripFinished = { trip in
                if let expected = store.plan?.route(store.selectedMode).band.eta50Sec {
                    dna.recordTrip(observedSec: trip.duration, expectedSec: expected, startedAt: trip.startedAt)
                    persist()
                }
            }
            store.tracker.start()
            _ = await DepartureAgent.requestCalendarAccess()
            await DepartureAgent.shared.evaluate()
        }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                TextField("Lat", text: $destLat).keyboardType(.numbersAndPunctuation)
                TextField("Lon", text: $destLon).keyboardType(.numbersAndPunctuation)
                Button {
                    Task { await plan() }
                } label: {
                    Label("Plan", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.isLoading)
            }
            .textFieldStyle(.roundedBorder)

            if let plan = store.plan {
                Picker("Route", selection: $store.selectedMode) {
                    ForEach(RouteMode.allCases, id: \.self) { mode in
                        Text(label(for: plan.route(mode), recommended: plan.recommended == mode)).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                Text(plan.reason).font(.footnote).foregroundStyle(.secondary)
            }

            HStack {
                DatePicker("Arrive by", selection: $deadline, displayedComponents: [.hourAndMinute])
                Button("Leave when?") { Task { await leaveTime() } }
                    .buttonStyle(.bordered)
                    .disabled(store.isLoading)
            }
            if let leave = store.leave {
                Text(leave.feasible
                     ? "Leave at \(leave.leaveAt.formatted(date: .omitted, time: .shortened)) — 90% sure you're there by \(leave.arriveBy90.formatted(date: .omitted, time: .shortened))"
                     : "Even leaving now you may be \(Int((leave.expectedLateSec ?? 0) / 60)) min late")
                    .font(.callout)
            }

            HStack {
                TextField("Errands, e.g. \"CVS then gas\"", text: $errandText)
                    .textFieldStyle(.roundedBorder)
                Button {
                    Task { await toggleVoice() }
                } label: {
                    Image(systemName: voice.state == .listening ? "stop.circle.fill" : "mic.circle.fill")
                        .font(.title2)
                }
                Button("Add") { Task { await store.addErrands(errandText) } }
                    .disabled(errandText.trimmingCharacters(in: .whitespaces).isEmpty || store.isLoading)
            }
            if let errands = store.errands {
                ForEach(Array(errands.stops.enumerated()), id: \.offset) { i, stop in
                    Text("\(i + 1). \(stop.place.name) · +\(Int(stop.arriveOffsetSec / 60)) min")
                        .font(.footnote)
                }
                Text("Detour \(Int(errands.detourSec / 60)) min (incl. stops)")
                    .font(.footnote).foregroundStyle(.secondary)
            }

            if let error = store.lastError {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
        }
    }

    private func label(for route: PlannedRoute, recommended: Bool) -> String {
        let name = route.mode == .calm ? "Calm" : "Fastest"
        let p50 = Int(route.band.eta50Sec / 60)
        let p90 = Int(route.band.eta90Sec / 60)
        return "\(name) \(p50)–\(p90)m\(recommended ? " ★" : "")"
    }

    private func setDestination() -> Bool {
        guard let lat = Double(destLat), let lon = Double(destLon) else {
            store.lastError = "Destination must be numeric lat/lon"
            return false
        }
        store.destination = LatLng(lat: lat, lon: lon)
        return true
    }

    private func plan() async {
        guard setDestination() else { return }
        let payload = dna.payload()
        DriverDNASnapshot.save(payload)
        await store.refreshPlan(dna: payload)
    }

    private func leaveTime() async {
        guard setDestination(), let origin = store.currentLocation, let destination = store.destination else { return }
        do {
            let result = try await store.api.leaveTime(from: origin, to: destination, deadline: deadline,
                                                       mode: store.selectedMode, dna: dna.payload())
            store.leave = result
            await DepartureAgent.shared.startManualNudge(result, destinationName: store.destinationName,
                                                         deadline: deadline, destination: destination)
        } catch {
            store.lastError = error.localizedDescription
        }
    }

    private func toggleVoice() async {
        if voice.state == .listening {
            let text = voice.stop()
            if !text.isEmpty {
                errandText = text
                await store.addErrands(text)
            }
        } else {
            await voice.start()
        }
    }

    private func persist() {
        try? modelContext.save()
        DriverDNASnapshot.save(dna.payload())
    }
}
