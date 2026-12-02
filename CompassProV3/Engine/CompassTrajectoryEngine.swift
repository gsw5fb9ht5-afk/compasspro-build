import CoreLocation
import Foundation

// MARK: - Control Modes, Presets & Loop Modes

public enum LocationControlMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case fixed
    case route
    case joystick

    public var id: String { rawValue }

    public var titleKey: String {
        switch self {
        case .fixed: return "mode.fixed"
        case .route: return "mode.route"
        case .joystick: return "mode.joystick"
        }
    }

    public var title: String { L10n.tr(titleKey) }

    public var systemImage: String {
        switch self {
        case .fixed: return "mappin.and.ellipse"
        case .route: return "point.topleft.down.curvedto.point.bottomright.up"
        case .joystick: return "gamecontroller"
        }
    }
}

public enum RouteTransportPreset: String, CaseIterable, Codable, Identifiable, Sendable {
    case walking
    case running
    case cycling
    case driving

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .walking: return L10n.tr("route.preset.walking")
        case .running: return L10n.tr("route.preset.running")
        case .cycling: return L10n.tr("route.preset.cycling")
        case .driving: return L10n.tr("route.preset.driving")
        }
    }

    public var systemImage: String {
        switch self {
        case .walking: return "figure.walk"
        case .running: return "figure.run"
        case .cycling: return "bicycle"
        case .driving: return "car.fill"
        }
    }

    public var defaultSpeedMps: Double {
        switch self {
        case .walking: return 1.4    // ~5 km/h
        case .running: return 3.0    // ~10.8 km/h
        case .cycling: return 5.5    // ~19.8 km/h
        case .driving: return 11.1   // ~40 km/h
        }
    }

    public var minSpeedMps: Double { 0.5 }
    public var maxSpeedMps: Double { 45.0 }

    public var maxAccelerationMps2: Double {
        switch self {
        case .walking: return 1.2
        case .running: return 2.2
        case .cycling: return 2.8
        case .driving: return 4.0
        }
    }

    public var maxDecelerationMps2: Double {
        switch self {
        case .walking: return 1.8
        case .running: return 3.0
        case .cycling: return 3.8
        case .driving: return 5.5
        }
    }

    public static func preset(forSpeedMps mps: Double) -> RouteTransportPreset {
        let kmh = mps * 3.6
        if kmh < 8.0 { return .walking }
        if kmh < 15.0 { return .running }
        if kmh < 28.0 { return .cycling }
        return .driving
    }
}

public enum RouteLoopMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case once
    case roundTrip
    case loop

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .once: return L10n.tr("route.loop.once")
        case .roundTrip: return L10n.tr("route.loop.round_trip")
        case .loop: return L10n.tr("route.loop.closed")
        }
    }

    public var systemImage: String {
        switch self {
        case .once: return "arrow.right.to.line"
        case .roundTrip: return "arrow.left.arrow.right"
        case .loop: return "repeat"
        }
    }
}

public enum RoutePhase: String, Equatable, Sendable {
    case leadIn
    case mainRoute
    case loopClosing
    case completed

    public var displayTitle: String {
        switch self {
        case .leadIn: return "Đang di chuyển tới Điểm 1"
        case .mainRoute: return "Đang chạy lộ trình chính"
        case .loopClosing: return "Đang nối vòng Cuối → Điểm 1"
        case .completed: return "Đã hoàn tất lộ trình"
        }
    }
}

// MARK: - Core Geometry Models

public struct RoutePoint: Codable, Equatable, Sendable, Hashable {
    public var latitude: Double
    public var longitude: Double
    public var altitude: Double

    public init(latitude: Double, longitude: Double, altitude: Double = 10.0) {
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
    }

    public init(coordinate: CLLocationCoordinate2D, altitude: Double = 10.0) {
        self.latitude = coordinate.latitude
        self.longitude = coordinate.longitude
        self.altitude = altitude
    }

    public var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

public struct SegmentSpeedRange: Equatable, Sendable {
    public let id: String
    public var startDistanceMeters: Double
    public var endDistanceMeters: Double
    public var speedMps: Double
    public var phase: RoutePhase

