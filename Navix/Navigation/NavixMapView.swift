//
//  NavixMapView.swift
//  Navix
//

import SwiftUI
import MapKit
import CoreLocation

// MARK: - Distinct Polyline Overlay Subclasses

final class LeadInPolyline: MKPolyline {}
final class MainRoutePolyline: MKPolyline {}
final class LoopReturnPolyline: MKPolyline {}

// MARK: - Map Annotations

final class WaypointAnnotation: NSObject, MKAnnotation {
    let waypointID: UUID
    let coordinate: CLLocationCoordinate2D
    let title: String?
    let order: Int

    init(waypointID: UUID, coordinate: CLLocationCoordinate2D, order: Int) {
        self.waypointID = waypointID
        self.coordinate = coordinate
        self.order = order
        self.title = "Điểm \(order)"
        super.init()
    }
}

final class LeadInStartAnnotation: NSObject, MKAnnotation {
    let coordinate: CLLocationCoordinate2D
    let title: String?

    init(coordinate: CLLocationCoordinate2D) {
        self.coordinate = coordinate
        self.title = "Xuất phát"
        super.init()
    }
}

final class MovingVehicleAnnotation: NSObject, MKAnnotation {
    @objc dynamic var coordinate: CLLocationCoordinate2D
    @objc dynamic var course: Double
    let title: String?

    init(coordinate: CLLocationCoordinate2D, course: Double) {
        self.coordinate = coordinate
        self.course = course
        self.title = "Vị trí hiện tại"
        super.init()
    }
}

final class PreviewPinAnnotation: NSObject, MKAnnotation {
    @objc dynamic var coordinate: CLLocationCoordinate2D
    let title: String?

    init(coordinate: CLLocationCoordinate2D, title: String? = "Vị trí xem trước") {
        self.coordinate = coordinate
        self.title = title
        super.init()
    }
}

// MARK: - Rotating Navigation Arrow Annotation View

final class VehicleArrowAnnotationView: MKAnnotationView {
    private let containerView = UIView(frame: CGRect(x: 0, y: 0, width: 28, height: 28))
    private let arrowImageView = UIImageView(frame: CGRect(x: 5, y: 5, width: 18, height: 18))

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        frame = CGRect(x: 0, y: 0, width: 28, height: 28)
        centerOffset = .zero
        canShowCallout = true

        containerView.backgroundColor = UIColor.systemGreen
        containerView.layer.cornerRadius = 14
        containerView.layer.borderWidth = 2.5
        containerView.layer.borderColor = UIColor.white.cgColor
        containerView.layer.shadowColor = UIColor.black.cgColor
        containerView.layer.shadowOpacity = 0.28
        containerView.layer.shadowRadius = 3
        containerView.layer.shadowOffset = CGSize(width: 0, height: 1.5)

        arrowImageView.image = UIImage(systemName: "location.north.fill")
        arrowImageView.tintColor = .white
        arrowImageView.contentMode = .scaleAspectFit
        containerView.addSubview(arrowImageView)
        addSubview(containerView)
    }

    @available(*, unavailable)
    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateCourse(_ degrees: Double) {
        let radians = CGFloat(degrees * .pi / 180.0)
        UIView.animate(withDuration: 0.35) {
            self.arrowImageView.transform = CGAffineTransform(rotationAngle: radians)
        }
    }
}

// MARK: - SwiftUI MKMapView Wrapper

struct MapCenterRequest: Equatable {
    let id = UUID()
    let coordinate: CLLocationCoordinate2D

    static func == (lhs: MapCenterRequest, rhs: MapCenterRequest) -> Bool {
        lhs.id == rhs.id
    }
}

struct NavixMapView: UIViewRepresentable {
    @Binding var tappedCoordinate: EquatableCoordinate?
    @Binding var centerRequest: MapCenterRequest?
    @Binding var userLocationTrigger: Int

    var isRouteMode: Bool
    var waypoints: [RouteWaypoint]
    var leadInStartCoordinate: CLLocationCoordinate2D?
    var segments: [RouteSegment]
    var routeRevision: UUID
    var currentSimulatedCoord: CLLocationCoordinate2D?
    var currentCourse: Double
    var isFollowingVehicle: Bool
    var previewCoord: CLLocationCoordinate2D?
    var onSelectWaypoint: (UUID) -> Void
    var onUserPannedMap: () -> Void
    var onRegionChanged: (MKCoordinateRegion) -> Void

