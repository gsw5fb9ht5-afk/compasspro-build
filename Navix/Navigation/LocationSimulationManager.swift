//
//  LocationSimulationManager.swift
//  Navix
//

import Foundation
import CoreLocation
import Network

/// Builds realistic CLLocation samples with natural accuracy jitter, altitude,
/// and valid iOS 14+ courseAccuracy / speedAccuracy metadata.
final class RealismProfile {
    private static var lastHAcc: Double = Double.random(in: 5.2...9.8)
    private static var lastVAcc: Double = Double.random(in: 6.0...12.0)

    static func nextHorizontalAccuracy() -> Double {
        let delta = Double.random(in: -0.9...0.9)
        lastHAcc = max(4.8, min(13.5, lastHAcc + delta))
        return lastHAcc
    }

    static func nextVerticalAccuracy() -> Double {
        let delta = Double.random(in: -1.1...1.1)
        lastVAcc = max(5.5, min(15.0, lastVAcc + delta))
        return lastVAcc
    }

    static func realisticAltitude(requested: Double, fallbackDeviceAltitude: Double?) -> Double {
        let base: Double
        if abs(requested) > 0.05 {
            base = requested
        } else if let devAlt = fallbackDeviceAltitude, devAlt.isFinite, abs(devAlt) > 0.5 {
            base = devAlt
        } else {
            base = 15.0
        }
        return base + Double.random(in: -0.35...0.35)
    }

    static func buildLocation(
        coordinate: CLLocationCoordinate2D,
        requestedAltitude: Double,
        fallbackDeviceAltitude: Double?,
        course: Double,
        speed: Double,
        isMoving: Bool
    ) -> CLLocation {
        let hAcc = nextHorizontalAccuracy()
        let vAcc = nextVerticalAccuracy()
        let alt = realisticAltitude(requested: requestedAltitude, fallbackDeviceAltitude: fallbackDeviceAltitude)

        let outCourse: Double
        let outCourseAcc: Double
        let outSpeed: Double
        let outSpeedAcc: Double

        if isMoving && speed > 0.05 {
            outSpeed = speed
            outSpeedAcc = Double.random(in: 0.35...1.05)
            if course >= 0.0 && course.isFinite {
                outCourse = course.truncatingRemainder(dividingBy: 360.0)
                outCourseAcc = Double.random(in: 4.5...11.5)
            } else {
                outCourse = -1.0
                outCourseAcc = -1.0
            }
        } else {
            outSpeed = 0.0
            outSpeedAcc = -1.0
            outCourse = -1.0
            outCourseAcc = -1.0
        }

        return CLLocation(
            coordinate: coordinate,
            altitude: alt,
            horizontalAccuracy: hAcc,
            verticalAccuracy: vAcc,
            course: outCourse,
            courseAccuracy: outCourseAcc,
            speed: outSpeed,
            speedAccuracy: outSpeedAcc,
            timestamp: Date()
        )
    }
}

/// Thread-safe coordinator for Apple's private CLSimulationManager (iOS 16+ TrollStore).
/// Tracks simulated coordinate, manages single-point micro-drift, and orchestrates
/// clean GNSS hardware recovery when stopping simulation.
final class LocationSimulationManager {
    private static let simManager = CLSimulationManager()
    private static let serialQueue = DispatchQueue(label: "com.navix.location.queue", qos: .userInteractive)
    private static let stateLock = NSLock()

    private static var _isSimulatingActive = false
    private static var _currentSimulatedCoordinate: CLLocationCoordinate2D? = nil
    private static var _currentSimulatedAltitude: Double = 0.0
    private static var _actionGeneration: UInt64 = 0

    // Single-point micro-drift state
    private static var singleDriftTimer: DispatchSourceTimer?
    private static var singleBaseCoordinate: CLLocationCoordinate2D?
    private static var singleRequestedAltitude: Double = 0.0
    private static var singleDriftLatOffset: Double = 0.0
    private static var singleDriftLonOffset: Double = 0.0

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