    public init(id: String = "", startDistanceMeters: Double, endDistanceMeters: Double, speedMps: Double, phase: RoutePhase) {
        self.id = id
        self.startDistanceMeters = startDistanceMeters
        self.endDistanceMeters = endDistanceMeters
        self.speedMps = speedMps
        self.phase = phase
    }
}

public struct TrajectoryProgress: Equatable, Sendable {
    public var currentLocation: TargetLocation
    public var traveledMeters: Double
    public var cumulativeTraveledMeters: Double
    public var totalDistanceMeters: Double
    public var cycleStartDistanceMeters: Double
    public var targetTotalDistanceMeters: Double?
    public var targetLaps: Int?
    public var progress: Double
    public var currentSpeedMps: Double
    public var bearingDegrees: Double
    public var lapCount: Int
    public var isPaused: Bool
    public var isBriefStopping: Bool
    public var isWaitingForStartLock: Bool
    public var isCompleted: Bool
    public var isReversing: Bool
    public var activePhase: RoutePhase

    public init(
        currentLocation: TargetLocation,
        traveledMeters: Double = 0,
        cumulativeTraveledMeters: Double = 0,
        totalDistanceMeters: Double = 0,
        cycleStartDistanceMeters: Double = 0,
        targetTotalDistanceMeters: Double? = nil,
        targetLaps: Int? = nil,
        progress: Double = 0,
        currentSpeedMps: Double = 0,
        bearingDegrees: Double = 0,
        lapCount: Int = 1,
        isPaused: Bool = false,
        isBriefStopping: Bool = false,
        isWaitingForStartLock: Bool = true,
        isCompleted: Bool = false,
        isReversing: Bool = false,
        activePhase: RoutePhase = .mainRoute
    ) {
        self.currentLocation = currentLocation
        self.traveledMeters = traveledMeters
        self.cumulativeTraveledMeters = cumulativeTraveledMeters
        self.totalDistanceMeters = totalDistanceMeters
        self.cycleStartDistanceMeters = cycleStartDistanceMeters
        self.targetTotalDistanceMeters = targetTotalDistanceMeters
        self.targetLaps = targetLaps
        self.progress = progress
        self.currentSpeedMps = currentSpeedMps
        self.bearingDegrees = bearingDegrees
        self.lapCount = lapCount
        self.isPaused = isPaused
        self.isBriefStopping = isBriefStopping
        self.isWaitingForStartLock = isWaitingForStartLock
        self.isCompleted = isCompleted
        self.isReversing = isReversing
        self.activePhase = activePhase
    }
}

public struct TrajectoryStep: Sendable {
    public let location: TargetLocation
    public let progress: TrajectoryProgress
    public let didTeleportLap: Bool

    public init(location: TargetLocation, progress: TrajectoryProgress, didTeleportLap: Bool = false) {
        self.location = location
        self.progress = progress
        self.didTeleportLap = didTeleportLap
    }
}

// MARK: - Geodesic Geometry Utilities

public enum RouteGeometry {
    public static let earthRadiusMeters: Double = 6_371_000.0
    public static let mpsToKnots: Double = 1.9438444924406

    public static func distanceMeters(
        lat1: Double, lon1: Double,
        lat2: Double, lon2: Double
    ) -> Double {
        let phi1 = lat1 * .pi / 180.0
        let phi2 = lat2 * .pi / 180.0
        let dPhi = (lat2 - lat1) * .pi / 180.0
        let dLambda = (lon2 - lon1) * .pi / 180.0
        let a = sin(dPhi * 0.5) * sin(dPhi * 0.5)
            + cos(phi1) * cos(phi2) * sin(dLambda * 0.5) * sin(dLambda * 0.5)
        let c = 2.0 * atan2(sqrt(a), sqrt(max(0.0, 1.0 - a)))
        return earthRadiusMeters * c
    }

    public static func distanceMeters(_ a: RoutePoint, _ b: RoutePoint) -> Double {
        distanceMeters(lat1: a.latitude, lon1: a.longitude, lat2: b.latitude, lon2: b.longitude)
    }

    public static func distanceMeters(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        distanceMeters(lat1: a.latitude, lon1: a.longitude, lat2: b.latitude, lon2: b.longitude)
    }

    public static func bearingDegrees(
        lat1: Double, lon1: Double,
        lat2: Double, lon2: Double
    ) -> Double {
        let phi1 = lat1 * .pi / 180.0
        let phi2 = lat2 * .pi / 180.0
        let dLambda = (lon2 - lon1) * .pi / 180.0
        let y = sin(dLambda) * cos(phi2)
        let x = cos(phi1) * sin(phi2) - sin(phi1) * cos(phi2) * cos(dLambda)
        guard abs(x) > 1e-12 || abs(y) > 1e-12 else { return 0.0 }
        let deg = atan2(y, x) * 180.0 / .pi
        return (deg + 360.0).truncatingRemainder(dividingBy: 360.0)
    }