    func makeUIView(context: Context) -> MKMapView {
        let mapView = MKMapView()
        mapView.delegate = context.coordinator
        mapView.showsUserLocation = true
        mapView.layer.cornerRadius = 15
        mapView.layer.masksToBounds = true

        if let initialCoord = LocationSimulationManager.effectiveCurrentCoordinate {
            let region = MKCoordinateRegion(center: initialCoord, latitudinalMeters: 600, longitudinalMeters: 600)
            mapView.setRegion(region, animated: false)
            context.coordinator.hasInitiallyCentered = true
        } else {
            // Vietnam WGS-84 overview when GPS cache/permission isn't available yet
            let vnRegion = MKCoordinateRegion(
                center: DeviceLocationManager.vietnamFallbackCoordinate,
                latitudinalMeters: 900_000,
                longitudinalMeters: 900_000
            )
            mapView.setRegion(vnRegion, animated: false)
        }

        let tapRecognizer = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tapRecognizer.cancelsTouchesInView = false
        mapView.addGestureRecognizer(tapRecognizer)
        return mapView
    }

    func updateUIView(_ mapView: MKMapView, context: Context) {
        context.coordinator.parent = self

        // 1. User Location Button Trigger
        if userLocationTrigger != context.coordinator.lastUserLocationTrigger {
            context.coordinator.lastUserLocationTrigger = userLocationTrigger
            if let simCoord = LocationSimulationManager.currentSimulatedCoordinate,
               LocationSimulationManager.isValidCoordinate(simCoord) {
                setRegionProgrammatically(
                    mapView,
                    region: MKCoordinateRegion(center: simCoord, latitudinalMeters: 600, longitudinalMeters: 600),
                    coordinator: context.coordinator,
                    animated: true
                )
            } else if let userLoc = mapView.userLocation.location?.coordinate,
                      LocationSimulationManager.isValidCoordinate(userLoc) {
                setRegionProgrammatically(
                    mapView,
                    region: MKCoordinateRegion(center: userLoc, latitudinalMeters: 600, longitudinalMeters: 600),
                    coordinator: context.coordinator,
                    animated: true
                )
            } else if let devLoc = DeviceLocationManager.shared.latestValidCoordinate {
                setRegionProgrammatically(
                    mapView,
                    region: MKCoordinateRegion(center: devLoc, latitudinalMeters: 600, longitudinalMeters: 600),
                    coordinator: context.coordinator,
                    animated: true
                )
            }
        }

        // 2. Programmatic Center (search / bookmark / restore)
        if let req = centerRequest, context.coordinator.lastCenterRequestID != req.id {
            context.coordinator.lastCenterRequestID = req.id
            setRegionProgrammatically(
                mapView,
                region: MKCoordinateRegion(center: req.coordinate, latitudinalMeters: 800, longitudinalMeters: 800),
                coordinator: context.coordinator,
                animated: true
            )
        }

        // 3. Overlays & Waypoint Markers: redraw cleanly whenever routeRevision changes
        if context.coordinator.lastRouteRevision != routeRevision ||
           context.coordinator.lastShowRouteMarkers != (isRouteMode || !waypoints.isEmpty) {
            context.coordinator.lastRouteRevision = routeRevision
            context.coordinator.lastShowRouteMarkers = (isRouteMode || !waypoints.isEmpty)

            mapView.removeOverlays(mapView.overlays)
            for seg in segments where seg.roadCoordinates.count >= 2 {
                let coords = seg.roadCoordinates
                switch seg.kind {
                case .leadIn:
                    mapView.addOverlay(LeadInPolyline(coordinates: coords, count: coords.count))
                case .main:
                    mapView.addOverlay(MainRoutePolyline(coordinates: coords, count: coords.count))
                case .loopReturn:
                    mapView.addOverlay(LoopReturnPolyline(coordinates: coords, count: coords.count))
                }
            }

            let oldWaypoints = mapView.annotations.compactMap { $0 as? WaypointAnnotation }
            mapView.removeAnnotations(oldWaypoints)
            let oldStarts = mapView.annotations.compactMap { $0 as? LeadInStartAnnotation }
            mapView.removeAnnotations(oldStarts)

            if isRouteMode || !waypoints.isEmpty {
                if let start = leadInStartCoordinate, !waypoints.isEmpty {
                    mapView.addAnnotation(LeadInStartAnnotation(coordinate: start))
                }
                let wpAnnotations = waypoints.map {
                    WaypointAnnotation(waypointID: $0.id, coordinate: $0.coordinate, order: $0.order)
                }
                mapView.addAnnotations(wpAnnotations)
            }
        }

        // 4. Moving Vehicle Marker + Auto-Follow Camera
        let existingVehicle = mapView.annotations.first { $0 is MovingVehicleAnnotation } as? MovingVehicleAnnotation
        if let simCoord = currentSimulatedCoord, LocationSimulationManager.isValidCoordinate(simCoord) {
            let coordChanged = context.coordinator.lastVehicleCoord == nil ||
                context.coordinator.lastVehicleCoord!.latitude != simCoord.latitude ||
                context.coordinator.lastVehicleCoord!.longitude != simCoord.longitude
            let courseChanged = abs(context.coordinator.lastVehicleCourse - currentCourse) >= 1.0

            if coordChanged || courseChanged {
                context.coordinator.lastVehicleCoord = simCoord
                context.coordinator.lastVehicleCourse = currentCourse

                if let existing = existingVehicle {
                    UIView.animate(withDuration: 0.45) {
                        existing.coordinate = simCoord
                        existing.course = currentCourse
                    }
                    if let arrowView = mapView.view(for: existing) as? VehicleArrowAnnotationView {
                        arrowView.updateCourse(currentCourse)
                    }
                } else {
                    let ann = MovingVehicleAnnotation(coordinate: simCoord, course: currentCourse)
                    mapView.addAnnotation(ann)
                }

                if isFollowingVehicle && coordChanged {
                    let currentSpan = mapView.region.span
                    let safeSpan = (currentSpan.latitudeDelta > 0 && currentSpan.latitudeDelta < 1.0)
                        ? currentSpan
                        : MKCoordinateSpan(latitudeDelta: 0.006, longitudeDelta: 0.006)
                    setRegionProgrammatically(
                        mapView,
                        region: MKCoordinateRegion(center: simCoord, span: safeSpan),
                        coordinator: context.coordinator,
                        animated: true
                    )
                }
            }
        } else if let existing = existingVehicle {
            context.coordinator.lastVehicleCoord = nil
            mapView.removeAnnotation(existing)
        }

        // 5. Preview Pin Marker
        let existingPreview = mapView.annotations.first { $0 is PreviewPinAnnotation } as? PreviewPinAnnotation
        if let pCoord = previewCoord {
            if let existing = existingPreview {
                UIView.animate(withDuration: 0.2) {
                    existing.coordinate = pCoord
                }
            } else {
                mapView.addAnnotation(PreviewPinAnnotation(coordinate: pCoord))
            }
        } else if let existing = existingPreview {
            mapView.removeAnnotation(existing)
        }
    }

