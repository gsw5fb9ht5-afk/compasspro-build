import Combine
import CoreLocation
import Foundation
import MapKit

// MARK: - Segment Model for UI & Per-Segment Speed Editing

public struct RouteSegmentInfo: Identifiable, Equatable {
    public let id: String
    public let title: String
    public let startIndexLabel: String
    public let endIndexLabel: String
    public let phase: RoutePhase
    public var distanceMeters: Double
    public var speedKmh: Double
    public var path: [CLLocationCoordinate2D]
    public var isOverridden: Bool

    public var speedMps: Double {
        max(0.3, speedKmh / 3.6)
    }

    public var estimatedSeconds: TimeInterval {
        distanceMeters / speedMps
    }

    public static func == (lhs: RouteSegmentInfo, rhs: RouteSegmentInfo) -> Bool {
        guard lhs.id == rhs.id,
              lhs.title == rhs.title,
              lhs.phase == rhs.phase,
              abs(lhs.distanceMeters - rhs.distanceMeters) < 1e-4,
              abs(lhs.speedKmh - rhs.speedKmh) < 1e-4,
              lhs.isOverridden == rhs.isOverridden,
              lhs.path.count == rhs.path.count else {
            return false
        }
        for i in 0..<lhs.path.count {
            if abs(lhs.path[i].latitude - rhs.path[i].latitude) > 1e-7
                || abs(lhs.path[i].longitude - rhs.path[i].longitude) > 1e-7 {
                return false
            }
        }
        return true
    }
}

// MARK: - Route Simulation Engine (Lead-In + Multi-Segment + Seamless Loop)

@MainActor
public final class RouteSimulationEngine: ObservableObject {
    @Published public var waypoints: [CLLocationCoordinate2D] = []
    @Published public var startAnchorCoordinate: CLLocationCoordinate2D?

    @Published public var isAutoRouting: Bool {
        didSet {
            CredentialStore.shared.isAutoRouting = isAutoRouting
            scheduleRecalculate()
        }
    }

    @Published public var loopMode: RouteLoopMode {
        didSet {
            CredentialStore.shared.isLooping = (loopMode != .once)
            scheduleRecalculate()
            onLiveLoopModeChanged?(loopMode)
        }
    }

    @Published public var globalSpeedKmh: Double {
        didSet {
            let clamped = max(5.0, min(120.0, globalSpeedKmh))
            if abs(clamped - globalSpeedKmh) > 0.01 {
                globalSpeedKmh = clamped
                return
            }
            CredentialStore.shared.globalSpeedKmh = clamped
            syncNonOverriddenSegmentSpeeds()
            onLiveSpeedChanged?(clamped / 3.6)
            notifyLiveSegmentSpeeds()
        }
    }

    @Published public var transportPreset: RouteTransportPreset {
        didSet {
            CredentialStore.shared.transportPreset = transportPreset
            onLivePresetChanged?(transportPreset)
        }
    }

    @Published public var usePerSegmentSpeeds: Bool = true {
        didSet {
            onLiveUsePerSegmentChanged?(usePerSegmentSpeeds)
        }
    }

    @Published public var realisticMotionEnabled: Bool = true {
        didSet {
            onLiveRealisticMotionChanged?(realisticMotionEnabled)
        }
    }

    @Published public var briefStopsEnabled: Bool = false {
        didSet {
            onLiveBriefStopsChanged?(briefStopsEnabled)
        }
    }

    @Published public private(set) var isCalculatingRoute: Bool = false
    @Published public private(set) var leadInPath: [CLLocationCoordinate2D] = []
    @Published public private(set) var mainSegmentPaths: [[CLLocationCoordinate2D]] = []
    @Published public private(set) var loopClosingPath: [CLLocationCoordinate2D] = []

    @Published public var leadInSegment: RouteSegmentInfo?
    @Published public var mainSegments: [RouteSegmentInfo] = []
    @Published public var loopClosingSegment: RouteSegmentInfo?