    public static func bearingDegrees(_ a: RoutePoint, _ b: RoutePoint) -> Double {
        bearingDegrees(lat1: a.latitude, lon1: a.longitude, lat2: b.latitude, lon2: b.longitude)
    }

    public static func turnAngleDegrees(bearing1: Double, bearing2: Double) -> Double {
        var diff = abs(bearing2 - bearing1).truncatingRemainder(dividingBy: 360.0)
        if diff > 180.0 { diff = 360.0 - diff }
        return diff
    }

    public static func offset(
        latitude: Double,
        longitude: Double,
        meters: Double,
        bearingDegrees: Double
    ) -> (latitude: Double, longitude: Double) {
        guard meters.isFinite, abs(meters) > 1e-6 else {
            return (latitude, longitude)
        }
        let angularDist = meters / earthRadiusMeters
        let brng = bearingDegrees * .pi / 180.0
        let phi1 = latitude * .pi / 180.0
        let lambda1 = longitude * .pi / 180.0

        let sinPhi2 = sin(phi1) * cos(angularDist) + cos(phi1) * sin(angularDist) * cos(brng)
        let phi2 = asin(max(-1.0, min(1.0, sinPhi2)))
        let lambda2 = lambda1 + atan2(
            sin(brng) * sin(angularDist) * cos(phi1),
            cos(angularDist) - sin(phi1) * sin(phi2)
        )
        let outLat = phi2 * 180.0 / .pi
        let outLon = ((lambda2 * 180.0 / .pi + 540.0).truncatingRemainder(dividingBy: 360.0)) - 180.0
        return (outLat, outLon)
    }

    public static func totalDistance(of points: [RoutePoint]) -> Double {
        guard points.count >= 2 else { return 0 }
        var total = 0.0
        for i in 0..<(points.count - 1) {
            total += distanceMeters(points[i], points[i + 1])
        }
        return total
    }

    public static func buildCumulativeDistances(for points: [RoutePoint]) -> [Double] {
        guard !points.isEmpty else { return [] }
        var result: [Double] = [0.0]
        result.reserveCapacity(points.count)
        var acc = 0.0
        for i in 1..<points.count {
            acc += distanceMeters(points[i - 1], points[i])
            result.append(acc)
        }
        return result
    }

    public static func sample(
        along points: [RoutePoint],
        cumulativeDistances: [Double],
        atMeters distance: Double,
        reversing: Bool = false
    ) -> (point: RoutePoint, bearingDegrees: Double, segmentIndex: Int) {
        guard !points.isEmpty else {
            return (RoutePoint(latitude: 0, longitude: 0, altitude: 10), 0, 0)
        }
        guard points.count >= 2, cumulativeDistances.count == points.count else {
            return (points[0], 0, 0)
        }

        let total = cumulativeDistances.last ?? 0.0
        let clamped = max(0.0, min(total, distance))

        // Binary search for active segment
        var lo = 0
        var hi = points.count - 2
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if cumulativeDistances[mid] <= clamped {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        let segIdx = min(max(0, lo), points.count - 2)
        let d0 = cumulativeDistances[segIdx]
        let d1 = cumulativeDistances[segIdx + 1]
        let segLen = max(1e-6, d1 - d0)
        let t = max(0.0, min(1.0, (clamped - d0) / segLen))

        let p0 = points[segIdx]
        let p1 = points[segIdx + 1]
        let lat = p0.latitude + (p1.latitude - p0.latitude) * t
        let lon = p0.longitude + (p1.longitude - p0.longitude) * t
        let alt = p0.altitude + (p1.altitude - p0.altitude) * t
        var brng = bearingDegrees(p0, p1)
        if reversing {
            brng = (brng + 180.0).truncatingRemainder(dividingBy: 360.0)
        }
        return (RoutePoint(latitude: lat, longitude: lon, altitude: alt), brng, segIdx)
    }

    public static func formatDistance(_ meters: Double) -> String {
        if meters >= 1000.0 {
            return String(format: "%.2f km", meters / 1000.0)
        }
        return "\(Int(meters.rounded())) m"
    }

    public static func formatETA(seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0 giây" }
        let totalSecs = Int(seconds.rounded())
        let h = totalSecs / 3600
        let m = (totalSecs % 3600) / 60
        let s = totalSecs % 60
        if h > 0 { return "\(h)g \(m)p" }
        if m > 0 { return "\(m)p \(s)s" }
        return "\(s) giây"
    }
}

// MARK: - Thread-Safe Kinematic Trajectory Driver

/// Bộ điều khiển chuyển động dọc tuyến (được gọi trực tiếp trên background NMEA queue của `AccessoryLocationSession`).
/// Hỗ trợ:
/// - **Lead-in (Điểm hiện tại -> Điểm 1):** chỉ chạy ở Vòng 1 nếu `cycleStartDistanceMeters > 0`.
/// - **Closed-loop (Điểm cuối -> Điểm 1):** khi `loopMode == .loop` và polyline đã ghép sẵn chặng nối Cuối → 1,
///   vòng lặp tiếp theo quay về `cycleStartDistanceMeters` (trùng khít vị trí Điểm 1), `didTeleportLap` luôn là `false`!
/// - **Per-segment speeds**, giảm tốc khi vào cua, biến thiên tốc độ tự nhiên ±15%, và giữ khóa trước khi xuất phát.
public final class TrajectoryDriver: @unchecked Sendable {
    private let lock = NSLock()