    static func distanceMeters(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D) -> Double {
        CLLocation(latitude: a.latitude, longitude: a.longitude)
            .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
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

    private static func configureSimManagerIfNeeded() {
        simManager.locationRepeatBehavior = 1
        simManager.locationInterval = 1.0
    }

    /// Starts or resets simulation to a single pinned WGS-84 location with natural micro-drift.
    static func startSingleLocation(_ location: CLLocation, enableDrift: Bool = true) {
        let fallbackAlt = DeviceLocationManager.shared.latestAltitude
        let realistic = RealismProfile.buildLocation(
            coordinate: location.coordinate,
            requestedAltitude: location.altitude,
            fallbackDeviceAltitude: fallbackAlt,
            course: -1.0,
            speed: 0.0,
            isMoving: false
        )

        stateLock.lock()
        let wasAlreadySimulating = _isSimulatingActive
        _actionGeneration &+= 1
        let gen = _actionGeneration
        _isSimulatingActive = true
        _currentSimulatedCoordinate = location.coordinate
        _currentSimulatedAltitude = location.altitude
        singleBaseCoordinate = location.coordinate
        singleRequestedAltitude = location.altitude
        singleDriftLatOffset = 0.0
        singleDriftLonOffset = 0.0
        stateLock.unlock()

        DeviceLocationManager.shared.markSimulationStarted(wasAlreadySimulating: wasAlreadySimulating)

        serialQueue.async {
            stateLock.lock()
            let stillValid = (_actionGeneration == gen)
            stateLock.unlock()
            guard stillValid else { return }

            configureSimManagerIfNeeded()
            simManager.stopLocationSimulation()
            simManager.clearSimulatedLocations()
            simManager.appendSimulatedLocation(realistic)
            simManager.flush()
            simManager.startLocationSimulation()
            postTimezoneUpdate()

            if enableDrift {
                startSingleDriftTimer(generation: gen)
            } else {
                stopSingleDriftTimer()
            }
        }
    }

    private static func startSingleDriftTimer(generation: UInt64) {
        stopSingleDriftTimer()
        let timer = DispatchSource.makeTimerSource(queue: serialQueue)
        timer.schedule(deadline: .now() + 2.2, repeating: 2.2)
        timer.setEventHandler {
            stateLock.lock()
            let valid = (_actionGeneration == generation && _isSimulatingActive)
            guard valid, let base = singleBaseCoordinate else {
                stateLock.unlock()
                stopSingleDriftTimer()
                return
            }
            let radiusMeters = Double.random(in: 0.7...2.0)
            let angle = Double.random(in: 0.0...(2.0 * .pi))
            let metersPerDegLat = 111_320.0
            let metersPerDegLon = 111_320.0 * max(0.1, cos(base.latitude * .pi / 180.0))
            let targetDLat = (radiusMeters * cos(angle)) / metersPerDegLat
            let targetDLon = (radiusMeters * sin(angle)) / metersPerDegLon
            singleDriftLatOffset = (singleDriftLatOffset * 0.55) + (targetDLat * 0.45)
            singleDriftLonOffset = (singleDriftLonOffset * 0.55) + (targetDLon * 0.45)

            let drifted = CLLocationCoordinate2D(
                latitude: base.latitude + singleDriftLatOffset,
                longitude: base.longitude + singleDriftLonOffset
            )
            let reqAlt = singleRequestedAltitude
            stateLock.unlock()

            let loc = RealismProfile.buildLocation(
                coordinate: drifted,
                requestedAltitude: reqAlt,
                fallbackDeviceAltitude: DeviceLocationManager.shared.latestAltitude,
                course: -1.0,
                speed: 0.0,
                isMoving: false
            )
            simManager.clearSimulatedLocations()
            simManager.appendSimulatedLocation(loc)
            simManager.flush()
        }
        singleDriftTimer = timer
        timer.resume()
    }

    private static func stopSingleDriftTimer() {
        singleDriftTimer?.cancel()
        singleDriftTimer = nil
    }

    /// Streams an updated WGS-84 location smoothly during route movement without tearing down the daemon.
    static func updateRouteLocation(_ location: CLLocation) {
        let realistic = RealismProfile.buildLocation(
            coordinate: location.coordinate,
            requestedAltitude: location.altitude,
            fallbackDeviceAltitude: DeviceLocationManager.shared.latestAltitude,
            course: location.course,
            speed: location.speed,
            isMoving: location.speed > 0.1
        )

        stateLock.lock()
        _actionGeneration &+= 1
        let gen = _actionGeneration
        let wasActive = _isSimulatingActive
        _isSimulatingActive = true
        _currentSimulatedCoordinate = location.coordinate
        _currentSimulatedAltitude = location.altitude
        singleBaseCoordinate = nil
        stateLock.unlock()

        if !wasActive {
            DeviceLocationManager.shared.markSimulationStarted(wasAlreadySimulating: false)
        }

        serialQueue.async {
            stopSingleDriftTimer()
            stateLock.lock()
            let stillValid = (_actionGeneration == gen)
            stateLock.unlock()
            guard stillValid else { return }

            if !wasActive {
                configureSimManagerIfNeeded()
                simManager.stopLocationSimulation()
                simManager.clearSimulatedLocations()
                simManager.appendSimulatedLocation(realistic)
                simManager.flush()
                simManager.startLocationSimulation()
            } else {
                simManager.clearSimulatedLocations()
                simManager.appendSimulatedLocation(realistic)
                simManager.flush()
            }
        }
    }

    /// Stops simulation cleanly (clear -> flush -> stop) and kicks hardware GNSS
    /// to recover real GPS as fast as locationd allows.
    static func stopSimulation() {
        stateLock.lock()
        _actionGeneration &+= 1
        let stopGen = _actionGeneration
        let lastSim = _currentSimulatedCoordinate
        _isSimulatingActive = false
        _currentSimulatedCoordinate = nil
        singleBaseCoordinate = nil
        stateLock.unlock()

        for delay in [0.0, 0.2, 0.5, 1.0] {
            serialQueue.asyncAfter(deadline: .now() + delay) {
                stopSingleDriftTimer()
                stateLock.lock()
                let shouldRun = (_actionGeneration == stopGen)
                stateLock.unlock()
                guard shouldRun else { return }

                simManager.clearSimulatedLocations()
                simManager.flush()
                simManager.stopLocationSimulation()
                if delay == 0.0 {
                    postTimezoneUpdate()
                }
            }
        }

        DispatchQueue.main.async {
            DeviceLocationManager.shared.triggerHardwareRecoveryBurst(fromSimulatedCoord: lastSim)
        }
    }
}

// MARK: - Device Hardware / Cached Location Provider + Recovery & Wi-Fi Monitor

final class DeviceLocationManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = DeviceLocationManager()
    let manager = CLLocationManager()

