import CoreLocation
import MapKit
import SwiftUI
import UIKit

// MARK: - Custom MKAnnotations & Styled Polylines

public final class WaypointAnnotation: NSObject, MKAnnotation {
    public let index: Int
    public let totalCount: Int
    public dynamic var coordinate: CLLocationCoordinate2D

    public var title: String? {
        if index == 1 { return "Điểm 1 (Bắt đầu)" }
        if index == totalCount && totalCount > 1 { return "Điểm \(index) (Đích)" }
        return "Điểm \(index)"
    }

    public init(index: Int, totalCount: Int, coordinate: CLLocationCoordinate2D) {
        self.index = index
        self.totalCount = totalCount
        self.coordinate = coordinate
        super.init()
    }
}

public final class PreviewPinAnnotation: NSObject, MKAnnotation {
    public dynamic var coordinate: CLLocationCoordinate2D
    @objc public dynamic var subtitle: String?
    public var title: String? { "Giữ & kéo ghim để di chuyển" }

    public init(coordinate: CLLocationCoordinate2D, subtitle: String? = nil) {
        self.coordinate = coordinate
        self.subtitle = subtitle
        super.init()
    }
}

public final class ActiveTargetAnnotation: NSObject, MKAnnotation {
    public dynamic var coordinate: CLLocationCoordinate2D
    public let isConfirmed: Bool
    public var title: String? { isConfirmed ? "GPS Ảo (Đã khóa)" : "GPS Ảo (Đang khóa...)" }

    public init(coordinate: CLLocationCoordinate2D, isConfirmed: Bool) {
        self.coordinate = coordinate
        self.isConfirmed = isConfirmed
        super.init()
    }
}

public final class MovingVehicleAnnotation: NSObject, MKAnnotation {
    public dynamic var coordinate: CLLocationCoordinate2D
    public let iconName: String
    public var title: String? { "Vị trí mô phỏng" }

    public init(coordinate: CLLocationCoordinate2D, iconName: String = "car.fill") {
        self.coordinate = coordinate
        self.iconName = iconName
        super.init()
    }
}

public final class StartAnchorAnnotation: NSObject, MKAnnotation {
    public dynamic var coordinate: CLLocationCoordinate2D
    public let iconName: String
    public var title: String? { "Xuất phát (Hiện tại)" }

    public init(coordinate: CLLocationCoordinate2D, iconName: String = "car.fill") {
        self.coordinate = coordinate
        self.iconName = iconName
        super.init()
    }
}

public final class StyledRoutePolyline: MKPolyline {
    public enum Kind {
        case leadIn
        case main
        case loopClosing
    }

    public var kind: Kind = .main

    public static func make(coordinates: [CLLocationCoordinate2D], kind: Kind) -> StyledRoutePolyline {
        var mutable = coordinates
        let line = StyledRoutePolyline(coordinates: &mutable, count: mutable.count)
        line.kind = kind
        return line
    }
}

// MARK: - SwiftUI Map View

public struct CustomMapView: UIViewRepresentable {
    @Binding public var focusCoordinate: CLLocationCoordinate2D?
    @Binding public var zoomTrigger: UUID

    public var mode: LocationControlMode
    public var previewPinCoordinate: CLLocationCoordinate2D?
    public var previewPlaceName: String?
    public var activeFixedCoordinate: CLLocationCoordinate2D?
    public var isAccessoryConfirmed: Bool

    public var startAnchorCoordinate: CLLocationCoordinate2D?
    public var waypoints: [CLLocationCoordinate2D]
    public var leadInPath: [CLLocationCoordinate2D]
    public var mainSegmentPaths: [[CLLocationCoordinate2D]]
    public var loopClosingPath: [CLLocationCoordinate2D]
    public var movingVehicleCoordinate: CLLocationCoordinate2D?
    public var transportPreset: RouteTransportPreset
    public var initialFallbackCoordinate: CLLocationCoordinate2D?

    public var onMapTap: (CLLocationCoordinate2D) -> Void
    public var onPreviewPinMoved: ((CLLocationCoordinate2D, Bool) -> Void)?