    private let points: [RoutePoint]
    private let cumulativeDistances: [Double]
    private let totalPolylineMeters: Double
    private let cycleStartDistanceMeters: Double
    private let endOfMainDistanceMeters: Double
    private var segmentSpeedRanges: [SegmentSpeedRange]
    private let hasClosedLoopSegment: Bool

    private var preset: RouteTransportPreset
    private var loopMode: RouteLoopMode
    private var targetSpeedMps: Double
    private var usePerSegmentSpeeds: Bool
    private var realisticMotionEnabled: Bool
    private var briefStopsEnabled: Bool
    private var targetTotalDistanceMeters: Double?
    private var targetLaps: Int?

    // Dynamic kinematic state
    private var currentDistanceMeters: Double = 0.0
    private var cumulativeTraveledMeters: Double = 0.0
    private var currentSpeedMps: Double = 0.0
    private var speedVarianceFactor: Double = 1.0
    private var speedVariancePhase: Double = 0.0
    private var isReversing: Bool = false
    private var isPaused: Bool = false
    private var isCompleted: Bool = false
    private var isWaitingForStartLock: Bool
    private var lapCount: Int = 1
    private var elapsedMovingTime: TimeInterval = 0.0
    private var lastAdvanceTime: TimeInterval?

    // Brief stops state
    private var isBriefStopping: Bool = false
    private var briefStopEndsAt: TimeInterval = 0.0
    private var nextBriefStopAt: TimeInterval = 0.0
    private var pendingBriefStopInterval: TimeInterval = 45.0

    // Realism micro-fluctuations
    private var lateralOffsetMeters: Double = 0.0
    private var altitudeNoiseMeters: Double = 0.0

    public init(
        points: [RoutePoint],
        cycleStartDistanceMeters: Double = 0.0,
        endOfMainDistanceMeters: Double? = nil,
        segmentSpeedRanges: [SegmentSpeedRange] = [],
        hasClosedLoopSegment: Bool = false,
        preset: RouteTransportPreset = .driving,
        loopMode: RouteLoopMode = .once,
        targetSpeedMps: Double,
        usePerSegmentSpeeds: Bool = true,
        realisticMotionEnabled: Bool = true,
        briefStopsEnabled: Bool = false,
        targetTotalDistanceMeters: Double? = nil,
        targetLaps: Int? = nil,
        waitForCoreLocationLock: Bool = true,
        initialDistanceMeters: Double = 0.0,
        initialLapCount: Int = 1,
        initialSpeedMps: Double = 0.0,
        initiallyPaused: Bool = false
    ) {
        let sanitized = points.isEmpty ? [RoutePoint(latitude: 21.0285, longitude: 105.8542)] : points
        let distances = RouteGeometry.buildCumulativeDistances(for: sanitized)
        let total = distances.last ?? 0.0

        self.points = sanitized
        self.cumulativeDistances = distances
        self.totalPolylineMeters = total
        self.cycleStartDistanceMeters = max(0.0, min(total, cycleStartDistanceMeters))
        let resolvedMainEnd = endOfMainDistanceMeters ?? total
        self.endOfMainDistanceMeters = max(self.cycleStartDistanceMeters, min(total, resolvedMainEnd))
        self.segmentSpeedRanges = segmentSpeedRanges
        self.hasClosedLoopSegment = hasClosedLoopSegment

        self.preset = preset
        self.loopMode = loopMode
        self.targetSpeedMps = max(0.3, min(preset.maxSpeedMps, targetSpeedMps))
        self.usePerSegmentSpeeds = usePerSegmentSpeeds
        self.realisticMotionEnabled = realisticMotionEnabled
        self.briefStopsEnabled = briefStopsEnabled
        self.targetTotalDistanceMeters = targetTotalDistanceMeters
        self.targetLaps = targetLaps
        self.isWaitingForStartLock = waitForCoreLocationLock
        self.currentDistanceMeters = max(0.0, min(total, initialDistanceMeters))
        self.lapCount = max(1, initialLapCount)
        self.currentSpeedMps = max(0.0, initialSpeedMps)
        self.isPaused = initiallyPaused
    }