    // Runtime progress synced from VirtualAccessoryBridge
    @Published public var isRunning: Bool = false
    @Published public var isPaused: Bool = false
    @Published public var isCompleted: Bool = false
    @Published public var currentCoordinate: CLLocationCoordinate2D?
    @Published public var currentCourseDegrees: Double = 0
    @Published public var currentSpeedKmhDisplay: Double = 0
    @Published public var progressFraction: Double = 0
    @Published public var traveledMeters: Double = 0
    @Published public var cumulativeTraveledMeters: Double = 0
    @Published public var lapCount: Int = 1
    @Published public var activePhase: RoutePhase = .mainRoute
    @Published public var statusMessage: String = ""

    // Callbacks wired to VirtualAccessoryBridge when active
    public var onLiveSpeedChanged: ((Double) -> Void)?
    public var onLiveSegmentSpeedsChanged: (([String: Double], Double) -> Void)?
    public var onLivePresetChanged: ((RouteTransportPreset) -> Void)?
    public var onLiveUsePerSegmentChanged: ((Bool) -> Void)?
    public var onLiveLoopModeChanged: ((RouteLoopMode) -> Void)?
    public var onLiveRouteRebuilt: (() -> Void)?
    public var onLiveRealisticMotionChanged: ((Bool) -> Void)?
    public var onLiveBriefStopsChanged: ((Bool) -> Void)?

    private var speedOverridesKmh: [String: Double] = [:]
    private var recalculateTask: Task<Void, Never>?
    private var planningGeneration: UInt64 = 0

    public init() {
        let store = CredentialStore.shared
        self.isAutoRouting = store.isAutoRouting
        self.loopMode = store.isLooping ? .loop : .once
        self.transportPreset = .driving
        self.globalSpeedKmh = store.globalSpeedKmh
    }

    public func selectTransportPreset(_ preset: RouteTransportPreset) {
        let wasPedestrian = (transportPreset == .walking || transportPreset == .running)
        let isPedestrian = (preset == .walking || preset == .running)
        transportPreset = preset
        globalSpeedKmh = (preset.defaultSpeedMps * 3.6).rounded()
        if wasPedestrian != isPedestrian && isAutoRouting && !waypoints.isEmpty {
            scheduleRecalculate()
        }
    }

    public var isLooping: Bool {
        get { loopMode == .loop }
        set { loopMode = newValue ? .loop : .once }
    }

    public var canStartRoute: Bool {
        guard !waypoints.isEmpty else { return false }
        if waypoints.count >= 2 { return true }
        // Even with 1 waypoint, allow starting if anchor exists and is > 2m away from WP1
        if let anchor = startAnchorCoordinate, let wp1 = waypoints.first {
            return RouteGeometry.distanceMeters(anchor, wp1) > 2.0
        }
        return false
    }

    public var allPlannedSegments: [RouteSegmentInfo] {
        var list: [RouteSegmentInfo] = []
        if let leadInSegment { list.append(leadInSegment) }
        list.append(contentsOf: mainSegments)
        if let loopClosingSegment { list.append(loopClosingSegment) }
        return list
    }

    public var leadInDistanceMeters: Double {
        leadInSegment?.distanceMeters ?? 0.0
    }

    public var mainRouteDistanceMeters: Double {
        mainSegments.reduce(0.0) { $0 + $1.distanceMeters }
    }

    public var loopClosingDistanceMeters: Double {
        loopClosingSegment?.distanceMeters ?? 0.0
    }

    public var totalPlannedDistanceMeters: Double {
        allPlannedSegments.reduce(0.0) { $0 + $1.distanceMeters }
    }

    public var estimatedTotalSeconds: TimeInterval {
        allPlannedSegments.reduce(0.0) { $0 + $1.estimatedSeconds }
    }

