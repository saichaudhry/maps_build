import SwiftData
import SwiftUI

@main
struct CalmDriveOSApp: App {
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // BGTaskScheduler requires registration before launch completes.
        DepartureAgent.registerBackgroundTask()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .modelContainer(for: DriverDNA.self)
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                DepartureAgent.shared.scheduleRefresh()
            }
        }
    }
}