    public func stateSnapshot() -> (distanceMeters: Double, lapCount: Int, speedMps: Double, isPaused: Bool, isWaiting: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (currentDistanceMeters, lapCount, currentSpeedMps, isPaused, isWaitingForStartLock)
    }

    // MARK: - Controls (called by AccessoryLocationSession)

    public func currentTargetLocation() -> TargetLocation {
        lock.lock()
        defer { lock.unlock() }
        let sample = RouteGeometry.sample(
            along: points,
            cumulativeDistances: cumulativeDistances,
            atMeters: currentDistanceMeters,
            reversing: isReversing
        )
        return TargetLocation(
            latitude: sample.point.latitude,
            longitude: sample.point.longitude,
            altitude: sample.point.altitude,
            speedKnots: 0.0,
            courseDegrees: sample.bearingDegrees
        )
    }

    public func isWaitingForLock() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isWaitingForStartLock
    }

    @discardableResult
    public func releaseStartLock(atMonotonicTime now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard isWaitingForStartLock else { return false }
        isWaitingForStartLock = false
        lastAdvanceTime = now
        scheduleNextBriefStopLocked(now: now)
        return true
    }

    @discardableResult
    public func holdForRelock() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isWaitingForStartLock, !isCompleted else { return false }
        isWaitingForStartLock = true
        currentSpeedMps = 0.0
        return true
    }

    public func setPaused(_ paused: Bool, atMonotonicTime now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.lock()
        defer { lock.unlock() }
        guard isPaused != paused else { return }
        isPaused = paused
        lastAdvanceTime = now
        if paused {
            currentSpeedMps = 0.0
        }
    }

    public func setTargetSpeed(_ mps: Double) {
        lock.lock()
        targetSpeedMps = max(0.3, min(preset.maxSpeedMps, mps))
        lock.unlock()
    }

    public func updateSegmentSpeeds(_ speedMpsByID: [String: Double], fallbackGlobalSpeedMps: Double) {
        lock.lock()
        let clampedFallback = max(0.3, min(preset.maxSpeedMps, fallbackGlobalSpeedMps))
        targetSpeedMps = clampedFallback
        for i in segmentSpeedRanges.indices {
            let segID = segmentSpeedRanges[i].id
            let raw = (!segID.isEmpty ? speedMpsByID[segID] : nil) ?? clampedFallback
            segmentSpeedRanges[i].speedMps = max(0.3, min(preset.maxSpeedMps, raw))
        }
        lock.unlock()
    }

    public func setUsePerSegmentSpeeds(_ enabled: Bool) {
        lock.lock()
        usePerSegmentSpeeds = enabled
        lock.unlock()
    }

    public func setPreset(_ newPreset: RouteTransportPreset) {
        lock.lock()
        preset = newPreset
        lock.unlock()
    }

    public func setLoopMode(_ newMode: RouteLoopMode) {
        lock.lock()
        loopMode = newMode
        lock.unlock()
    }

    public func setRealisticMotionEnabled(_ enabled: Bool) {
        lock.lock()
        realisticMotionEnabled = enabled
        if !enabled {
            speedVarianceFactor = 1.0
            lateralOffsetMeters = 0.0
            altitudeNoiseMeters = 0.0
        }
        lock.unlock()
    }

    public func setBriefStopsEnabled(_ enabled: Bool) {
        lock.lock()
        briefStopsEnabled = enabled
        if !enabled {
            isBriefStopping = false
        }
        lock.unlock()
    }

    // MARK: - Advance Simulation Step