    public init(
        focusCoordinate: Binding<CLLocationCoordinate2D?>,
        zoomTrigger: Binding<UUID>,
        mode: LocationControlMode,
        previewPinCoordinate: CLLocationCoordinate2D?,
        previewPlaceName: String? = nil,
        activeFixedCoordinate: CLLocationCoordinate2D?,
        isAccessoryConfirmed: Bool,
        startAnchorCoordinate: CLLocationCoordinate2D?,
        waypoints: [CLLocationCoordinate2D],
        leadInPath: [CLLocationCoordinate2D],
        mainSegmentPaths: [[CLLocationCoordinate2D]],
        loopClosingPath: [CLLocationCoordinate2D],
        movingVehicleCoordinate: CLLocationCoordinate2D?,
        transportPreset: RouteTransportPreset = .driving,
        initialFallbackCoordinate: CLLocationCoordinate2D?,
        onMapTap: @escaping (CLLocationCoordinate2D) -> Void,
        onPreviewPinMoved: ((CLLocationCoordinate2D, Bool) -> Void)? = nil
    ) {
        self._focusCoordinate = focusCoordinate
        self._zoomTrigger = zoomTrigger
        self.mode = mode
        self.previewPinCoordinate = previewPinCoordinate
        self.previewPlaceName = previewPlaceName
        self.activeFixedCoordinate = activeFixedCoordinate
        self.isAccessoryConfirmed = isAccessoryConfirmed
        self.startAnchorCoordinate = startAnchorCoordinate
        self.waypoints = waypoints
        self.leadInPath = leadInPath
        self.mainSegmentPaths = mainSegmentPaths
        self.loopClosingPath = loopClosingPath
        self.movingVehicleCoordinate = movingVehicleCoordinate
        self.transportPreset = transportPreset
        self.initialFallbackCoordinate = initialFallbackCoordinate
        self.onMapTap = onMapTap
        self.onPreviewPinMoved = onPreviewPinMoved
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    public func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView(frame: .zero)
        map.delegate = context.coordinator
        map.showsUserLocation = true
        map.showsCompass = false
        map.showsScale = true
        map.mapType = .standard

        // Đặt nút la bàn khóa hướng bên dưới thanh tìm kiếm để không bao giờ bị nút menu che khuất
        let compass = MKCompassButton(mapView: map)
        compass.compassVisibility = .visible
        compass.translatesAutoresizingMaskIntoConstraints = false
        map.addSubview(compass)
        NSLayoutConstraint.activate([
            compass.topAnchor.constraint(equalTo: map.safeAreaLayoutGuide.topAnchor, constant: 98),
            compass.trailingAnchor.constraint(equalTo: map.trailingAnchor, constant: -14),
        ])

        // Zoom fast to cached/initial coordinate if available so map never opens stuck at ocean (0,0)
        if let initial = initialFallbackCoordinate, CLLocationCoordinate2DIsValid(initial) {
            let region = MKCoordinateRegion(
                center: initial,
                latitudinalMeters: 1500,
                longitudinalMeters: 1500
            )
            map.setRegion(region, animated: false)
            context.coordinator.didPerformInitialZoom = true
        }

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        map.addGestureRecognizer(tap)
        return map
    }

    public func updateUIView(_ mapView: MKMapView, context: Context) {
        context.coordinator.parent = self

        // Handle explicit focus or zoom triggers
        if context.coordinator.lastZoomTrigger != zoomTrigger {
            context.coordinator.lastZoomTrigger = zoomTrigger
            if let target = focusCoordinate ?? movingVehicleCoordinate ?? activeFixedCoordinate ?? mapView.userLocation.location?.coordinate {
                let currentSpan = mapView.region.span
                let targetSpan = (currentSpan.latitudeDelta > 0.05 || currentSpan.latitudeDelta == 0)
                    ? MKCoordinateSpan(latitudeDelta: 0.008, longitudeDelta: 0.008)
                    : currentSpan
                let region = MKCoordinateRegion(center: target, span: targetSpan)
                mapView.setRegion(region, animated: true)
            }
        }

        syncOverlays(in: mapView, coordinator: context.coordinator)
        syncAnnotations(in: mapView, coordinator: context.coordinator)
    }

    private func syncOverlays(in mapView: MKMapView, coordinator: Coordinator) {
        let signature = computeOverlaySignature()
        guard coordinator.lastOverlaySignature != signature else { return }
        coordinator.lastOverlaySignature = signature

        let existing = mapView.overlays
        if !existing.isEmpty {
            mapView.removeOverlays(existing)
        }

        var toAdd: [StyledRoutePolyline] = []
        if leadInPath.count >= 2 {
            toAdd.append(StyledRoutePolyline.make(coordinates: leadInPath, kind: .leadIn))
        }
        for path in mainSegmentPaths where path.count >= 2 {
            toAdd.append(StyledRoutePolyline.make(coordinates: path, kind: .main))
        }
        if loopClosingPath.count >= 2 {
            toAdd.append(StyledRoutePolyline.make(coordinates: loopClosingPath, kind: .loopClosing))
        }
        if !toAdd.isEmpty {
            mapView.addOverlays(toAdd)
        }
    }

