//
//  LocationSimulationManager.swift
//  Navix
//

import Foundation
import CoreLocation

/// Thread-safe coordinator for Apple's private CLSimulationManager (iOS 16 TrollStore).
/// Tracks the latest simulated WGS-84 coordinate and cancels stale stop retries when a new simulation starts.
final class LocationSimulationManager {
    private static let simManager = CLSimulationManager()
    private static let serialQueue = DispatchQueue(label: "com.navix.location.queue", qos: .userInteractive)
    private static let stateLock = NSLock()

    private static var _isSimulatingActive = false
    private static var _currentSimulatedCoordinate: CLLocationCoordinate2D? = nil
    private static var _currentSimulatedAltitude: Double = 0.0
    private static var _actionGeneration: UInt64 = 0

    static var isSimulatingActive: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isSimulatingActive
    }

    static var currentSimulatedCoordinate: CLLocationCoordinate2D? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _currentSimulatedCoordinate
    }

    static var currentSimulatedAltitude: Double {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _currentSimulatedAltitude
    }

    /// Resolves the active starting point: simulated position if active, otherwise latest real hardware GPS.
    static var effectiveCurrentCoordinate: CLLocationCoordinate2D? {
        if let sim = currentSimulatedCoordinate, isValidCoordinate(sim) {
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

    static func postTimezoneUpdate() {
        CFNotificationCenterPostNotificationWithOptions(
            CFNotificationCenterGetDarwinNotifyCenter(),
            .init("AutomaticTimeZoneUpdateNeeded" as CFString),
            nil,
            nil,
            0
        )
    }

    /// Starts or resets simulation to a single pinned WGS-84 location.
    static func startSingleLocation(_ location: CLLocation) {
        stateLock.lock()
        _actionGeneration &+= 1
        let gen = _actionGeneration
        _isSimulatingActive = true
        _currentSimulatedCoordinate = location.coordinate
        _currentSimulatedAltitude = location.altitude
        stateLock.unlock()

        serialQueue.async {
            stateLock.lock()
            let stillValid = (_actionGeneration == gen)
            stateLock.unlock()
            guard stillValid else { return }

            simManager.stopLocationSimulation()
            simManager.clearSimulatedLocations()
            simManager.appendSimulatedLocation(location)
            simManager.flush()
            simManager.startLocationSimulation()
            postTimezoneUpdate()
        }
    }

    /// Streams an updated WGS-84 location smoothly during route movement without tearing down the daemon.
    static func updateRouteLocation(_ location: CLLocation) {
        stateLock.lock()
        _actionGeneration &+= 1
        let gen = _actionGeneration
        let wasActive = _isSimulatingActive
        _isSimulatingActive = true
        _currentSimulatedCoordinate = location.coordinate
        _currentSimulatedAltitude = location.altitude
        stateLock.unlock()

        serialQueue.async {
            stateLock.lock()
            let stillValid = (_actionGeneration == gen)
            stateLock.unlock()
            guard stillValid else { return }

            if !wasActive {
                simManager.stopLocationSimulation()
                simManager.clearSimulatedLocations()
                simManager.appendSimulatedLocation(location)
                simManager.flush()
                simManager.startLocationSimulation()
            } else {
                simManager.clearSimulatedLocations()
                simManager.appendSimulatedLocation(location)
                simManager.flush()
            }
        }
    }

    /// Stops simulation and releases hardware GPS with 3 retries, guarded by generation token
    /// so starting a new simulation within 0.35s is never cancelled by stale stop retries.
    static func stopSimulation() {
        stateLock.lock()
        _actionGeneration &+= 1
        let stopGen = _actionGeneration
        _isSimulatingActive = false
        _currentSimulatedCoordinate = nil
        stateLock.unlock()

        for delay in [0.0, 0.15, 0.35] {
            serialQueue.asyncAfter(deadline: .now() + delay) {
                stateLock.lock()
                let shouldRun = (_actionGeneration == stopGen)
                stateLock.unlock()
                guard shouldRun else { return }

                simManager.stopLocationSimulation()
                simManager.clearSimulatedLocations()
                simManager.flush()
                if delay == 0.0 {
                    postTimezoneUpdate()
                }
            }
        }
    }
}

// MARK: - Device Hardware / Cached Location Provider

final class DeviceLocationManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = DeviceLocationManager()
    let manager = CLLocationManager()
    @Published var currentLocation: CLLocationCoordinate2D? = nil

    /// Standard Vietnam reference region fallback only when GPS permission is denied or unavailable.
    static let vietnamFallbackCoordinate = CLLocationCoordinate2D(latitude: 16.0544, longitude: 108.2022)

    var latestValidCoordinate: CLLocationCoordinate2D? {
        if let loc = currentLocation, LocationSimulationManager.isValidCoordinate(loc) {
            return loc
        }
        if let cached = manager.location?.coordinate, LocationSimulationManager.isValidCoordinate(cached) {
            return cached
        }
        return nil
    }

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        if let loc = manager.location, LocationSimulationManager.isValidCoordinate(loc.coordinate) {
            currentLocation = loc.coordinate
        }
    }

    func requestAndStart() {
        let status = manager.authorizationStatus
        if status == .notDetermined {
            manager.requestWhenInUseAuthorization()
        } else if status == .authorizedWhenInUse || status == .authorizedAlways {
            if let loc = manager.location, LocationSimulationManager.isValidCoordinate(loc.coordinate) {
                currentLocation = loc.coordinate
            }
            manager.startUpdatingLocation()
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        if status == .authorizedWhenInUse || status == .authorizedAlways {
            if let loc = manager.location, LocationSimulationManager.isValidCoordinate(loc.coordinate) {
                currentLocation = loc.coordinate
            }
            manager.startUpdatingLocation()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last, LocationSimulationManager.isValidCoordinate(loc.coordinate) else { return }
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