    public func advance(toMonotonicTime now: TimeInterval, stationaryJitter: Bool) -> TrajectoryStep {
        lock.lock()
        defer { lock.unlock() }

        let dt: TimeInterval
        if let prev = lastAdvanceTime {
            dt = max(0.0, min(1.5, now - prev))
        } else {
            dt = 0.0
        }
        lastAdvanceTime = now

        var didTeleportLap = false

        // Wait for initial CoreLocation accessory lock or pause or completion
        if isWaitingForStartLock || isPaused || isCompleted || totalPolylineMeters < 0.25 {
            currentSpeedMps = 0.0
            let sample = RouteGeometry.sample(
                along: points,
                cumulativeDistances: cumulativeDistances,
                atMeters: currentDistanceMeters,
                reversing: isReversing
            )
            var loc = TargetLocation(
                latitude: sample.point.latitude,
                longitude: sample.point.longitude,
                altitude: sample.point.altitude,
                speedKnots: 0.0,
                courseDegrees: sample.bearingDegrees
            )
            if stationaryJitter {
                loc = CoordinateTransform.applyMicroJitter(to: loc)
            }
            return TrajectoryStep(
                location: loc,
                progress: makeProgressLocked(location: loc, bearingDegrees: sample.bearingDegrees),
                didTeleportLap: false
            )
        }

        // Brief stop handling (traffic light / rest stop)
        if briefStopsEnabled {
            if isBriefStopping {
                if now >= briefStopEndsAt {
                    isBriefStopping = false
                    scheduleNextBriefStopLocked(now: now)
                }
            } else if nextBriefStopAt > 0, now >= nextBriefStopAt {
                isBriefStopping = true
                let stopDuration = Double.random(in: 3.0...7.0)
                briefStopEndsAt = now + stopDuration
            }
        }

        // Compute desired cruising speed (per-segment if configured, else global slider)
        let baseSpeed = resolveDesiredSpeedLocked(atMeters: currentDistanceMeters)
        let cornerFactor = realisticMotionEnabled
            ? upcomingCornerSpeedFactorLocked(atMeters: currentDistanceMeters)
            : 1.0

        if realisticMotionEnabled && dt > 0 {
            speedVariancePhase += dt * 0.45
            let wave = sin(speedVariancePhase) * 0.09 + Double.random(in: -0.06...0.06)
            let clamped = max(0.85, min(1.15, 1.0 + wave))
            speedVarianceFactor = speedVarianceFactor * 0.75 + clamped * 0.25
        } else {
            speedVarianceFactor = 1.0
        }

        let desiredSpeed = isBriefStopping ? 0.0 : (baseSpeed * cornerFactor * speedVarianceFactor)

        // Smooth acceleration / deceleration
        if dt > 0 {
            if currentSpeedMps < desiredSpeed {
                currentSpeedMps = min(desiredSpeed, currentSpeedMps + preset.maxAccelerationMps2 * dt)
            } else if currentSpeedMps > desiredSpeed {
                currentSpeedMps = max(desiredSpeed, currentSpeedMps - preset.maxDecelerationMps2 * dt)
            }
        }

        let stepMeters = max(0.0, currentSpeedMps * dt)
        if stepMeters > 0.001 {
            elapsedMovingTime += dt
            cumulativeTraveledMeters += stepMeters

            // Check goal completion by distance
            if let maxGoal = targetTotalDistanceMeters, cumulativeTraveledMeters >= maxGoal {
                isCompleted = true
                currentSpeedMps = 0.0
            } else {
                advanceDistanceLocked(stepMeters: stepMeters, didTeleportLap: &didTeleportLap)
            }
        }

        let sample = RouteGeometry.sample(
            along: points,
            cumulativeDistances: cumulativeDistances,
            atMeters: currentDistanceMeters,
            reversing: isReversing
        )

        var emittedLat = sample.point.latitude
        var emittedLon = sample.point.longitude
        var emittedAlt = sample.point.altitude

        if realisticMotionEnabled && currentSpeedMps >= 0.1 {
            // Gentle ±0.35m lateral weave & smooth altitude ripple
            let targetWeave = sin(elapsedMovingTime * 0.7) * 0.35
            lateralOffsetMeters = lateralOffsetMeters * 0.8 + targetWeave * 0.2
            let perpBearing = (sample.bearingDegrees + 90.0).truncatingRemainder(dividingBy: 360.0)
            let shifted = RouteGeometry.offset(
                latitude: emittedLat,
                longitude: emittedLon,
                meters: lateralOffsetMeters,
                bearingDegrees: perpBearing
            )
            emittedLat = shifted.latitude
            emittedLon = shifted.longitude
            altitudeNoiseMeters = max(-0.4, min(0.4, altitudeNoiseMeters * 0.85 + Double.random(in: -0.06...0.06)))
            emittedAlt += altitudeNoiseMeters
        }

        let isMoving = !isCompleted && !isBriefStopping && currentSpeedMps >= 0.05
        var loc = TargetLocation(
            latitude: emittedLat,
            longitude: emittedLon,
            altitude: min(50_000.0, max(-500.0, emittedAlt)),
            speedKnots: isMoving ? (currentSpeedMps * RouteGeometry.mpsToKnots) : 0.0,
            courseDegrees: isMoving ? sample.bearingDegrees : 0.0
        )

        if !isMoving && stationaryJitter {
            loc = CoordinateTransform.applyMicroJitter(to: loc)
        }

        return TrajectoryStep(
            location: loc,
            progress: makeProgressLocked(location: loc, bearingDegrees: sample.bearingDegrees),
            didTeleportLap: didTeleportLap
        )
    }