    private func computeOverlaySignature() -> String {
        func sig(_ pts: [CLLocationCoordinate2D]) -> String {
            guard let f = pts.first, let l = pts.last else { return "0" }
            return String(format: "%d:%.5f,%.5f-%.5f,%.5f", pts.count, f.latitude, f.longitude, l.latitude, l.longitude)
        }
        let mainSig = mainSegmentPaths.map(sig).joined(separator: "|")
        return "\(sig(leadInPath))#\(mainSig)#\(sig(loopClosingPath))"
    }

    private func syncAnnotations(in mapView: MKMapView, coordinator: Coordinator) {
        // Keep vehicle annotation smooth when already present
        if let vehicleCoord = movingVehicleCoordinate {
            if let existingVehicle = mapView.annotations.compactMap({ $0 as? MovingVehicleAnnotation }).first,
               existingVehicle.iconName == transportPreset.systemImage {
                existingVehicle.coordinate = vehicleCoord
            } else {
                let oldVehicles = mapView.annotations.compactMap { $0 as? MovingVehicleAnnotation }
                if !oldVehicles.isEmpty { mapView.removeAnnotations(oldVehicles) }
                mapView.addAnnotation(MovingVehicleAnnotation(coordinate: vehicleCoord, iconName: transportPreset.systemImage))
            }
        } else {
            let oldVehicles = mapView.annotations.compactMap { $0 as? MovingVehicleAnnotation }
            if !oldVehicles.isEmpty { mapView.removeAnnotations(oldVehicles) }
        }

        // Update draggable preview pin in-place without interrupting active user drags
        if !coordinator.isDraggingPreviewPin {
            let existingPreview = mapView.annotations.compactMap { $0 as? PreviewPinAnnotation }.first
            if let previewCoord = previewPinCoordinate {
                if let existingPreview {
                    if abs(existingPreview.coordinate.latitude - previewCoord.latitude) > 1e-6
                        || abs(existingPreview.coordinate.longitude - previewCoord.longitude) > 1e-6 {
                        existingPreview.coordinate = previewCoord
                    }
                    if existingPreview.subtitle != previewPlaceName {
                        existingPreview.subtitle = previewPlaceName
                    }
                } else {
                    mapView.addAnnotation(PreviewPinAnnotation(coordinate: previewCoord, subtitle: previewPlaceName))
                }
            } else if let existingPreview {
                mapView.removeAnnotation(existingPreview)
            }
        }

        // Static annotations rebuilt only when signature changes
        let oldStatic = mapView.annotations.filter {
            $0 is WaypointAnnotation || $0 is ActiveTargetAnnotation || $0 is StartAnchorAnnotation
        }

        var desired: [MKAnnotation] = []
        if mode == .fixed {
            if let activeFixedCoordinate {
                desired.append(ActiveTargetAnnotation(coordinate: activeFixedCoordinate, isConfirmed: isAccessoryConfirmed))
            }
        } else if mode == .route {
            if let startAnchor = startAnchorCoordinate, !leadInPath.isEmpty {
                desired.append(StartAnchorAnnotation(coordinate: startAnchor, iconName: transportPreset.systemImage))
            }
            for (idx, wp) in waypoints.enumerated() {
                desired.append(WaypointAnnotation(index: idx + 1, totalCount: waypoints.count, coordinate: wp))
            }
        }

        // Compare count/coords cheaply to avoid annotation flickering every NMEA tick
        let needsStaticRebuild: Bool
        if oldStatic.count != desired.count {
            needsStaticRebuild = true
        } else {
            var changed = false
            for idx in 0..<oldStatic.count {
                let a = oldStatic[idx]
                let b = desired[idx]
                if abs(a.coordinate.latitude - b.coordinate.latitude) > 1e-6
                    || abs(a.coordinate.longitude - b.coordinate.longitude) > 1e-6
                    || ObjectIdentifier(type(of: a)) != ObjectIdentifier(type(of: b))
                    || (a as? StartAnchorAnnotation)?.iconName != (b as? StartAnchorAnnotation)?.iconName {
                    changed = true
                    break
                }
            }
            needsStaticRebuild = changed
        }

        if needsStaticRebuild {
            if !oldStatic.isEmpty { mapView.removeAnnotations(oldStatic) }
            if !desired.isEmpty { mapView.addAnnotations(desired) }
        }
    }

    // MARK: - Coordinator

    public final class Coordinator: NSObject, MKMapViewDelegate, UIGestureRecognizerDelegate {
        public var parent: CustomMapView
        public var lastZoomTrigger = UUID()
        public var lastOverlaySignature = ""
        public var didPerformInitialZoom = false
        public var isDraggingPreviewPin = false

        public init(parent: CustomMapView) {
            self.parent = parent
        }

        public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            var view: UIView? = touch.view
            while let current = view {
                if current is MKAnnotationView || current is UIControl {
                    return false
                }
                view = current.superview
            }
            return true
        }