    @Published var currentLocation: CLLocationCoordinate2D? = nil
    @Published var isRecoveringRealGPS: Bool = false
    @Published var recoveryMessage: String? = nil
    @Published var isUsingWifi: Bool = false

    private(set) var latestAltitude: Double? = nil
    private var preFakeRealCoordinate: CLLocationCoordinate2D? = nil
    private var recoveryOriginSimCoord: CLLocationCoordinate2D? = nil
    private var recoveryStartedAt: Date? = nil
    private var recoveryTimeoutWork: DispatchWorkItem? = nil
    private var stableRealSamplesCount: Int = 0
    private var lastRecoverySample: CLLocation? = nil

    private let pathMonitor = NWPathMonitor()
    private let pathQueue = DispatchQueue(label: "com.navix.network.monitor", qos: .utility)

    func isFarFromReal(_ coord: CLLocationCoordinate2D?) -> Bool {
        guard let target = coord, LocationSimulationManager.isValidCoordinate(target) else { return false }
        guard let origin = preFakeRealCoordinate ?? (LocationSimulationManager.isSimulatingActive ? nil : latestValidCoordinate) else {
            return false
        }
        return LocationSimulationManager.distanceMeters(from: origin, to: target) > 5_000.0
    }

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
            if loc.verticalAccuracy >= 0 && abs(loc.altitude) > 0.5 {
                latestAltitude = loc.altitude
            }
        }
        startNetworkMonitor()
    }

    private func startNetworkMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let wifi = path.status == .satisfied && path.usesInterfaceType(.wifi)
            DispatchQueue.main.async {
                self?.isUsingWifi = wifi
            }
        }
        pathMonitor.start(queue: pathQueue)
    }

    func markSimulationStarted(wasAlreadySimulating: Bool) {
        recoveryTimeoutWork?.cancel()
        recoveryTimeoutWork = nil
        DispatchQueue.main.async {
            if self.isRecoveringRealGPS {
                self.isRecoveringRealGPS = false
                self.recoveryMessage = nil
            }
            if !wasAlreadySimulating, let real = self.latestValidCoordinate {
                self.preFakeRealCoordinate = real
            }
        }
    }

    func requestAndStart() {
        let status = manager.authorizationStatus
        if status == .notDetermined {
            manager.requestWhenInUseAuthorization()
        } else if status == .authorizedWhenInUse || status == .authorizedAlways {
            if let loc = manager.location, LocationSimulationManager.isValidCoordinate(loc.coordinate) {
                currentLocation = loc.coordinate
                if loc.verticalAccuracy >= 0 && abs(loc.altitude) > 0.5 {
                    latestAltitude = loc.altitude
                }
            }
            manager.startUpdatingLocation()
        }
    }

    func triggerHardwareRecoveryBurst(fromSimulatedCoord simCoord: CLLocationCoordinate2D?) {
        recoveryTimeoutWork?.cancel()
        recoveryOriginSimCoord = simCoord
        recoveryStartedAt = Date()
        stableRealSamplesCount = 0
        lastRecoverySample = nil
        isRecoveringRealGPS = true

        if let sim = simCoord, let pre = preFakeRealCoordinate,
           LocationSimulationManager.distanceMeters(from: sim, to: pre) > 500 {
            let km = LocationSimulationManager.distanceMeters(from: sim, to: pre) / 1000.0
            recoveryMessage = String(format: "Đang thu hồi GPS thật (cách %.1f km) — chưa nên mở app khác...", km)
        } else {
            recoveryMessage = "Đang thu hồi GPS thật..."
        }

        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.distanceFilter = kCLDistanceFilterNone
        manager.stopUpdatingLocation()
        manager.startUpdatingLocation()
        if manager.authorizationStatus == .authorizedWhenInUse || manager.authorizationStatus == .authorizedAlways {
            manager.requestLocation()
        }

        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isRecoveringRealGPS else { return }
            self.finishRecovery(statusText: "Đã gửi lệnh trả GPS thật (kiểm tra chấm xanh trước khi mở app)")
        }
        recoveryTimeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 25.0, execute: work)
    }

    private func finishRecovery(statusText: String) {
        recoveryTimeoutWork?.cancel()
        recoveryTimeoutWork = nil
        isRecoveringRealGPS = false
        recoveryMessage = statusText
        manager.desiredAccuracy = kCLLocationAccuracyBest

        DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) { [weak self] in
            if self?.recoveryMessage == statusText {
                self?.recoveryMessage = nil
            }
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
        if !LocationSimulationManager.isSimulatingActive && loc.verticalAccuracy >= 0 && abs(loc.altitude) > 0.5 {
            latestAltitude = loc.altitude
        }
        if !LocationSimulationManager.isSimulatingActive && !isRecoveringRealGPS {
            preFakeRealCoordinate = loc.coordinate
        }

        if isRecoveringRealGPS {
            evaluateRecoverySample(loc)
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // Ignore transient CLError while GNSS re-acquires after stop.
    }

    private func evaluateRecoverySample(_ loc: CLLocation) {
        guard let startedAt = recoveryStartedAt else { return }
        let elapsed = Date().timeIntervalSince(startedAt)
        guard elapsed >= 0.8 else { return }

        if let simCoord = recoveryOriginSimCoord {
            let distFromFake = LocationSimulationManager.distanceMeters(from: loc.coordinate, to: simCoord)
            // If we jumped far (> 150m) from preFakeRealCoordinate, wait until locationd actually leaves simCoord
            if let pre = preFakeRealCoordinate,
               LocationSimulationManager.distanceMeters(from: simCoord, to: pre) > 150.0,
               distFromFake < 60.0 {
                return
            }
        }

        if let prev = lastRecoverySample {
            let step = loc.distance(from: prev)
            if step < 45.0 {
                stableRealSamplesCount += 1
            } else {
                stableRealSamplesCount = 0
            }
        } else {
            stableRealSamplesCount = 1
        }
        lastRecoverySample = loc

        if stableRealSamplesCount >= 2 || elapsed >= 4.0 {
            preFakeRealCoordinate = loc.coordinate
            let acc = max(1, Int(loc.horizontalAccuracy.rounded()))
            finishRecovery(statusText: "GPS thật đã ổn định (±\(acc)m)")
        }
    }
}

struct EquatableCoordinate: Equatable {
    var coordinate: CLLocationCoordinate2D

    static func == (lhs: EquatableCoordinate, rhs: EquatableCoordinate) -> Bool {
        lhs.coordinate.latitude == rhs.coordinate.latitude &&
        lhs.coordinate.longitude == rhs.coordinate.longitude
    }
}
