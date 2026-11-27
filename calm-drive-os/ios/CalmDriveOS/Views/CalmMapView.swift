import CoreLocation
import MapLibre
import SwiftUI
import UIKit

// MARK: - Polyline6

/// Decoder for Valhalla's encoded polylines (precision 1e6, not Google's 1e5).
enum Polyline6 {
    static func decode(_ encoded: String, precision: Double = 1e6) -> [CLLocationCoordinate2D] {
        var coordinates: [CLLocationCoordinate2D] = []
        let bytes = Array(encoded.utf8)
        var index = 0
        var lat = 0
        var lon = 0

        func next() -> Int? {
            var result = 0
            var shift = 0
            var byte: Int
            repeat {
                guard index < bytes.count else { return nil }
                byte = Int(bytes[index]) - 63
                index += 1
                result |= (byte & 0x1F) << shift
                shift += 5
            } while byte >= 0x20
            return (result & 1) != 0 ? ~(result >> 1) : (result >> 1)
        }

        while index < bytes.count {
            guard let dLat = next(), let dLon = next() else { break }
            lat += dLat
            lon += dLon
            coordinates.append(CLLocationCoordinate2D(latitude: Double(lat) / precision,
                                                      longitude: Double(lon) / precision))
        }
        return coordinates
    }
}

// MARK: - Map style

enum CalmMapStyle {
    /// Swap for a self-hosted calm/low-contrast style in production.
    static let url = URL(string: "https://demotiles.maplibre.org/style.json")!
    static let mainColor = UIColor(red: 0.29, green: 0.56, blue: 0.53, alpha: 1)   // muted teal
    static let altColor = UIColor(white: 0.55, alpha: 0.7)
}

// MARK: - MapLibre wrapper

struct CalmMapView: UIViewRepresentable {
    var mainShape: String?
    var altShape: String?
    var stops: [CLLocationCoordinate2D] = []
    var showsUserLocation = true

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MLNMapView {
        let map = MLNMapView(frame: .zero, styleURL: CalmMapStyle.url)
        map.delegate = context.coordinator
        map.showsUserLocation = showsUserLocation
        map.userTrackingMode = .follow
        map.compassView.isHidden = true
        map.logoView.alpha = 0.5
        map.setCenter(CLLocationCoordinate2D(latitude: 40.4406, longitude: -79.9959), zoomLevel: 11, animated: false)
        return map
    }

    func updateUIView(_ map: MLNMapView, context: Context) {
        context.coordinator.render(on: map, main: mainShape, alt: altShape, stops: stops)
    }

    @MainActor
    final class Coordinator: NSObject, @preconcurrency MLNMapViewDelegate {
        private var styleLoaded = false
        private var pending: (main: String?, alt: String?, stops: [CLLocationCoordinate2D]) = (nil, nil, [])
        private var renderedMain: String?
        private var stopAnnotations: [MLNPointAnnotation] = []

        func mapView(_ mapView: MLNMapView, didFinishLoading style: MLNStyle) {
            styleLoaded = true
            render(on: mapView, main: pending.main, alt: pending.alt, stops: pending.stops)
        }

        func render(on map: MLNMapView, main: String?, alt: String?, stops: [CLLocationCoordinate2D]) {
            pending = (main, alt, stops)
            guard styleLoaded, let style = map.style else { return }

            setLine(in: style, id: "route-alt", shape: alt, color: CalmMapStyle.altColor, width: 5, below: nil)
            setLine(in: style, id: "route-main", shape: main, color: CalmMapStyle.mainColor, width: 7, below: nil)

            map.removeAnnotations(stopAnnotations)
            stopAnnotations = stops.enumerated().map { i, c in
                let a = MLNPointAnnotation()
                a.coordinate = c
                a.title = "Stop \(i + 1)"
                return a
            }
            map.addAnnotations(stopAnnotations)

            // Re-frame only when the main route actually changes.
            if let main, main != renderedMain {
                renderedMain = main
                var coords = Polyline6.decode(main)
                if coords.count > 1 {
                    map.userTrackingMode = .none
                    map.setVisibleCoordinates(&coords, count: UInt(coords.count),
                                              edgePadding: UIEdgeInsets(top: 80, left: 40, bottom: 260, right: 40),
                                              animated: true)
                }
            }
        }

        private func setLine(in style: MLNStyle, id: String, shape: String?, color: UIColor, width: Double,
                             below: String?) {
            let coords = shape.map { Polyline6.decode($0) } ?? []
            let feature: MLNShape? = coords.count > 1
                ? MLNPolylineFeature(coordinates: coords, count: UInt(coords.count))
                : nil

            if let source = style.source(withIdentifier: id) as? MLNShapeSource {
                source.shape = feature
                return
            }
            let source = MLNShapeSource(identifier: id, shape: feature, options: nil)
            style.addSource(source)
            let layer = MLNLineStyleLayer(identifier: id, source: source)
            layer.lineColor = NSExpression(forConstantValue: color)
            layer.lineWidth = NSExpression(forConstantValue: width)
            layer.lineCap = NSExpression(forConstantValue: "round")
            layer.lineJoin = NSExpression(forConstantValue: "round")
            style.addLayer(layer)
        }
    }
}
