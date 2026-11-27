import CarPlay
import CoreLocation
import MapLibre
import UIKit

/// CarPlay navigation surface: the calm map in the car window, a CPMapTemplate
/// for controls, and an "Add Errand" button that fits a stop into the trip
/// without anyone touching the phone.
@MainActor
final class CarPlaySceneDelegate: UIResponder, @preconcurrency CPTemplateApplicationSceneDelegate {
    private var interfaceController: CPInterfaceController?
    private var carWindow: CPWindow?
    private var mapController: CarMapViewController?
    private let mapTemplate = CPMapTemplate()

    private static let quickErrands: [(title: String, query: String, symbol: String)] = [
        ("Gas", "gas station", "fuelpump"),
        ("Pharmacy", "pharmacy", "cross.case"),
        ("Groceries", "grocery store", "cart"),
        ("Coffee", "coffee", "cup.and.saucer"),
        ("ATM", "atm", "banknote"),
        ("EV Charging", "EV charging station", "bolt.car"),
    ]

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didConnect interfaceController: CPInterfaceController,
                                  to window: CPWindow) {
        self.interfaceController = interfaceController
        self.carWindow = window

        let controller = CarMapViewController()
        mapController = controller
        window.rootViewController = controller

        let addErrand = CPBarButton(title: "Add Errand") { [weak self] _ in
            self?.presentErrandPicker()
        }
        let recenter = CPBarButton(title: "Overview") { [weak self] _ in
            self?.mapController?.refresh()
        }
        mapTemplate.leadingNavigationBarButtons = [addErrand]
        mapTemplate.trailingNavigationBarButtons = [recenter]
        mapTemplate.automaticallyHidesNavigationBar = false

        interfaceController.setRootTemplate(mapTemplate, animated: false, completion: nil)
        controller.refresh()
    }

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didDisconnect interfaceController: CPInterfaceController,
                                  from window: CPWindow) {
        self.interfaceController = nil
        self.carWindow = nil
        self.mapController = nil
    }

    private func presentErrandPicker() {
        let items: [CPListItem] = Self.quickErrands.map { errand in
            let item = CPListItem(text: errand.title, detailText: nil, image: UIImage(systemName: errand.symbol))
            item.handler = { [weak self] _, completion in
                Task { @MainActor in
                    await self?.addErrand(errand.query)
                    completion()
                }
            }
            return item
        }
        let list = CPListTemplate(title: "Add a stop", sections: [CPListSection(items: items)])
        interfaceController?.pushTemplate(list, animated: true, completion: nil)
    }

    private func addErrand(_ query: String) async {
        let store = TripStore.shared
        await store.addErrands(query)
        interfaceController?.popToRootTemplate(animated: true, completion: nil)

        let message: String
        if let stop = store.errands?.stops.first(where: { $0.errand.query.localizedCaseInsensitiveContains(query) })
            ?? store.errands?.stops.first {
            message = "\(stop.place.name) added · +\(Int((store.errands?.detourSec ?? 0) / 60)) min"
        } else {
            message = store.lastError ?? "No \(query) found along your route"
        }
        let alert = CPNavigationAlert(
            titleVariants: [message],
            subtitleVariants: [],
            image: nil,
            primaryAction: CPAlertAction(title: "OK", style: .default) { _ in },
            secondaryAction: nil,
            duration: 5
        )
        mapTemplate.present(navigationAlert: alert, animated: true)
        mapController?.refresh()
    }
}

/// Hosts the same MapLibre style as the phone, rendered into the CarPlay window.
@MainActor
final class CarMapViewController: UIViewController {
    private let coordinator = CalmMapView.Coordinator()
    private lazy var mapView: MLNMapView = {
        let map = MLNMapView(frame: .zero, styleURL: CalmMapStyle.url)
        map.delegate = coordinator
        map.showsUserLocation = true
        map.userTrackingMode = .followWithCourse
        map.compassView.isHidden = true
        map.attributionButton.isHidden = true
        return map
    }()

    override func loadView() {
        view = mapView
    }

    func refresh() {
        let store = TripStore.shared
        let stops = store.errands?.stops.map {
            CLLocationCoordinate2D(latitude: $0.place.location.lat, longitude: $0.place.location.lon)
        } ?? []
        coordinator.render(on: mapView, main: store.activeShape, alt: nil, stops: stops)
    }
}