    public var estimatedRemainingSeconds: TimeInterval {
        let total = totalPlannedDistanceMeters
        guard total > 0.5 else { return 0 }
        let ratioRemaining = max(0.0, 1.0 - min(1.0, progressFraction))
        if loopMode == .loop && lapCount > 1 {
            let cycleSeconds = mainSegments.reduce(0.0) { $0 + $1.estimatedSeconds }
                + (loopClosingSegment?.estimatedSeconds ?? 0.0)
            return cycleSeconds * ratioRemaining
        }
        return estimatedTotalSeconds * ratioRemaining
    }

    // MARK: - Waypoint Management

    public func updateStartAnchorIfIdle(_ coordinate: CLLocationCoordinate2D?) {
        guard !isRunning else { return }
        guard let coordinate, CLLocationCoordinate2DIsValid(coordinate) else { return }
        if let existing = startAnchorCoordinate {
            let movedMeters = RouteGeometry.distanceMeters(existing, coordinate)
            // Tránh tính lại Lead-In liên tục khi GPS thật chỉ dao động nhẹ <10m lúc đang đứng yên chỉnh tốc độ
            guard movedMeters > 10.0 else { return }
            startAnchorCoordinate = coordinate
            if !waypoints.isEmpty {
                scheduleRecalculate()
            }
        } else {
            startAnchorCoordinate = coordinate
            if !waypoints.isEmpty {
                scheduleRecalculate()
            }
        }
    }

    public func addWaypoint(_ coordinate: CLLocationCoordinate2D, currentAnchor: CLLocationCoordinate2D?) {
        if !isRunning, let currentAnchor, CLLocationCoordinate2DIsValid(currentAnchor) {
            startAnchorCoordinate = currentAnchor
        }
        waypoints.append(coordinate)
        scheduleRecalculate()
    }

    public func removeLastWaypoint() {
        guard !waypoints.isEmpty else { return }
        let removedIdx = waypoints.count - 1
        if removedIdx >= 1 {
            speedOverridesKmh.removeValue(forKey: "seg_\(removedIdx - 1)_\(removedIdx)")
        } else {
            speedOverridesKmh.removeValue(forKey: "leadIn")
        }
        speedOverridesKmh.removeValue(forKey: "loopClose")
        waypoints.removeLast()
        scheduleRecalculate()
    }

    public func clearWaypoints() {
        recalculateTask?.cancel()
        planningGeneration &+= 1
        waypoints.removeAll()
        speedOverridesKmh.removeAll()
        leadInPath = []
        mainSegmentPaths = []
        loopClosingPath = []
        leadInSegment = nil
        mainSegments = []
        loopClosingSegment = nil
        isCalculatingRoute = false
        resetProgress()
    }

    public func loadGPXCoordinates(_ coords: [CLLocationCoordinate2D], currentAnchor: CLLocationCoordinate2D?) {
        guard !coords.isEmpty else { return }
        if let currentAnchor, CLLocationCoordinate2DIsValid(currentAnchor) {
            startAnchorCoordinate = currentAnchor
        }
        speedOverridesKmh.removeAll()
        // Downsample very dense GPX traces slightly while preserving turns if huge (>400 pts)
        if coords.count > 400 {
            let step = max(1, coords.count / 300)
            var reduced: [CLLocationCoordinate2D] = []
            for i in stride(from: 0, to: coords.count, by: step) {
                reduced.append(coords[i])
            }
            if let last = coords.last,
               let prev = reduced.last,
               RouteGeometry.distanceMeters(prev, last) > 1.0 {
                reduced.append(last)
            }
            waypoints = reduced
        } else {
            waypoints = coords
        }
        scheduleRecalculate()
    }

    public var hasCustomSegmentSpeeds: Bool {
        !speedOverridesKmh.isEmpty
    }

    public func currentSegmentSpeedsMps() -> [String: Double] {
        var map: [String: Double] = [:]
        if let lead = leadInSegment {
            map[lead.id] = lead.speedMps
        }
        for seg in mainSegments {
            map[seg.id] = seg.speedMps
        }
        if let close = loopClosingSegment {
            map[close.id] = close.speedMps
        }
        return map
    }