    // MARK: - Internal Path Progression

    private func advanceDistanceLocked(stepMeters: Double, didTeleportLap: inout Bool) {
        switch loopMode {
        case .once:
            let next = currentDistanceMeters + stepMeters
            if next >= totalPolylineMeters {
                currentDistanceMeters = totalPolylineMeters
                currentSpeedMps = 0.0
                isCompleted = true
            } else {
                currentDistanceMeters = next
            }

        case .roundTrip:
            guard endOfMainDistanceMeters - cycleStartDistanceMeters > 0.5 else {
                let next = currentDistanceMeters + stepMeters
                if next >= endOfMainDistanceMeters {
                    currentDistanceMeters = endOfMainDistanceMeters
                    currentSpeedMps = 0.0
                    isCompleted = true
                } else {
                    currentDistanceMeters = next
                }
                return
            }
            if !isReversing {
                let next = currentDistanceMeters + stepMeters
                if next >= endOfMainDistanceMeters {
                    let overshoot = next - endOfMainDistanceMeters
                    isReversing = true
                    currentDistanceMeters = max(cycleStartDistanceMeters, endOfMainDistanceMeters - overshoot)
                } else {
                    currentDistanceMeters = next
                }
            } else {
                let next = currentDistanceMeters - stepMeters
                if next <= cycleStartDistanceMeters {
                    let overshoot = cycleStartDistanceMeters - next
                    isReversing = false
                    lapCount += 1
                    if let maxLaps = targetLaps, lapCount > maxLaps {
                        lapCount = maxLaps
                        currentDistanceMeters = cycleStartDistanceMeters
                        currentSpeedMps = 0.0
                        isCompleted = true
                        return
                    }
                    currentDistanceMeters = min(endOfMainDistanceMeters, cycleStartDistanceMeters + overshoot)
                } else {
                    currentDistanceMeters = next
                }
            }

        case .loop:
            let next = currentDistanceMeters + stepMeters
            let cycleLen = totalPolylineMeters - cycleStartDistanceMeters
            guard cycleLen > 0.5 else {
                currentDistanceMeters = totalPolylineMeters
                currentSpeedMps = 0.0
                isCompleted = true
                return
            }

            if next >= totalPolylineMeters {
                let excess = (next - totalPolylineMeters).truncatingRemainder(dividingBy: cycleLen)
                let newLapsCompleted = 1 + Int((next - totalPolylineMeters) / cycleLen)
                lapCount += newLapsCompleted
                if let maxLaps = targetLaps, lapCount > maxLaps {
                    lapCount = maxLaps
                    currentDistanceMeters = totalPolylineMeters
                    currentSpeedMps = 0.0
                    isCompleted = true
                    return
                }
                // Nhảy con trỏ từ totalPolylineMeters về cycleStartDistanceMeters:
                // Nếu hasClosedLoopSegment == true, tọa độ tại totalPolylineMeters TRÙNG KHÍT với WP1 (tại cycleStartDistanceMeters),
                // nên KHÔNG BAO GIỜ có bước nhảy tọa độ (didTeleportLap = false)!
                currentDistanceMeters = cycleStartDistanceMeters + excess
                didTeleportLap = !hasClosedLoopSegment
            } else {
                currentDistanceMeters = next
            }
        }
    }