    private func setRegionProgrammatically(
        _ mapView: MKMapView,
        region: MKCoordinateRegion,
        coordinator: Coordinator,
        animated: Bool
    ) {
        coordinator.programmaticChangeGeneration &+= 1
        let gen = coordinator.programmaticChangeGeneration
        coordinator.isProgrammaticRegionChange = true
        mapView.setRegion(region, animated: animated)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            if coordinator.programmaticChangeGeneration == gen {
                coordinator.isProgrammaticRegionChange = false
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var parent: NavixMapView
        var lastRouteRevision: UUID?
        var lastShowRouteMarkers: Bool = false
        var lastVehicleCoord: CLLocationCoordinate2D? = nil
        var lastVehicleCourse: Double = 0.0
        var lastCenterRequestID: UUID? = nil
        var lastUserLocationTrigger: Int = 0
        var hasInitiallyCentered: Bool = false
        var isProgrammaticRegionChange: Bool = false
        var programmaticChangeGeneration: UInt64 = 0

        init(_ parent: NavixMapView) {
            self.parent = parent
        }

        func mapView(_ mapView: MKMapView, didUpdate userLocation: MKUserLocation) {
            guard let loc = userLocation.location,
                  LocationSimulationManager.isValidCoordinate(loc.coordinate) else { return }
            if !hasInitiallyCentered {
                hasInitiallyCentered = true
                programmaticChangeGeneration &+= 1
                let gen = programmaticChangeGeneration
                isProgrammaticRegionChange = true
                let region = MKCoordinateRegion(center: loc.coordinate, latitudinalMeters: 600, longitudinalMeters: 600)
                mapView.setRegion(region, animated: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    if self.programmaticChangeGeneration == gen {
                        self.isProgrammaticRegionChange = false
                    }
                }
            }
        }

        func mapView(_ mapView: MKMapView, regionWillChangeAnimated animated: Bool) {
            guard !isProgrammaticRegionChange else { return }
            let mapRecognizers = mapView.gestureRecognizers ?? []
            let subviewRecognizers = mapView.subviews.flatMap { $0.gestureRecognizers ?? [] }
            let isUserInteraction = (mapRecognizers + subviewRecognizers).contains {
                $0.state == .began || $0.state == .changed
            }
            if isUserInteraction && parent.isFollowingVehicle {
                DispatchQueue.main.async {
                    self.parent.onUserPannedMap()
                }
            }
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            let region = mapView.region
            DispatchQueue.main.async {
                self.parent.onRegionChanged(region)
            }
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let mapView = gesture.view as? MKMapView else { return }
            let touchPoint = gesture.location(in: mapView)

            // Ignore tap if user directly tapped an annotation pin (handled by didSelect)
            let hitViews = mapView.annotations.compactMap { mapView.view(for: $0) }
            for av in hitViews {
                let ptInAnnotation = gesture.location(in: av)
                if av.bounds.insetBy(dx: -8, dy: -8).contains(ptInAnnotation) {
                    return
                }
            }

            let coordinate = mapView.convert(touchPoint, toCoordinateFrom: mapView)
            guard LocationSimulationManager.isValidCoordinate(coordinate) else { return }
            parent.tappedCoordinate = EquatableCoordinate(coordinate: coordinate)
        }

        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            if let wp = view.annotation as? WaypointAnnotation {
                mapView.deselectAnnotation(wp, animated: false)
                parent.onSelectWaypoint(wp.waypointID)
            }
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let lead = overlay as? LeadInPolyline {
                let renderer = MKPolylineRenderer(polyline: lead)
                renderer.strokeColor = UIColor.systemOrange.withAlphaComponent(0.92)
                renderer.lineWidth = 2.8
                renderer.lineDashPattern = [6, 5]
                renderer.lineCap = .round
                renderer.lineJoin = .round
                return renderer
            }
            if let ret = overlay as? LoopReturnPolyline {
                let renderer = MKPolylineRenderer(polyline: ret)
                renderer.strokeColor = UIColor.systemTeal.withAlphaComponent(0.9)
                renderer.lineWidth = 3.2
                renderer.lineDashPattern = [8, 5]
                renderer.lineCap = .round
                renderer.lineJoin = .round
                return renderer
            }
            if let polyline = overlay as? MKPolyline {
                let renderer = MKPolylineRenderer(polyline: polyline)
                renderer.strokeColor = UIColor.systemBlue
                renderer.lineWidth = 4.5
                renderer.lineCap = .round
                renderer.lineJoin = .round
                return renderer
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if annotation is MKUserLocation { return nil }

            if let wp = annotation as? WaypointAnnotation {
                let identifier = "NavixWaypointMarker"
                let marker = (mapView.dequeueReusableAnnotationView(withIdentifier: identifier) as? MKMarkerAnnotationView)
                    ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: identifier)
                marker.annotation = annotation
                marker.canShowCallout = false
                marker.markerTintColor = UIColor.systemBlue
                marker.glyphText = "\(wp.order)"
                return marker
            }

            if annotation is LeadInStartAnnotation {
                let identifier = "NavixLeadInStartMarker"
                let marker = (mapView.dequeueReusableAnnotationView(withIdentifier: identifier) as? MKMarkerAnnotationView)
                    ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: identifier)
                marker.annotation = annotation
                marker.canShowCallout = true
                marker.markerTintColor = UIColor.systemOrange
                marker.glyphImage = UIImage(systemName: "figure.walk")
                return marker
            }

            if let vehicle = annotation as? MovingVehicleAnnotation {
                let identifier = "NavixMovingVehicle"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: identifier) as? VehicleArrowAnnotationView)
                    ?? VehicleArrowAnnotationView(annotation: annotation, reuseIdentifier: identifier)
                view.annotation = annotation
                view.updateCourse(vehicle.course)
                return view
            }

            if annotation is PreviewPinAnnotation {
                let identifier = "NavixPreviewPin"
                let marker = (mapView.dequeueReusableAnnotationView(withIdentifier: identifier) as? MKMarkerAnnotationView)
                    ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: identifier)
                marker.annotation = annotation
                marker.canShowCallout = true
                marker.markerTintColor = UIColor.systemOrange
                marker.glyphImage = UIImage(systemName: "mappin.and.ellipse")
                return marker
            }

            return nil
        }
    }
}