    public func speedKmh(forSegmentID id: String) -> Double {
        if leadInSegment?.id == id, let s = leadInSegment { return s.speedKmh }
        if let seg = mainSegments.first(where: { $0.id == id }) { return seg.speedKmh }
        if loopClosingSegment?.id == id, let s = loopClosingSegment { return s.speedKmh }
        return speedOverridesKmh[id] ?? globalSpeedKmh
    }

    public func setSegmentSpeed(segmentID: String, speedKmh: Double) {
        let clamped = max(5.0, min(120.0, speedKmh.rounded()))
        speedOverridesKmh[segmentID] = clamped
        if leadInSegment?.id == segmentID {
            leadInSegment?.speedKmh = clamped
            leadInSegment?.isOverridden = true
        } else if let idx = mainSegments.firstIndex(where: { $0.id == segmentID }) {
            mainSegments[idx].speedKmh = clamped
            mainSegments[idx].isOverridden = true
        } else if loopClosingSegment?.id == segmentID {
            loopClosingSegment?.speedKmh = clamped
            loopClosingSegment?.isOverridden = true
        }
        notifyLiveSegmentSpeeds()
    }

    public func clearSegmentSpeedOverride(segmentID: String) {
        speedOverridesKmh.removeValue(forKey: segmentID)
        let target = globalSpeedKmh
        if leadInSegment?.id == segmentID {
            leadInSegment?.speedKmh = target
            leadInSegment?.isOverridden = false
        } else if let idx = mainSegments.firstIndex(where: { $0.id == segmentID }) {
            mainSegments[idx].speedKmh = target
            mainSegments[idx].isOverridden = false
        } else if loopClosingSegment?.id == segmentID {
            loopClosingSegment?.speedKmh = target
            loopClosingSegment?.isOverridden = false
        }
        notifyLiveSegmentSpeeds()
    }

    public func resetAllSegmentSpeedsToGlobal() {
        speedOverridesKmh.removeAll()
        syncNonOverriddenSegmentSpeeds(forceReset: true)
        notifyLiveSegmentSpeeds()
    }

    private func notifyLiveSegmentSpeeds() {
        onLiveSegmentSpeedsChanged?(currentSegmentSpeedsMps(), globalSpeedKmh / 3.6)
    }

    private func syncNonOverriddenSegmentSpeeds(forceReset: Bool = false) {
        if var lead = leadInSegment, (forceReset || !lead.isOverridden) {
            lead.speedKmh = globalSpeedKmh
            if forceReset { lead.isOverridden = false }
            leadInSegment = lead
        }
        for i in mainSegments.indices {
            if forceReset || !mainSegments[i].isOverridden {
                mainSegments[i].speedKmh = globalSpeedKmh
                if forceReset { mainSegments[i].isOverridden = false }
            }
        }
        if var close = loopClosingSegment, (forceReset || !close.isOverridden) {
            close.speedKmh = globalSpeedKmh
            if forceReset { close.isOverridden = false }
            loopClosingSegment = close
        }
    }

    // MARK: - Planning (Lead-In + Main Segments + Loop Closing)

    public func scheduleRecalculate() {
        recalculateTask?.cancel()
        planningGeneration &+= 1
        let gen = planningGeneration
        recalculateTask = Task { [weak self] in
            await self?.recalculateRoutes(generation: gen)
        }
    }

    public func recalculateNowIfNeeded(anchor: CLLocationCoordinate2D?) async {
        if let anchor, CLLocationCoordinate2DIsValid(anchor), !isRunning {
            startAnchorCoordinate = anchor
        }
        recalculateTask?.cancel()
        planningGeneration &+= 1
        await recalculateRoutes(generation: planningGeneration)
    }