    private func resolveDesiredSpeedLocked(atMeters distance: Double) -> Double {
        guard usePerSegmentSpeeds, !segmentSpeedRanges.isEmpty else {
            return targetSpeedMps
        }
        if let range = segmentSpeedRanges.first(where: {
            distance >= $0.startDistanceMeters && distance <= $0.endDistanceMeters
        }) {
            return max(0.3, min(preset.maxSpeedMps, range.speedMps))
        }
        return targetSpeedMps
    }

    private func activePhaseLocked(atMeters distance: Double) -> RoutePhase {
        if isCompleted { return .completed }
        if cycleStartDistanceMeters > 0.5 && distance < cycleStartDistanceMeters {
            return .leadIn
        }
        if hasClosedLoopSegment && distance > endOfMainDistanceMeters {
            return .loopClosing
        }
        return .mainRoute
    }

    private func upcomingCornerSpeedFactorLocked(atMeters distance: Double) -> Double {
        guard points.count >= 3 else { return 1.0 }
        let lookaheadMeters = max(18.0, min(65.0, currentSpeedMps * 3.5))
        let currentSample = RouteGeometry.sample(
            along: points,
            cumulativeDistances: cumulativeDistances,
            atMeters: distance,
            reversing: isReversing
        )

        var probeDist: Double
        if isReversing {
            probeDist = max(cycleStartDistanceMeters, distance - lookaheadMeters)
        } else {
            probeDist = distance + lookaheadMeters
            if probeDist > totalPolylineMeters {
                if loopMode == .loop && hasClosedLoopSegment {
                    let overflow = probeDist - totalPolylineMeters
                    let cycleLen = max(1.0, totalPolylineMeters - cycleStartDistanceMeters)
                    probeDist = cycleStartDistanceMeters + overflow.truncatingRemainder(dividingBy: cycleLen)
                } else {
                    probeDist = totalPolylineMeters
                }
            }
        }

        let aheadSample = RouteGeometry.sample(
            along: points,
            cumulativeDistances: cumulativeDistances,
            atMeters: probeDist,
            reversing: isReversing
        )

        let turn = RouteGeometry.turnAngleDegrees(
            bearing1: currentSample.bearingDegrees,
            bearing2: aheadSample.bearingDegrees
        )
        if turn < 30.0 { return 1.0 }
        if turn >= 105.0 { return 0.62 }
        // Linear attenuation from 30° (1.0) down to 105° (0.62) when realistic motion is enabled
        let t = (turn - 30.0) / 75.0
        return max(0.62, 1.0 - t * 0.38)
    }

    private func scheduleNextBriefStopLocked(now: TimeInterval) {
        pendingBriefStopInterval = Double.random(in: 35.0...85.0)
        nextBriefStopAt = now + pendingBriefStopInterval
    }

    private func makeProgressLocked(location: TargetLocation, bearingDegrees: Double) -> TrajectoryProgress {
        let fraction: Double
        if isCompleted {
            fraction = 1.0
        } else if loopMode == .loop && lapCount > 1 && totalPolylineMeters > cycleStartDistanceMeters {
            let cycleLen = totalPolylineMeters - cycleStartDistanceMeters
            fraction = max(0.0, min(1.0, (currentDistanceMeters - cycleStartDistanceMeters) / cycleLen))
        } else {
            fraction = totalPolylineMeters > 0.1 ? max(0.0, min(1.0, currentDistanceMeters / totalPolylineMeters)) : 0.0
        }

        return TrajectoryProgress(
            currentLocation: location,
            traveledMeters: currentDistanceMeters,
            cumulativeTraveledMeters: cumulativeTraveledMeters,
            totalDistanceMeters: totalPolylineMeters,
            cycleStartDistanceMeters: cycleStartDistanceMeters,
            targetTotalDistanceMeters: targetTotalDistanceMeters,
            targetLaps: targetLaps,
            progress: fraction,
            currentSpeedMps: (isPaused || isCompleted || isWaitingForStartLock || isBriefStopping) ? 0.0 : currentSpeedMps,
            bearingDegrees: bearingDegrees,
            lapCount: lapCount,
            isPaused: isPaused,
            isBriefStopping: isBriefStopping,
            isWaitingForStartLock: isWaitingForStartLock,
            isCompleted: isCompleted,
            isReversing: isReversing,
            activePhase: activePhaseLocked(atMeters: currentDistanceMeters)
        )
    }
}
