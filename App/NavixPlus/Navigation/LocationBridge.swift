//
//  LocationBridge.swift
//  Navix+
//

import Foundation
import CoreLocation

/// Routes simulated coordinates to selected per-app tweaks via RoothideIPCBridge
/// instead of system-wide CLSimulationManager.
@MainActor
final class LocationBridge {
    private static var _isSimulatingActive = false
    private static var _currentSimulatedCoordinate: CLLocationCoordinate2D? = nil
    private static var _currentSimulatedAltitude: Double = 0.0

    static var isSimulatingActive: Bool { _isSimulatingActive }
    static var currentSimulatedCoordinate: CLLocationCoordinate2D? { _currentSimulatedCoordinate }
    static var currentSimulatedAltitude: Double { _currentSimulatedAltitude }

    static var effectiveCurrentCoordinate: CLLocationCoordinate2D? {
        if let sim = _currentSimulatedCoordinate, isValidCoordinate(sim) {
            return sim
        }
        return DeviceLocationManager.shared.latestValidCoordinate
    }

    static func isValidCoordinate(_ coord: CLLocationCoordinate2D) -> Bool {
        coord.latitude.isFinite &&
        coord.longitude.isFinite &&
        !(coord.latitude == 0 && coord.longitude == 0) &&
        coord.latitude >= -90.0 && coord.latitude <= 90.0 &&
        coord.longitude >= -180.0 && coord.longitude <= 180.0
    }

    static func startSingleLocation(_ location: CLLocation) {
        _isSimulatingActive = true
        _currentSimulatedCoordinate = location.coordinate
        _currentSimulatedAltitude = location.altitude
        RoothideIPCBridge.shared.publishGlobalLocation(
            coordinate: location.coordinate,
            altitude: location.altitude,
            course: -1.0,
            speed: -1.0,
            forceHelperFlush: true
        )
    }

    static func updateRouteLocation(_ location: CLLocation) {
        _isSimulatingActive = true
        _currentSimulatedCoordinate = location.coordinate
        _currentSimulatedAltitude = location.altitude
        RoothideIPCBridge.shared.publishGlobalLocation(
            coordinate: location.coordinate,
            altitude: location.altitude,
            course: location.course,
            speed: location.speed,
            forceHelperFlush: false
        )
    }

    static func stopSimulation() {
        _isSimulatingActive = false
        _currentSimulatedCoordinate = nil
        RoothideIPCBridge.shared.stopGlobalSimulation()
    }
}

// MARK: - Hardware GPS Reader (For Navix+ Map Centering & Lead-In Origin Only)

final class DeviceLocationManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = DeviceLocationManager()
    let manager = CLLocationManager()
    @Published var currentLocation: CLLocationCoordinate2D? = nil

    static let vietnamFallbackCoordinate = CLLocationCoordinate2D(latitude: 16.0544, longitude: 108.2022)

    var latestValidCoordinate: CLLocationCoordinate2D? {
        if let loc = currentLocation,
           loc.latitude.isFinite, loc.longitude.isFinite,
           !(loc.latitude == 0 && loc.longitude == 0) {
            return loc
        }
        if let cached = manager.location?.coordinate,
           cached.latitude.isFinite, cached.longitude.isFinite,
           !(cached.latitude == 0 && cached.longitude == 0) {
            return cached
        }
        return nil
    }

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        if let loc = manager.location, !(loc.coordinate.latitude == 0 && loc.coordinate.longitude == 0) {
            currentLocation = loc.coordinate
        }
    }

    func requestAndStart() {
        let status = manager.authorizationStatus
        if status == .notDetermined {
            manager.requestWhenInUseAuthorization()
        } else if status == .authorizedWhenInUse || status == .authorizedAlways {
            if let loc = manager.location, !(loc.coordinate.latitude == 0 && loc.coordinate.longitude == 0) {
                currentLocation = loc.coordinate
            }
            manager.startUpdatingLocation()
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        if status == .authorizedWhenInUse || status == .authorizedAlways {
            if let loc = manager.location, !(loc.coordinate.latitude == 0 && loc.coordinate.longitude == 0) {
                currentLocation = loc.coordinate
            }
            manager.startUpdatingLocation()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last, !(loc.coordinate.latitude == 0 && loc.coordinate.longitude == 0) else { return }
        currentLocation = loc.coordinate
    }
}

struct EquatableCoordinate: Equatable {
    var coordinate: CLLocationCoordinate2D

    static func == (lhs: EquatableCoordinate, rhs: EquatableCoordinate) -> Bool {
        lhs.coordinate.latitude == rhs.coordinate.latitude &&
        lhs.coordinate.longitude == rhs.coordinate.longitude
    }
}