    /// Dựng lại toàn bộ lộ trình xuất phát từ tọa độ thực tế hiện tại (khi đổi kiểu lặp / sửa điểm lúc đang chạy
    /// mà vị trí cũ nằm ngoài dải khoảng cách mới), đảm bảo không bao giờ nhảy cóc.
    public func rebuildContinuationFromCurrentPosition(_ currentCoord: CLLocationCoordinate2D) async {
        guard CLLocationCoordinate2DIsValid(currentCoord) else { return }
        startAnchorCoordinate = currentCoord
        recalculateTask?.cancel()
        planningGeneration &+= 1
        await recalculateRoutes(generation: planningGeneration, notifyLiveRebuilt: false)
    }

    private func recalculateRoutes(generation: UInt64, notifyLiveRebuilt: Bool = true) async {
        guard !waypoints.isEmpty else {
            leadInPath = []
            mainSegmentPaths = []
            loopClosingPath = []
            leadInSegment = nil
            mainSegments = []
            loopClosingSegment = nil
            isCalculatingRoute = false
            return
        }

        let useRoad = isAutoRouting && waypoints.count <= 40
        isCalculatingRoute = true
        defer {
            if self.planningGeneration == generation {
                self.isCalculatingRoute = false
            }
        }

        let currentAnchor = startAnchorCoordinate
        let wpSnapshot = waypoints
        let currentLoopMode = loopMode

        // 1. Lead-in: Hiện tại (fake hoặc thật) -> Điểm 1
        var plannedLeadIn: RouteSegmentInfo?
        if let anchor = currentAnchor, let wp1 = wpSnapshot.first {
            let directDist = RouteGeometry.distanceMeters(anchor, wp1)
            if directDist > 2.0 {
                let coords = await resolvePath(from: anchor, to: wp1, useRoad: useRoad)
                guard !Task.isCancelled, self.planningGeneration == generation else { return }
                let len = polylineMeters(coords)
                let override = speedOverridesKmh["leadIn"]
                plannedLeadIn = RouteSegmentInfo(
                    id: "leadIn",
                    title: "Vị trí hiện tại → Điểm 1",
                    startIndexLabel: "Hiện tại",
                    endIndexLabel: "1",
                    phase: .leadIn,
                    distanceMeters: len,
                    speedKmh: override ?? globalSpeedKmh,
                    path: coords,
                    isOverridden: override != nil
                )
            }
        }

        // 2. Main segments: Điểm 1 -> Điểm 2 -> ... -> Điểm N
        var plannedMain: [RouteSegmentInfo] = []
        if wpSnapshot.count >= 2 {
            for idx in 0..<(wpSnapshot.count - 1) {
                guard !Task.isCancelled, self.planningGeneration == generation else { return }
                let a = wpSnapshot[idx]
                let b = wpSnapshot[idx + 1]
                let coords = await resolvePath(from: a, to: b, useRoad: useRoad)
                let len = polylineMeters(coords)
                let segID = "seg_\(idx)_\(idx + 1)"
                let override = speedOverridesKmh[segID]
                plannedMain.append(RouteSegmentInfo(
                    id: segID,
                    title: "Chặng \(idx + 1): Điểm \(idx + 1) → Điểm \(idx + 2)",
                    startIndexLabel: "\(idx + 1)",
                    endIndexLabel: "\(idx + 2)",
                    phase: .mainRoute,
                    distanceMeters: len,
                    speedKmh: override ?? globalSpeedKmh,
                    path: coords,
                    isOverridden: override != nil
                ))
            }
        }

        // 3. Closing loop segment: Điểm cuối -> Điểm 1 (khi bật lặp vòng)
        var plannedClose: RouteSegmentInfo?
        if currentLoopMode == .loop, wpSnapshot.count >= 2,
           let wpFirst = wpSnapshot.first, let wpLast = wpSnapshot.last {
            let directDist = RouteGeometry.distanceMeters(wpLast, wpFirst)
            if directDist > 2.0 {
                let coords = await resolvePath(from: wpLast, to: wpFirst, useRoad: useRoad)
                guard !Task.isCancelled, self.planningGeneration == generation else { return }
                let len = polylineMeters(coords)
                let override = speedOverridesKmh["loopClose"]
                plannedClose = RouteSegmentInfo(
                    id: "loopClose",
                    title: "Đóng vòng: Điểm \(wpSnapshot.count) → Điểm 1",
                    startIndexLabel: "\(wpSnapshot.count)",
                    endIndexLabel: "1",
                    phase: .loopClosing,
                    distanceMeters: len,
                    speedKmh: override ?? globalSpeedKmh,
                    path: coords,
                    isOverridden: override != nil
                )
            }
        }

        guard !Task.isCancelled, self.planningGeneration == generation else { return }

        leadInSegment = plannedLeadIn
        leadInPath = plannedLeadIn?.path ?? []
        mainSegments = plannedMain
        mainSegmentPaths = plannedMain.map(\.path)
        loopClosingSegment = plannedClose
        loopClosingPath = plannedClose?.path ?? []

        if isRunning && notifyLiveRebuilt {
            onLiveRouteRebuilt?()
        }
    }