        @objc public func handleTap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended, let mapView = gesture.view as? MKMapView else { return }
            let point = gesture.location(in: mapView)
            let coord = mapView.convert(point, toCoordinateFrom: mapView)
            guard CLLocationCoordinate2DIsValid(coord) else { return }
            parent.onMapTap(coord)
        }

        public func mapView(
            _ mapView: MKMapView,
            annotationView view: MKAnnotationView,
            didChange newState: MKAnnotationView.DragState,
            fromOldState oldState: MKAnnotationView.DragState
        ) {
            guard view.annotation is PreviewPinAnnotation else { return }
            switch newState {
            case .starting:
                isDraggingPreviewPin = true
            case .dragging:
                if let coord = view.annotation?.coordinate, CLLocationCoordinate2DIsValid(coord) {
                    parent.onPreviewPinMoved?(coord, false)
                }
            case .ending, .canceling:
                isDraggingPreviewPin = false
                view.setDragState(.none, animated: false)
                if let coord = view.annotation?.coordinate, CLLocationCoordinate2DIsValid(coord) {
                    parent.onPreviewPinMoved?(coord, true)
                }
            default:
                break
            }
        }

        public func mapView(_ mapView: MKMapView, didUpdate userLocation: MKUserLocation) {
            guard !didPerformInitialZoom, let loc = userLocation.location else { return }
            didPerformInitialZoom = true
            let region = MKCoordinateRegion(
                center: loc.coordinate,
                latitudinalMeters: 1200,
                longitudinalMeters: 1200
            )
            mapView.setRegion(region, animated: true)
        }

        public func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            guard let poly = overlay as? StyledRoutePolyline else {
                return MKOverlayRenderer(overlay: overlay)
            }
            let renderer = MKPolylineRenderer(polyline: poly)
            switch poly.kind {
            case .leadIn:
                renderer.strokeColor = UIColor.systemTeal.withAlphaComponent(0.82)
                renderer.lineWidth = 2.0
                renderer.lineDashPattern = [4, 4]
            case .main:
                renderer.strokeColor = UIColor.systemBlue.withAlphaComponent(0.92)
                renderer.lineWidth = 3.5
            case .loopClosing:
                renderer.strokeColor = UIColor.systemPurple.withAlphaComponent(0.82)
                renderer.lineWidth = 2.0
                renderer.lineDashPattern = [4, 4]
            }
            renderer.lineCap = .round
            renderer.lineJoin = .round
            return renderer
        }

        public func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if annotation is MKUserLocation { return nil }

            if let wp = annotation as? WaypointAnnotation {
                let id = "WaypointPin"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView)
                    ?? MKMarkerAnnotationView(annotation: wp, reuseIdentifier: id)
                view.annotation = wp
                view.glyphText = "\(wp.index)"
                view.canShowCallout = true
                if wp.index == 1 {
                    view.markerTintColor = .systemGreen
                } else if wp.index == wp.totalCount && wp.totalCount > 1 {
                    view.markerTintColor = .systemRed
                } else {
                    view.markerTintColor = .systemBlue
                }
                return view
            }

            if annotation is PreviewPinAnnotation {
                let id = "PreviewPin"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView)
                    ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: id)
                view.annotation = annotation
                view.markerTintColor = .systemOrange
                view.glyphImage = UIImage(systemName: "mappin.and.ellipse")
                view.animatesWhenAdded = true
                view.isDraggable = true
                view.canShowCallout = true
                view.displayPriority = .required
                return view
            }

            if let active = annotation as? ActiveTargetAnnotation {
                let id = "ActiveTargetPin"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView)
                    ?? MKMarkerAnnotationView(annotation: active, reuseIdentifier: id)
                view.annotation = active
                view.markerTintColor = active.isConfirmed ? .systemGreen : .systemIndigo
                view.glyphImage = UIImage(systemName: active.isConfirmed ? "checkmark.seal.fill" : "antenna.radiowaves.left.and.right")
                view.canShowCallout = true
                return view
            }

            if let vehicle = annotation as? MovingVehicleAnnotation {
                let id = "MovingVehicle"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView)
                    ?? MKMarkerAnnotationView(annotation: vehicle, reuseIdentifier: id)
                view.annotation = vehicle
                view.markerTintColor = .systemCyan
                view.glyphImage = UIImage(systemName: vehicle.iconName)
                view.displayPriority = .required
                return view
            }

            if let anchor = annotation as? StartAnchorAnnotation {
                let id = "StartAnchor"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView)
                    ?? MKMarkerAnnotationView(annotation: anchor, reuseIdentifier: id)
                view.annotation = anchor
                view.markerTintColor = .systemTeal
                view.glyphImage = UIImage(systemName: anchor.iconName)
                view.canShowCallout = true
                return view
            }

            return nil
        }
    }
}