    private func resolvePath(
        from: CLLocationCoordinate2D,
        to: CLLocationCoordinate2D,
        useRoad: Bool
    ) async -> [CLLocationCoordinate2D] {
        guard useRoad else {
            return [from, to]
        }
        let dist = RouteGeometry.distanceMeters(from, to)
        // Avoid pointless MKDirections requests for tiny gaps < 5m
        guard dist >= 5.0 else {
            return [from, to]
        }

        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: from))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: to))
        request.transportType = .automobile

        do {
            let response = try await MKDirections(request: request).calculate()
            if let route = response.routes.first {
                let count = route.polyline.pointCount
                if count >= 2 {
                    var coords = [CLLocationCoordinate2D](
                        repeating: CLLocationCoordinate2D(),
                        count: count
                    )
                    route.polyline.getCoordinates(&coords, range: NSRange(location: 0, length: count))
                    // Ensure exact start & end alignment so consecutive segments join cleanly with zero gap
                    coords[0] = from
                    coords[coords.count - 1] = to
                    return coords
                }
            }
        } catch {
            // Network unavailable or offline area: seamlessly fall back to straight segment
        }
        return [from, to]
    }

    private func polylineMeters(_ coords: [CLLocationCoordinate2D]) -> Double {
        guard coords.count >= 2 else { return 0 }
        var acc = 0.0
        for i in 0..<(coords.count - 1) {
            acc += RouteGeometry.distanceMeters(coords[i], coords[i + 1])
        }
        return acc
    }

    // MARK: - Build Driver for VirtualAccessoryBridge

    public func buildTrajectoryDriver(
        altitude: Double,
        waitForLock: Bool,
        initialDistanceMeters: Double = 0.0,
        initialLapCount: Int = 1,
        initialSpeedMps: Double = 0.0,
        initiallyPaused: Bool = false
    ) -> TrajectoryDriver? {
        guard canStartRoute else { return nil }

        var flatPoints: [RoutePoint] = []
        var ranges: [SegmentSpeedRange] = []
        var runningDistance = 0.0

        func appendSegment(_ seg: RouteSegmentInfo) {
            let pts = seg.path
            guard pts.count >= 2 else { return }
            let segStartDist = runningDistance
            if flatPoints.isEmpty {
                flatPoints.append(RoutePoint(coordinate: pts[0], altitude: altitude))
            }
            for i in 1..<pts.count {
                let prevCoord = flatPoints.last?.coordinate ?? pts[i - 1]
                let stepDist = RouteGeometry.distanceMeters(prevCoord, pts[i])
                if stepDist > 0.05 {
                    runningDistance += stepDist
                    flatPoints.append(RoutePoint(coordinate: pts[i], altitude: altitude))
                }
            }
            // Snap exact endpoint of this segment if tiny points skipped
            if let lastDesired = pts.last, let lastAdded = flatPoints.last?.coordinate,
               RouteGeometry.distanceMeters(lastAdded, lastDesired) > 0.05 {
                runningDistance += RouteGeometry.distanceMeters(lastAdded, lastDesired)
                flatPoints.append(RoutePoint(coordinate: lastDesired, altitude: altitude))
            }
            if runningDistance > segStartDist + 0.01 {
                ranges.append(SegmentSpeedRange(
                    id: seg.id,
                    startDistanceMeters: segStartDist,
                    endDistanceMeters: runningDistance,
                    speedMps: seg.speedMps,
                    phase: seg.phase
                ))
            }
        }

        if let leadInSegment {
            appendSegment(leadInSegment)
        }
        let cycleStartDist = runningDistance

        for seg in mainSegments {
            appendSegment(seg)
        }
        let endMainDist = runningDistance

        let hasCloseLoop: Bool
        if loopMode == .loop, let loopClosingSegment {
            appendSegment(loopClosingSegment)
            hasCloseLoop = true
        } else {
            hasCloseLoop = false
        }

        // Single-waypoint Lead-In without Main segments: ensure WP1 is exact end
        if flatPoints.count < 2, let wp1 = waypoints.first {
            if let anchor = startAnchorCoordinate {
                flatPoints = [
                    RoutePoint(coordinate: anchor, altitude: altitude),
                    RoutePoint(coordinate: wp1, altitude: altitude),
                ]
            } else {
                flatPoints = [RoutePoint(coordinate: wp1, altitude: altitude)]
            }
        }

        let targetMps = max(0.5, globalSpeedKmh / 3.6)

        return TrajectoryDriver(
            points: flatPoints,
            cycleStartDistanceMeters: cycleStartDist,
            endOfMainDistanceMeters: endMainDist,
            segmentSpeedRanges: ranges,
            hasClosedLoopSegment: hasCloseLoop,
            preset: transportPreset,
            loopMode: (waypoints.count < 2 && loopMode == .loop) ? .once : loopMode,
            targetSpeedMps: targetMps,
            usePerSegmentSpeeds: usePerSegmentSpeeds,
            realisticMotionEnabled: realisticMotionEnabled,
            briefStopsEnabled: briefStopsEnabled,
            waitForCoreLocationLock: waitForLock,
            initialDistanceMeters: initialDistanceMeters,
            initialLapCount: initialLapCount,
            initialSpeedMps: initialSpeedMps,
            initiallyPaused: initiallyPaused
        )
    }

    // MARK: - Progress Sync

    public func applyProgress(_ progress: TrajectoryProgress) {
        currentCoordinate = CLLocationCoordinate2D(
            latitude: progress.currentLocation.latitude,
            longitude: progress.currentLocation.longitude
        )
        currentCourseDegrees = progress.bearingDegrees
        currentSpeedKmhDisplay = progress.currentSpeedMps * 3.6
        progressFraction = progress.progress
        traveledMeters = progress.traveledMeters
        cumulativeTraveledMeters = progress.cumulativeTraveledMeters
        lapCount = progress.lapCount
        activePhase = progress.activePhase
        isPaused = progress.isPaused
        isCompleted = progress.isCompleted

        if progress.isWaitingForStartLock {
            statusMessage = "Đang đợi iOS khóa GPS phụ kiện trước khi xuất phát..."
        } else if progress.isCompleted {
            statusMessage = "Đã hoàn tất lộ trình"
        } else if progress.isPaused {
            statusMessage = "Đang tạm dừng"
        } else if progress.isBriefStopping {
            statusMessage = "Dừng chờ ngắn (mô phỏng đèn đỏ)"
        } else {
            statusMessage = "\(progress.activePhase.displayTitle) · Vòng \(progress.lapCount)"
        }
    }

    public func resetProgress() {
        isRunning = false
        isPaused = false
        isCompleted = false
        currentCoordinate = nil
        currentCourseDegrees = 0
        currentSpeedKmhDisplay = 0
        progressFraction = 0
        traveledMeters = 0
        cumulativeTraveledMeters = 0
        lapCount = 1
        activePhase = .mainRoute
        statusMessage = ""
    }
}
