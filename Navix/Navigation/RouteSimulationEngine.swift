//
//  RouteSimulationEngine.swift
//  Navix
//

import Foundation
import CoreLocation
import MapKit
import AVFoundation
import UIKit

/// MainActor-isolated route simulation engine eliminating background array/SwiftUI data races.
/// Supports:
/// - Automatic lead-in segment from active location (fake or real GPS) to Waypoint 1
/// - 40m cumulative lookahead corner deceleration
/// - 3 loop modes (normal, pingPong, non-overlapping loop)
/// - Continuous vs pause-at-each-waypoint + independent per-segment pause-at-end
/// - Atomic crash-recovery snapshot persistence
@MainActor
final class RouteSimulationEngine: ObservableObject {
    static let shared = RouteSimulationEngine()

    // MARK: - Published UI State
    @Published var waypoints: [RouteWaypoint] = []
    @Published var leadInStartCoordinate: CLLocationCoordinate2D? = nil
    @Published var leadInSegment: RouteSegment? = nil
    @Published var mainSegments: [RouteSegment] = []
    @Published var loopReturnSegment: RouteSegment? = nil

    @Published var isAutoRouting: Bool = true
    @Published var loopMode: RouteLoopMode = .normal
    @Published var waypointPauseMode: WaypointPauseMode = .continuous
    @Published var pendingDirectionsCount: Int = 0
    @Published var routeRevision: UUID = UUID()

    @Published var isSimulating: Bool = false
    @Published var isPaused: Bool = false
    @Published var pausedReason: String? = nil
    @Published var isFollowingCamera: Bool = false

    @Published var currentSpeedKmh: Double = 30.0
    @Published var globalBaseSpeedKmh: Double = 30.0
    @Published var globalSpeedVarianceKmh: Double = 5.0
    @Published var totalDistanceMeters: Double = 0.0
    @Published var distanceCoveredMeters: Double = 0.0
    @Published var progressPercent: Double = 0.0
    @Published var currentCoordinate: CLLocationCoordinate2D? = nil
    @Published var currentCourse: Double = 0.0

    @Published var etaRemainingSeconds: Double = 0.0
    @Published var etaFormattedDuration: String = "--"
    @Published var etaArrivalTimeString: String = "--:--"

    @Published var activePlayPhase: ActivePlayPhase = .leadIn
    @Published var activeMainIndex: Int = 0

    // Recovery / Single-point mirror for state persistence
    @Published var didRestoreFromCrash: Bool = false
    @Published var persistedMode: NavixMode = .single
    @Published var persistedSingleCoord: CLLocationCoordinate2D? = nil
    @Published var persistedSingleTitle: String? = nil
    @Published var persistedIsSingleSimulating: Bool = false

    var simulationAltitude: Double = 0.0
    var fallbackMapCenter: CLLocationCoordinate2D = DeviceLocationManager.vietnamFallbackCoordinate

    // MARK: - Internal Engine State
    private var timer: DispatchSourceTimer?
    private var subSegmentIndex: Int = 0
    private var distanceAlongSubSegment: Double = 0.0
    private var currentLateralOffset: Double = 0.0
    private var hasFinishedLeadIn: Bool = false
    private var routeGeneration: UInt64 = 0
    private var tickSaveCounter: Int = 0
    private var lastDispatchedCoordinate: CLLocationCoordinate2D? = nil
    private var hasValidCourse: Bool = false

    private let tickIntervalSeconds: Double = 1.0
    private let cornerLookaheadMeters: Double = 40.0
    private let earthRadiusMeters: Double = 6378137.0

    var isCalculatingRoute: Bool { pendingDirectionsCount > 0 }

    /// Ordered segments presented in SegmentSpeedSheet and drawn on map.
    var displaySegments: [RouteSegment] {
        var result: [RouteSegment] = []
        if let lead = leadInSegment {
            result.append(lead)
        }
        result.append(contentsOf: mainSegments)
        if loopMode == .loop, let ret = loopReturnSegment {
            result.append(ret)
        }
        return result
    }

    var currentSegmentIndexForDisplay: Int {
        switch activePlayPhase {
        case .leadIn, .leadInBackward:
            return 0
        case .mainForward, .mainBackward:
            let offset = (leadInSegment != nil) ? 1 : 0
            return min(max(0, activeMainIndex + offset), max(0, displaySegments.count - 1))
        case .loopReturn:
            return max(0, displaySegments.count - 1)
        }
    }

    private static let arrivalDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private init() {}

    // MARK: - Single-Point Persistence Tracking

    func recordSinglePointStarted(coordinate: CLLocationCoordinate2D, title: String?, altitude: Double) {
        persistedMode = .single
        persistedSingleCoord = coordinate
        persistedSingleTitle = title
        persistedIsSingleSimulating = true
        simulationAltitude = altitude
        currentCoordinate = coordinate

        // If a drafted route isn't running yet, refresh its lead-in to start from the new fake location
        if !isSimulating && !isPaused && !waypoints.isEmpty {
            refreshLeadInFromCurrentPosition(force: true)
        }
        persistState(immediate: true)
    }

    func recordModeChanged(_ mode: NavixMode) {
        persistedMode = mode
        if mode == .route && !isSimulating && !isPaused && !waypoints.isEmpty {
            refreshLeadInFromCurrentPosition(force: false)
        }
        persistState(immediate: true)
    }

    // MARK: - Resolving Start Coordinate (Fake or Real GPS)

    func resolveActiveStartCoordinate() -> CLLocationCoordinate2D {
        if let active = LocationSimulationManager.effectiveCurrentCoordinate {
            return active
        }
        if LocationSimulationManager.isValidCoordinate(fallbackMapCenter) {
            return fallbackMapCenter
        }
        return DeviceLocationManager.vietnamFallbackCoordinate
    }

    func refreshLeadInFromCurrentPosition(force: Bool = false) {
        guard !isSimulating, !isPaused, let firstWp = waypoints.first else { return }
        let latestStart = resolveActiveStartCoordinate()
        if !force, let existingStart = leadInStartCoordinate {
            let moved = distanceBetween(existingStart, latestStart)
            if moved < 5.0 && leadInSegment != nil { return }
        }
        leadInStartCoordinate = latestStart
        let preservedSpeed = leadInSegment?.customSpeedKmh
        let preservedVar = leadInSegment?.customVarianceKmh
        let preservedPause = leadInSegment?.pauseAtEnd ?? false

        var seg = buildStraightSegment(
            kind: .leadIn,
            startIndex: 0,
            endIndex: 1,
            startLabel: "Hiện tại",
            endLabel: "Điểm 1",
            from: latestStart,
            to: firstWp.coordinate
        )
        seg.customSpeedKmh = preservedSpeed
        seg.customVarianceKmh = preservedVar
        seg.pauseAtEnd = preservedPause
        leadInSegment = seg
        bumpRevisionAndRecalculate()

        if isAutoRouting {
            fetchRoadGeometry(forSegmentID: seg.id, from: latestStart, to: firstWp.coordinate, alsoReverse: (loopMode == .pingPong && waypoints.count == 1))
        }
        persistState(immediate: true)
    }

    // MARK: - Waypoint Management

    func addWaypoint(_ coordinate: CLLocationCoordinate2D) {
        guard LocationSimulationManager.isValidCoordinate(coordinate) else { return }

        if waypoints.isEmpty {
            leadInStartCoordinate = resolveActiveStartCoordinate()
        }

        let order = waypoints.count + 1
        let newWp = RouteWaypoint(coordinate: coordinate, order: order)
        waypoints.append(newWp)

        if !isSimulating && currentCoordinate == nil {
            currentCoordinate = leadInStartCoordinate ?? coordinate
        }

        if order == 1, let startCoord = leadInStartCoordinate {
            let lead = buildStraightSegment(
                kind: .leadIn,
                startIndex: 0,
                endIndex: 1,
                startLabel: "Hiện tại",
                endLabel: "Điểm 1",
                from: startCoord,
                to: coordinate
            )
            leadInSegment = lead
            if isAutoRouting {
                fetchRoadGeometry(forSegmentID: lead.id, from: startCoord, to: coordinate, alsoReverse: (loopMode == .pingPong))
            }
        } else if waypoints.count >= 2 {
            let prevIdx = waypoints.count - 2
            let prevCoord = waypoints[prevIdx].coordinate
            let seg = buildStraightSegment(
                kind: .main,
                startIndex: prevIdx + 1,
                endIndex: order,
                startLabel: "Điểm \(prevIdx + 1)",
                endLabel: "Điểm \(order)",
                from: prevCoord,
                to: coordinate
            )
            mainSegments.append(seg)
            if isAutoRouting {
                fetchRoadGeometry(forSegmentID: seg.id, from: prevCoord, to: coordinate, alsoReverse: (loopMode == .pingPong))
            }
        }

        if loopMode == .loop {
            rebuildLoopReturnSegment()
        }
        bumpRevisionAndRecalculate()
        persistState(immediate: true)
    }

    func removeLastWaypoint() {
        guard !waypoints.isEmpty else { return }
        if isSimulating {
            // Cannot remove a waypoint already behind or defining the active main segment
            if activePlayPhase == .mainForward, waypoints.count <= activeMainIndex + 2 { return }
            if activePlayPhase == .mainBackward || activePlayPhase == .loopReturn { return }
        }

        waypoints.removeLast()
        if waypoints.isEmpty {
            leadInSegment = nil
            leadInStartCoordinate = nil
            mainSegments.removeAll()
            loopReturnSegment = nil
        } else if !mainSegments.isEmpty {
            mainSegments.removeLast()
        }

        if loopMode == .loop {
            rebuildLoopReturnSegment()
        } else {
            loopReturnSegment = nil
        }
        bumpRevisionAndRecalculate()
        persistState(immediate: true)
    }

    func canEditWaypoint(at index: Int) -> Bool {
        guard index >= 0, index < waypoints.count else { return false }
        if !isSimulating { return true }
        // While running, only allow editing waypoints strictly ahead of current segment
        switch activePlayPhase {
        case .leadIn:
            return index >= 1
        case .mainForward:
            return index > activeMainIndex + 1
        case .leadInBackward, .mainBackward, .loopReturn:
            return false
        }
    }

    func removeWaypoint(id: UUID) {
        guard let idx = waypoints.firstIndex(where: { $0.id == id }), canEditWaypoint(at: idx) else { return }
        if waypoints.count == 1 {
            clearRoute()
            return
        }
        waypoints.remove(at: idx)
        renumberWaypointsAndRebuildAdjacentSegments(affectedIndex: idx, wasRemoval: true)
    }

    func moveWaypoint(id: UUID, to newCoordinate: CLLocationCoordinate2D) {
        guard LocationSimulationManager.isValidCoordinate(newCoordinate),
              let idx = waypoints.firstIndex(where: { $0.id == id }),
              canEditWaypoint(at: idx) else { return }
        waypoints[idx].coordinate = newCoordinate
        renumberWaypointsAndRebuildAdjacentSegments(affectedIndex: idx, wasRemoval: false)
    }

    private func renumberWaypointsAndRebuildAdjacentSegments(affectedIndex: Int, wasRemoval: Bool) {
        for i in 0..<waypoints.count {
            waypoints[i].order = i + 1
        }

        // Rebuild lead-in if index 0 was touched
        if affectedIndex == 0, let firstWp = waypoints.first {
            let start = leadInStartCoordinate ?? resolveActiveStartCoordinate()
            leadInStartCoordinate = start
            let oldLead = leadInSegment
            var newLead = buildStraightSegment(
                kind: .leadIn,
                startIndex: 0,
                endIndex: 1,
                startLabel: "Hiện tại",
                endLabel: "Điểm 1",
                from: start,
                to: firstWp.coordinate
            )
            newLead.customSpeedKmh = oldLead?.customSpeedKmh
            newLead.customVarianceKmh = oldLead?.customVarianceKmh
            newLead.pauseAtEnd = oldLead?.pauseAtEnd ?? false
            leadInSegment = newLead
            if isAutoRouting {
                fetchRoadGeometry(forSegmentID: newLead.id, from: start, to: firstWp.coordinate, alsoReverse: (loopMode == .pingPong && waypoints.count == 1))
            }
        }

        // Rebuild main segments cleanly preserving untouched segments' speeds/pauses where possible
        var newMains: [RouteSegment] = []
        for i in 0..<max(0, waypoints.count - 1) {
            let pA = waypoints[i].coordinate
            let pB = waypoints[i + 1].coordinate
            let existing = (i < mainSegments.count && !wasRemoval) ? mainSegments[i] : nil
            let isTouched = wasRemoval || (i == affectedIndex - 1) || (i == affectedIndex)

            if !isTouched, let kept = existing {
                newMains.append(kept)
            } else {
                var seg = buildStraightSegment(
                    kind: .main,
                    startIndex: i + 1,
                    endIndex: i + 2,
                    startLabel: "Điểm \(i + 1)",
                    endLabel: "Điểm \(i + 2)",
                    from: pA,
                    to: pB
                )
                if let kept = existing {
                    seg.customSpeedKmh = kept.customSpeedKmh
                    seg.customVarianceKmh = kept.customVarianceKmh
                    seg.pauseAtEnd = kept.pauseAtEnd
                }
                newMains.append(seg)
                if isAutoRouting {
                    fetchRoadGeometry(forSegmentID: seg.id, from: pA, to: pB, alsoReverse: (loopMode == .pingPong))
                }
            }
        }
        mainSegments = newMains

        if loopMode == .loop {
            rebuildLoopReturnSegment()
        } else {
            loopReturnSegment = nil
        }

        bumpRevisionAndRecalculate()
        persistState(immediate: true)
    }

    // MARK: - Clear / Complete / Load Saved Route

    func clearRoute() {
        stopTimer()
        let wasSimulating = isSimulating
        isSimulating = false
        isPaused = false
        pausedReason = nil
        isFollowingCamera = false
        currentSpeedKmh = globalBaseSpeedKmh

        if wasSimulating, let current = currentCoordinate {
            let loc = CLLocation(
                coordinate: current,
                altitude: simulationAltitude,
                horizontalAccuracy: RealismProfile.nextHorizontalAccuracy(),
                verticalAccuracy: RealismProfile.nextVerticalAccuracy(),
                timestamp: Date()
            )
            LocationSimulationManager.startSingleLocation(loc, enableDrift: true)
            persistedIsSingleSimulating = true
            persistedSingleCoord = current
            RouteKeepAlive.shared.start()
        } else {
            RouteKeepAlive.shared.stop()
        }

        resetRouteArraysAndCursors()
        persistState(immediate: true)
    }

    func completeRouteAndClear() {
        stopTimer()
        isSimulating = false
        isPaused = false
        pausedReason = nil
        isFollowingCamera = false
        currentSpeedKmh = globalBaseSpeedKmh

        let finalCoord = currentCoordinate ?? waypoints.last?.coordinate
        if let final = finalCoord {
            currentCoordinate = final
            let loc = CLLocation(
                coordinate: final,
                altitude: simulationAltitude,
                horizontalAccuracy: RealismProfile.nextHorizontalAccuracy(),
                verticalAccuracy: RealismProfile.nextVerticalAccuracy(),
                timestamp: Date()
            )
            LocationSimulationManager.startSingleLocation(loc, enableDrift: true)
            persistedIsSingleSimulating = true
            persistedSingleCoord = final
            persistedSingleTitle = "Điểm dừng cuối"
            RouteKeepAlive.shared.start()
        } else {
            RouteKeepAlive.shared.stop()
        }

        resetRouteArraysAndCursors()
        persistState(immediate: true)
    }

    func loadSavedRoute(_ saved: SavedRoute) {
        guard !saved.waypoints.isEmpty else { return }
        stopTimer()
        isSimulating = false
        isPaused = false
        pausedReason = nil
        isFollowingCamera = false
        RouteKeepAlive.shared.stop()

        routeGeneration &+= 1
        pendingDirectionsCount = 0

        isAutoRouting = saved.isAutoRouting
        loopMode = saved.loopMode
        waypointPauseMode = saved.waypointPauseMode
        globalBaseSpeedKmh = max(10.0, min(120.0, saved.globalBaseSpeedKmh))
        globalSpeedVarianceKmh = max(0.0, min(15.0, saved.globalSpeedVarianceKmh))
        currentSpeedKmh = globalBaseSpeedKmh

        let start = resolveActiveStartCoordinate()
        leadInStartCoordinate = start
        waypoints = saved.waypoints.enumerated().map { idx, c in
            RouteWaypoint(coordinate: c.clCoordinate, order: idx + 1)
        }

        if let first = waypoints.first {
            var lead = buildStraightSegment(
                kind: .leadIn,
                startIndex: 0,
                endIndex: 1,
                startLabel: "Hiện tại",
                endLabel: "Điểm 1",
                from: start,
                to: first.coordinate
            )
            if let preset = saved.leadInPreset {
                lead.customSpeedKmh = preset.customSpeedKmh
                lead.customVarianceKmh = preset.customVarianceKmh
                lead.pauseAtEnd = preset.pauseAtEnd
            }
            leadInSegment = lead
        } else {
            leadInSegment = nil
        }

        var loadedMains: [RouteSegment] = []
        for i in 0..<max(0, waypoints.count - 1) {
            var seg = buildStraightSegment(
                kind: .main,
                startIndex: i + 1,
                endIndex: i + 2,
                startLabel: "Điểm \(i + 1)",
                endLabel: "Điểm \(i + 2)",
                from: waypoints[i].coordinate,
                to: waypoints[i + 1].coordinate
            )
            if let preset = saved.segmentPresets.first(where: { $0.index == i }) {
                seg.customSpeedKmh = preset.customSpeedKmh
                seg.customVarianceKmh = preset.customVarianceKmh
                seg.pauseAtEnd = preset.pauseAtEnd
            }
            loadedMains.append(seg)
        }
        mainSegments = loadedMains

        if loopMode == .loop {
            rebuildLoopReturnSegment(preset: saved.loopReturnPreset)
        } else {
            loopReturnSegment = nil
        }

        if isAutoRouting {
            recalculateAllSegmentsRoadGeometry()
        } else {
            bumpRevisionAndRecalculate()
        }
        persistState(immediate: true)
    }

    func buildSavedRouteSnapshot(named name: String) -> SavedRoute? {
        guard !waypoints.isEmpty else { return nil }
        let leadPreset = leadInSegment.map {
            SavedSegmentPreset(
                isLeadIn: true,
                index: -1,
                customSpeedKmh: $0.customSpeedKmh,
                customVarianceKmh: $0.customVarianceKmh,
                pauseAtEnd: $0.pauseAtEnd
            )
        }
        let mainPresets = mainSegments.enumerated().map { idx, seg in
            SavedSegmentPreset(
                isLeadIn: false,
                index: idx,
                customSpeedKmh: seg.customSpeedKmh,
                customVarianceKmh: seg.customVarianceKmh,
                pauseAtEnd: seg.pauseAtEnd
            )
        }
        let retPreset = loopReturnSegment.map {
            SavedSegmentPreset(
                isLeadIn: false,
                index: 999,
                customSpeedKmh: $0.customSpeedKmh,
                customVarianceKmh: $0.customVarianceKmh,
                pauseAtEnd: $0.pauseAtEnd
            )
        }

        return SavedRoute(
            name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Tuyến đường mới" : name,
            waypoints: waypoints.map { CodableCoordinate($0.coordinate) },
            isAutoRouting: isAutoRouting,
            loopMode: loopMode,
            waypointPauseMode: waypointPauseMode,
            globalBaseSpeedKmh: globalBaseSpeedKmh,
            globalSpeedVarianceKmh: globalSpeedVarianceKmh,
            segmentPresets: mainPresets,
            leadInPreset: leadPreset,
            loopReturnPreset: retPreset
        )
    }

    private func resetRouteArraysAndCursors() {
        routeGeneration &+= 1
        pendingDirectionsCount = 0
        waypoints.removeAll()
        leadInStartCoordinate = nil
        leadInSegment = nil
        mainSegments.removeAll()
        loopReturnSegment = nil
        totalDistanceMeters = 0.0
        distanceCoveredMeters = 0.0
        progressPercent = 0.0
        activePlayPhase = .leadIn
        activeMainIndex = 0
        subSegmentIndex = 0
        distanceAlongSubSegment = 0.0
        hasFinishedLeadIn = false
        routeRevision = UUID()
        updateETA()
    }

    // MARK: - Mode Toggles & Speed Customization

    /// Toggles between Road (MKDirections) and Straight line, and recalculates ALL existing segments!
    func toggleAutoRouting() {
        isAutoRouting.toggle()
        recalculateAllSegmentsRoadGeometry()
        persistState(immediate: true)
    }

    func cycleLoopMode() {
        loopMode = loopMode.next()
        if loopMode == .loop {
            rebuildLoopReturnSegment()
        } else {
            loopReturnSegment = nil
        }

        if loopMode == .pingPong && isAutoRouting {
            // Ensure reverse road coordinates exist for one-way road accuracy
            fetchMissingReverseGeometries()
        }

        if isSimulating {
            // If currently on loopReturn and user switched away from loop, transition smoothly
            if activePlayPhase == .loopReturn && loopMode != .loop {
                activePlayPhase = .mainForward
                activeMainIndex = max(0, mainSegments.count - 1)
                subSegmentIndex = 0
                distanceAlongSubSegment = 0
            }
        }
        bumpRevisionAndRecalculate()
        persistState(immediate: true)
    }

    func toggleWaypointPauseMode() {
        waypointPauseMode = waypointPauseMode.toggled()
        if waypointPauseMode == .pauseAtEachPoint {
            NavixNotifier.requestPermissionIfNeeded()
        }
        persistState(immediate: true)
    }

    func setGlobalSpeedKmh(_ speed: Double) {
        let clamped = max(10.0, min(120.0, speed))
        globalBaseSpeedKmh = clamped
        if !isSimulating {
            currentSpeedKmh = clamped
        }
        updateETA()
        persistState(immediate: false)
    }

    func applySegmentSettings(
        segmentIDs: Set<UUID>,
        speedKmh: Double?,
        varianceKmh: Double?,
        pauseAtEnd: Bool?
    ) {
        guard !segmentIDs.isEmpty else { return }

        if var lead = leadInSegment, segmentIDs.contains(lead.id) {
            lead.customSpeedKmh = speedKmh
            lead.customVarianceKmh = varianceKmh
            if let pauseAtEnd { lead.pauseAtEnd = pauseAtEnd }
            leadInSegment = lead
        }

        for i in 0..<mainSegments.count {
            if segmentIDs.contains(mainSegments[i].id) {
                mainSegments[i].customSpeedKmh = speedKmh
                mainSegments[i].customVarianceKmh = varianceKmh
                if let pauseAtEnd { mainSegments[i].pauseAtEnd = pauseAtEnd }
            }
        }

        if var ret = loopReturnSegment, segmentIDs.contains(ret.id) {
            ret.customSpeedKmh = speedKmh
            ret.customVarianceKmh = varianceKmh
            if let pauseAtEnd { ret.pauseAtEnd = pauseAtEnd }
            loopReturnSegment = ret
        }

        if pauseAtEnd == true {
            NavixNotifier.requestPermissionIfNeeded()
        }

        updateETA()
        persistState(immediate: true)
    }

    // MARK: - Route Geometry & Non-Overlapping Loop Calculation

    private func recalculateAllSegmentsRoadGeometry() {
        routeGeneration &+= 1
        pendingDirectionsCount = 0

        if let lead = leadInSegment, let startCoord = leadInStartCoordinate, let firstWp = waypoints.first {
            if isAutoRouting {
                fetchRoadGeometry(
                    forSegmentID: lead.id,
                    from: startCoord,
                    to: firstWp.coordinate,
                    alsoReverse: (loopMode == .pingPong && waypoints.count == 1)
                )
            } else {
                var updated = lead
                updated.roadCoordinates = [startCoord, firstWp.coordinate]
                updated.reverseRoadCoordinates = [firstWp.coordinate, startCoord]
                updated.distanceMeters = distanceBetween(startCoord, firstWp.coordinate)
                leadInSegment = updated
            }
        }

        for i in 0..<mainSegments.count where i + 1 < waypoints.count {
            let fromC = waypoints[i].coordinate
            let toC = waypoints[i + 1].coordinate
            if isAutoRouting {
                fetchRoadGeometry(
                    forSegmentID: mainSegments[i].id,
                    from: fromC,
                    to: toC,
                    alsoReverse: (loopMode == .pingPong)
                )
            } else {
                mainSegments[i].roadCoordinates = [fromC, toC]
                mainSegments[i].reverseRoadCoordinates = [toC, fromC]
                mainSegments[i].distanceMeters = distanceBetween(fromC, toC)
            }
        }

        if loopMode == .loop {
            rebuildLoopReturnSegment()
        } else {
            loopReturnSegment = nil
        }

        bumpRevisionAndRecalculate()
    }

    private func fetchMissingReverseGeometries() {
        if waypoints.count == 1, let lead = leadInSegment, lead.reverseRoadCoordinates.isEmpty,
           let start = leadInStartCoordinate, let first = waypoints.first {
            fetchReverseOnly(forSegmentID: lead.id, from: first.coordinate, to: start)
        }
        for i in 0..<mainSegments.count where i + 1 < waypoints.count {
            if mainSegments[i].reverseRoadCoordinates.isEmpty {
                fetchReverseOnly(
                    forSegmentID: mainSegments[i].id,
                    from: waypoints[i + 1].coordinate,
                    to: waypoints[i].coordinate
                )
            }
        }
    }

    private func rebuildLoopReturnSegment(preset: SavedSegmentPreset? = nil) {
        guard !waypoints.isEmpty else {
            loopReturnSegment = nil
            return
        }

        let fromCoord: CLLocationCoordinate2D
        let toCoord: CLLocationCoordinate2D
        let startLabel: String
        let endLabel: String

        if waypoints.count >= 2, let last = waypoints.last, let first = waypoints.first {
            fromCoord = last.coordinate
            toCoord = first.coordinate
            startLabel = "Điểm \(last.order)"
            endLabel = "Điểm 1"
        } else if let first = waypoints.first, let start = leadInStartCoordinate {
            fromCoord = first.coordinate
            toCoord = start
            startLabel = "Điểm 1"
            endLabel = "Hiện tại"
        } else {
            loopReturnSegment = nil
            return
        }

        var ret = buildStraightSegment(
            kind: .loopReturn,
            startIndex: waypoints.count,
            endIndex: 1,
            startLabel: startLabel,
            endLabel: endLabel,
            from: fromCoord,
            to: toCoord
        )
        if let preset {
            ret.customSpeedKmh = preset.customSpeedKmh
            ret.customVarianceKmh = preset.customVarianceKmh
            ret.pauseAtEnd = preset.pauseAtEnd
        } else if let existing = loopReturnSegment {
            ret.customSpeedKmh = existing.customSpeedKmh
            ret.customVarianceKmh = existing.customVarianceKmh
            ret.pauseAtEnd = existing.pauseAtEnd
        }

        loopReturnSegment = ret
        if isAutoRouting {
            fetchNonOverlappingLoopReturn(segmentID: ret.id, from: fromCoord, to: toCoord)
        }
    }

    private func buildStraightSegment(
        kind: SegmentKind,
        startIndex: Int,
        endIndex: Int,
        startLabel: String,
        endLabel: String,
        from: CLLocationCoordinate2D,
        to: CLLocationCoordinate2D
    ) -> RouteSegment {
        RouteSegment(
            kind: kind,
            startIndex: startIndex,
            endIndex: endIndex,
            startLabel: startLabel,
            endLabel: endLabel,
            distanceMeters: distanceBetween(from, to),
            roadCoordinates: [from, to],
            reverseRoadCoordinates: [to, from]
        )
    }

    private func fetchRoadGeometry(
        forSegmentID segID: UUID,
        from startCoord: CLLocationCoordinate2D,
        to endCoord: CLLocationCoordinate2D,
        alsoReverse: Bool
    ) {
        let reqGen = routeGeneration
        pendingDirectionsCount += 1

        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: startCoord))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: endCoord))
        request.transportType = .automobile

        MKDirections(request: request).calculate { [weak self] response, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pendingDirectionsCount = max(0, self.pendingDirectionsCount - 1)
                guard self.routeGeneration == reqGen else { return }

                if let route = response?.routes.first, route.polyline.pointCount >= 2 {
                    var coords = [CLLocationCoordinate2D](repeating: CLLocationCoordinate2D(), count: route.polyline.pointCount)
                    route.polyline.getCoordinates(&coords, range: NSRange(location: 0, length: route.polyline.pointCount))
                    self.applyRoadGeometry(segmentID: segID, coords: coords, distance: route.distance, isReverse: false)
                }

                if alsoReverse {
                    self.fetchReverseOnly(forSegmentID: segID, from: endCoord, to: startCoord)
                }
            }
        }
    }

    private func fetchReverseOnly(
        forSegmentID segID: UUID,
        from startCoord: CLLocationCoordinate2D,
        to endCoord: CLLocationCoordinate2D
    ) {
        let reqGen = routeGeneration
        pendingDirectionsCount += 1

        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: startCoord))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: endCoord))
        request.transportType = .automobile

        MKDirections(request: request).calculate { [weak self] response, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pendingDirectionsCount = max(0, self.pendingDirectionsCount - 1)
                guard self.routeGeneration == reqGen else { return }

                if let route = response?.routes.first, route.polyline.pointCount >= 2 {
                    var coords = [CLLocationCoordinate2D](repeating: CLLocationCoordinate2D(), count: route.polyline.pointCount)
                    route.polyline.getCoordinates(&coords, range: NSRange(location: 0, length: route.polyline.pointCount))
                    self.applyRoadGeometry(segmentID: segID, coords: coords, distance: route.distance, isReverse: true)
                }
            }
        }
    }

    /// Requests alternate routes for N -> 1 and prefers the route with minimal overlap against existing forward roads.
    private func fetchNonOverlappingLoopReturn(
        segmentID segID: UUID,
        from startCoord: CLLocationCoordinate2D,
        to endCoord: CLLocationCoordinate2D
    ) {
        let reqGen = routeGeneration
        let existingSampled = sampleExistingForwardLocations()
        pendingDirectionsCount += 1

        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: startCoord))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: endCoord))
        request.transportType = .automobile
        request.requestsAlternateRoutes = true

        MKDirections(request: request).calculate { [weak self] response, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pendingDirectionsCount = max(0, self.pendingDirectionsCount - 1)
                guard self.routeGeneration == reqGen else { return }

                guard let routes = response?.routes, !routes.isEmpty else { return }

                var bestCoords: [CLLocationCoordinate2D] = []
                var bestDist: Double = .greatestFiniteMagnitude
                var bestOverlap: Double = 1.0

                for r in routes {
                    guard r.polyline.pointCount >= 2 else { continue }
                    var coords = [CLLocationCoordinate2D](repeating: CLLocationCoordinate2D(), count: r.polyline.pointCount)
                    r.polyline.getCoordinates(&coords, range: NSRange(location: 0, length: r.polyline.pointCount))
                    let score = self.overlapRatio(coords: coords, against: existingSampled)
                    if bestCoords.isEmpty || score < bestOverlap - 0.05 || (abs(score - bestOverlap) <= 0.05 && r.distance < bestDist) {
                        bestOverlap = score
                        bestCoords = coords
                        bestDist = r.distance
                    }
                }

                guard !bestCoords.isEmpty else { return }
                self.applyRoadGeometry(segmentID: segID, coords: bestCoords, distance: bestDist, isReverse: false)

                // If the best alternate route still overlaps >45% of the old path and distance >= 180m,
                // try one lateral perpendicular detour away from the route centroid.
                let directDist = self.distanceBetween(startCoord, endCoord)
                if bestOverlap > 0.45 && directDist >= 180.0 {
                    self.tryLateralDetourReturn(
                        segmentID: segID,
                        reqGen: reqGen,
                        from: startCoord,
                        to: endCoord,
                        baselineDistance: bestDist,
                        baselineOverlap: bestOverlap,
                        existingSampled: existingSampled
                    )
                }
            }
        }
    }

    private func tryLateralDetourReturn(
        segmentID: UUID,
        reqGen: UInt64,
        from: CLLocationCoordinate2D,
        to: CLLocationCoordinate2D,
        baselineDistance: Double,
        baselineOverlap: Double,
        existingSampled: [CLLocation]
    ) {
        let directDist = distanceBetween(from, to)
        let offsetMeters = min(650.0, max(90.0, directDist * 0.28))

        // Midpoint and unit perpendicular candidates (+90 deg and -90 deg)
        let mid = CLLocationCoordinate2D(
            latitude: (from.latitude + to.latitude) / 2.0,
            longitude: (from.longitude + to.longitude) / 2.0
        )
        let bearing = calculateBearing(from: from, to: to)
        let candA = offsetCoordinate(from: mid, distanceMeters: offsetMeters, bearingDegrees: (bearing + 90.0).truncatingRemainder(dividingBy: 360.0))
        let candB = offsetCoordinate(from: mid, distanceMeters: offsetMeters, bearingDegrees: (bearing + 270.0).truncatingRemainder(dividingBy: 360.0))

        // Pick the side farther away from existing route centroid
        let viaCoord: CLLocationCoordinate2D
        if let centroid = averageCoordinate(of: existingSampled) {
            viaCoord = distanceBetween(candA, centroid) >= distanceBetween(candB, centroid) ? candA : candB
        } else {
            viaCoord = candA
        }

        let req1 = MKDirections.Request()
        req1.source = MKMapItem(placemark: MKPlacemark(coordinate: from))
        req1.destination = MKMapItem(placemark: MKPlacemark(coordinate: viaCoord))
        req1.transportType = .automobile

        let req2 = MKDirections.Request()
        req2.source = MKMapItem(placemark: MKPlacemark(coordinate: viaCoord))
        req2.destination = MKMapItem(placemark: MKPlacemark(coordinate: to))
        req2.transportType = .automobile

        pendingDirectionsCount += 1
        MKDirections(request: req1).calculate { [weak self] res1, _ in
            MKDirections(request: req2).calculate { [weak self] res2, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.pendingDirectionsCount = max(0, self.pendingDirectionsCount - 1)
                    guard self.routeGeneration == reqGen else { return }
                    guard let r1 = res1?.routes.first, r1.polyline.pointCount >= 2,
                          let r2 = res2?.routes.first, r2.polyline.pointCount >= 2 else { return }

                    let totalDist = r1.distance + r2.distance
                    guard totalDist <= baselineDistance * 1.85 else { return }

                    var c1 = [CLLocationCoordinate2D](repeating: CLLocationCoordinate2D(), count: r1.polyline.pointCount)
                    r1.polyline.getCoordinates(&c1, range: NSRange(location: 0, length: r1.polyline.pointCount))
                    var c2 = [CLLocationCoordinate2D](repeating: CLLocationCoordinate2D(), count: r2.polyline.pointCount)
                    r2.polyline.getCoordinates(&c2, range: NSRange(location: 0, length: r2.polyline.pointCount))

                    let stitched = c1 + Array(c2.dropFirst())
                    let score = self.overlapRatio(coords: stitched, against: existingSampled)
                    if score < baselineOverlap - 0.15 {
                        self.applyRoadGeometry(segmentID: segmentID, coords: stitched, distance: totalDist, isReverse: false)
                    }
                }
            }
        }
    }

    private func applyRoadGeometry(
        segmentID: UUID,
        coords: [CLLocationCoordinate2D],
        distance: Double,
        isReverse: Bool
    ) {
        if var lead = leadInSegment, lead.id == segmentID {
            if isReverse {
                lead.reverseRoadCoordinates = coords
            } else {
                lead.roadCoordinates = coords
                lead.distanceMeters = distance
                lead.isSharpTurn = containsSharpTurn(in: coords)
            }
            leadInSegment = lead
            bumpRevisionAndRecalculate()
            persistState(immediate: false)
            return
        }

        if let idx = mainSegments.firstIndex(where: { $0.id == segmentID }) {
            if isReverse {
                mainSegments[idx].reverseRoadCoordinates = coords
            } else {
                mainSegments[idx].roadCoordinates = coords
                mainSegments[idx].distanceMeters = distance
                mainSegments[idx].isSharpTurn = containsSharpTurn(in: coords)
            }
            bumpRevisionAndRecalculate()
            persistState(immediate: false)
            return
        }

        if var ret = loopReturnSegment, ret.id == segmentID, !isReverse {
            ret.roadCoordinates = coords
            ret.distanceMeters = distance
            ret.isSharpTurn = containsSharpTurn(in: coords)
            loopReturnSegment = ret
            bumpRevisionAndRecalculate()
            persistState(immediate: false)
        }
    }

    private func bumpRevisionAndRecalculate() {
        recalculateTotals()
        updateETA()
        routeRevision = UUID()
    }

    func recalculateTotals() {
        var total: Double = 0.0
        if let lead = leadInSegment {
            total += lead.distanceMeters
        }
        for i in 0..<mainSegments.count {
            var seg = mainSegments[i]
            var sharp = containsSharpTurn(in: seg.roadCoordinates)
            if !sharp && i > 0 {
                let prevCoords = mainSegments[i - 1].roadCoordinates
                if prevCoords.count >= 2 && seg.roadCoordinates.count >= 2 {
                    let b1 = calculateBearing(from: prevCoords[prevCoords.count - 2], to: prevCoords[prevCoords.count - 1])
                    let b2 = calculateBearing(from: seg.roadCoordinates[0], to: seg.roadCoordinates[1])
                    var diff = abs(b2 - b1)
                    if diff > 180.0 { diff = 360.0 - diff }
                    if diff >= 35.0 { sharp = true }
                }
            }
            seg.isSharpTurn = sharp
            mainSegments[i] = seg
            total += seg.distanceMeters
        }
        if loopMode == .loop, let ret = loopReturnSegment {
            total += ret.distanceMeters
        }
        totalDistanceMeters = total
    }

    // MARK: - Simulation Control

    func startSimulation() {
        guard !waypoints.isEmpty else { return }
        if isPaused {
            resumeSimulation()
            return
        }

        // Refresh lead-in start if user moved or faked somewhere else before pressing Start
        refreshLeadInFromCurrentPosition(force: false)

        if waypointPauseMode == .pauseAtEachPoint || displaySegments.contains(where: { $0.pauseAtEnd }) {
            NavixNotifier.requestPermissionIfNeeded()
        }

        hasFinishedLeadIn = false
        subSegmentIndex = 0
        distanceAlongSubSegment = 0.0
        distanceCoveredMeters = 0.0
        currentLateralOffset = 0.0
        pausedReason = nil
        isFollowingCamera = true

        if leadInSegment != nil {
            activePlayPhase = .leadIn
            activeMainIndex = 0
        } else {
            activePlayPhase = .mainForward
            activeMainIndex = 0
        }

        let startSeg = currentActiveSegment()
        currentSpeedKmh = startSeg?.customSpeedKmh ?? globalBaseSpeedKmh
        isSimulating = true
        isPaused = false
        persistedMode = .route
        persistedIsSingleSimulating = false
        lastDispatchedCoordinate = nil
        hasValidCourse = false

        let initCoords = currentActiveCoordinates()
        if initCoords.count >= 2, distanceBetween(initCoords[0], initCoords[1]) >= 0.5 {
            currentCourse = calculateBearing(from: initCoords[0], to: initCoords[1])
            hasValidCourse = true
        } else {
            currentCourse = 0.0
        }

        if let initialCoord = initCoords.first ?? leadInStartCoordinate ?? waypoints.first?.coordinate {
            currentCoordinate = initialCoord
            lastDispatchedCoordinate = initialCoord
            sendSimulatedLocation(coordinate: initialCoord, course: -1.0, speed: 0.0)
        }

        startTimer()
        updateETA()
        RouteKeepAlive.shared.start()
        persistState(immediate: true)
    }

    func pauseSimulation(reason: String? = nil) {
        guard isSimulating, !isPaused else { return }
        isPaused = true
        pausedReason = reason
        stopTimer()
        if let cur = currentCoordinate {
            sendSimulatedLocation(coordinate: cur, course: -1.0, speed: 0.0)
        }
        RouteKeepAlive.shared.stop()
        persistState(immediate: true)
    }

    func resumeSimulation() {
        guard isSimulating, isPaused else { return }
        isPaused = false
        pausedReason = nil
        startTimer()
        RouteKeepAlive.shared.start()
        persistState(immediate: true)
    }

    /// Called ONLY when user taps the master "Dừng GPS" button.
    func stopSimulation() {
        stopTimer()
        isSimulating = false
        isPaused = false
        pausedReason = nil
        isFollowingCamera = false
        distanceCoveredMeters = 0.0
        progressPercent = 0.0
        activePlayPhase = .leadIn
        activeMainIndex = 0
        subSegmentIndex = 0
        distanceAlongSubSegment = 0.0
        hasFinishedLeadIn = false
        currentCoordinate = nil
        currentCourse = 0.0
        lastDispatchedCoordinate = nil
        hasValidCourse = false
        persistedIsSingleSimulating = false
        persistedSingleCoord = nil
        updateETA()
        LocationSimulationManager.stopSimulation()
        RouteKeepAlive.shared.stop()
        persistState(immediate: true)
    }

    func finishRouteAtDestination(at coord: CLLocationCoordinate2D? = nil) {
        stopTimer()
        isSimulating = false
        isPaused = false
        pausedReason = nil
        isFollowingCamera = false
        currentSpeedKmh = 0.0
        progressPercent = 1.0
        distanceCoveredMeters = totalDistanceMeters
        lastDispatchedCoordinate = nil
        hasValidCourse = false

        if let destination = coord ?? waypoints.last?.coordinate {
            currentCoordinate = destination
            let destLoc = CLLocation(
                coordinate: destination,
                altitude: simulationAltitude,
                horizontalAccuracy: RealismProfile.nextHorizontalAccuracy(),
                verticalAccuracy: RealismProfile.nextVerticalAccuracy(),
                timestamp: Date()
            )
            LocationSimulationManager.startSingleLocation(destLoc, enableDrift: true)
            persistedIsSingleSimulating = true
            persistedSingleCoord = destination
        }
        updateETA()
        RouteKeepAlive.shared.start()
        persistState(immediate: true)
    }

    // MARK: - Timer & Movement Tick (MainActor, Zero Race)

    private func startTimer() {
        stopTimer()
        let newTimer = DispatchSource.makeTimerSource(queue: .main)
        newTimer.schedule(deadline: .now() + tickIntervalSeconds, repeating: tickIntervalSeconds)
        newTimer.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                self?.simulationTick()
            }
        }
        newTimer.resume()
        self.timer = newTimer
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
    }

    private func currentActiveSegment() -> RouteSegment? {
        switch activePlayPhase {
        case .leadIn, .leadInBackward:
            return leadInSegment
        case .mainForward, .mainBackward:
            guard activeMainIndex >= 0, activeMainIndex < mainSegments.count else { return nil }
            return mainSegments[activeMainIndex]
        case .loopReturn:
            return loopReturnSegment
        }
    }

    private func currentActiveCoordinates() -> [CLLocationCoordinate2D] {
        guard let seg = currentActiveSegment() else { return [] }
        switch activePlayPhase {
        case .leadIn, .mainForward, .loopReturn:
            return seg.roadCoordinates
        case .leadInBackward, .mainBackward:
            return seg.effectiveReverseCoordinates
        }
    }

    private func simulationTick() {
        guard isSimulating, !isPaused else { return }
        guard let curSeg = currentActiveSegment() else {
            finishRouteAtDestination()
            return
        }

        let roadCoords = currentActiveCoordinates()
        guard roadCoords.count >= 2 else {
            finishRouteAtDestination()
            return
        }

        let baseSpeed = curSeg.customSpeedKmh ?? globalBaseSpeedKmh
        let variance = curSeg.customVarianceKmh ?? globalSpeedVarianceKmh

        // 40m cumulative lookahead corner deceleration
        let cornerFactor = upcomingCornerFactor(
            in: roadCoords,
            subIdx: subSegmentIndex,
            distAlong: distanceAlongSubSegment
        )

        let targetSpeed = max(5.0, baseSpeed * cornerFactor)
        let targetVariance = variance * cornerFactor

        let deltaV = Double.random(in: -1.2...1.2)
        var newSpeed = currentSpeedKmh + deltaV
        let minV = max(3.0, targetSpeed - targetVariance)
        let maxV = targetSpeed + targetVariance
        newSpeed = max(minV, min(maxV, newSpeed))

        let speedMps = newSpeed / 3.6
        let stepDist = speedMps * tickIntervalSeconds

        advanceAlongRoad(stepDist, speedKmh: newSpeed, speedMps: speedMps)
    }

    private func advanceAlongRoad(_ stepDistance: Double, speedKmh: Double, speedMps: Double) {
        var remainingStep = stepDistance
        distanceCoveredMeters += stepDistance

        while remainingStep > 0 {
            let roadCoords = currentActiveCoordinates()
            guard roadCoords.count >= 2 else {
                finishRouteAtDestination()
                return
            }

            if subSegmentIndex >= roadCoords.count - 1 {
                let pausedOrFinished = handleCompletedCurrentLeg(lastCoord: roadCoords.last)
                if pausedOrFinished {
                    return
                }
                continue
            }

            let pA = roadCoords[subSegmentIndex]
            let pB = roadCoords[subSegmentIndex + 1]
            let subDist = distanceBetween(pA, pB)
            let needed = max(0.1, subDist - distanceAlongSubSegment)

            if remainingStep >= needed {
                remainingStep -= needed
                distanceAlongSubSegment = 0.0
                subSegmentIndex += 1
            } else {
                distanceAlongSubSegment += remainingStep
                remainingStep = 0.0
            }
        }

        let roadCoords = currentActiveCoordinates()
        guard roadCoords.count >= 2 else { return }
        let safeIdx = min(subSegmentIndex, max(0, roadCoords.count - 2))
        let pA = roadCoords[safeIdx]
        let pB = roadCoords[safeIdx + 1]
        let subDist = max(0.1, distanceBetween(pA, pB))
        let fraction = min(1.0, max(0.0, distanceAlongSubSegment / subDist))

        if subDist >= 10.0 {
            let targetDrift = Double.random(in: -1.1...1.1)
            currentLateralOffset = max(-1.1, min(1.1, (currentLateralOffset * 0.85) + (targetDrift * 0.15)))
        } else {
            currentLateralOffset *= 0.5
        }

        let computedCoord = computeInterpolatedCoordinate(
            from: pA,
            to: pB,
            fraction: fraction,
            lateralOffsetMeters: currentLateralOffset
        )

        let rawBearing: Double
        let actualSpeedMps: Double
        if let prev = lastDispatchedCoordinate {
            let movedMeters = distanceBetween(prev, computedCoord)
            if movedMeters >= 0.8 {
                rawBearing = calculateBearing(from: prev, to: computedCoord)
                actualSpeedMps = max(0.5, min(speedMps * 1.35, movedMeters / tickIntervalSeconds))
            } else {
                rawBearing = calculateBearing(from: pA, to: pB)
                actualSpeedMps = speedMps
            }
        } else {
            rawBearing = calculateBearing(from: pA, to: pB)
            actualSpeedMps = speedMps
        }

        let smoothedBearing: Double
        if hasValidCourse {
            smoothedBearing = smoothBearing(from: currentCourse, to: rawBearing, alpha: 0.42)
        } else {
            smoothedBearing = rawBearing
            hasValidCourse = true
        }

        lastDispatchedCoordinate = computedCoord
        currentSpeedKmh = speedKmh
        currentCoordinate = computedCoord
        currentCourse = smoothedBearing
        sendSimulatedLocation(coordinate: computedCoord, course: smoothedBearing, speed: actualSpeedMps)

        if activeLapTotalDistanceMeters > 0 {
            progressPercent = min(1.0, distanceCoveredMeters / activeLapTotalDistanceMeters)
        }
        updateETA()

        tickSaveCounter += 1
        if tickSaveCounter >= 3 {
            tickSaveCounter = 0
            persistState(immediate: false)
        }
    }

    /// Transitions cleanly to next leg (handling normal, pingPong, loop, and waypoint pauses).
    /// Returns `true` if simulation stopped/paused at the arrived waypoint.
    private func handleCompletedCurrentLeg(lastCoord: CLLocationCoordinate2D?) -> Bool {
        let completedSeg = currentActiveSegment()
        let arrivedCoord = lastCoord ?? currentCoordinate
        let arrivedLabel: String

        switch activePlayPhase {
        case .leadIn:
            hasFinishedLeadIn = true
            arrivedLabel = "Điểm 1"

            if !mainSegments.isEmpty {
                activePlayPhase = .mainForward
                activeMainIndex = 0
                subSegmentIndex = 0
                distanceAlongSubSegment = 0.0
            } else {
                // Single destination waypoint (N == 1)
                switch loopMode {
                case .normal:
                    finishRouteAtDestination(at: arrivedCoord)
                    return true
                case .pingPong:
                    activePlayPhase = .leadInBackward
                    subSegmentIndex = 0
                    distanceAlongSubSegment = 0.0
                    distanceCoveredMeters = 0.0
                case .loop:
                    if loopReturnSegment != nil {
                        activePlayPhase = .loopReturn
                    } else {
                        activePlayPhase = .leadIn
                    }
                    subSegmentIndex = 0
                    distanceAlongSubSegment = 0.0
                }
            }

        case .leadInBackward:
            arrivedLabel = "Điểm xuất phát"
            activePlayPhase = .leadIn
            subSegmentIndex = 0
            distanceAlongSubSegment = 0.0
            distanceCoveredMeters = 0.0

        case .mainForward:
            arrivedLabel = "Điểm \(activeMainIndex + 2)"
            if activeMainIndex + 1 < mainSegments.count {
                activeMainIndex += 1
                subSegmentIndex = 0
                distanceAlongSubSegment = 0.0
            } else {
                // Reached Điểm N
                switch loopMode {
                case .normal:
                    finishRouteAtDestination(at: arrivedCoord)
                    return true
                case .pingPong:
                    activePlayPhase = .mainBackward
                    activeMainIndex = max(0, mainSegments.count - 1)
                    subSegmentIndex = 0
                    distanceAlongSubSegment = 0.0
                    distanceCoveredMeters = 0.0
                case .loop:
                    if loopReturnSegment != nil {
                        activePlayPhase = .loopReturn
                    } else {
                        activePlayPhase = .mainForward
                        activeMainIndex = 0
                        distanceCoveredMeters = 0.0
                    }
                    subSegmentIndex = 0
                    distanceAlongSubSegment = 0.0
                }
            }

        case .mainBackward:
            arrivedLabel = "Điểm \(activeMainIndex + 1)"
            if activeMainIndex - 1 >= 0 {
                activeMainIndex -= 1
                subSegmentIndex = 0
                distanceAlongSubSegment = 0.0
            } else {
                // Arrived back at Điểm 1 -> flip forward
                activePlayPhase = .mainForward
                activeMainIndex = 0
                subSegmentIndex = 0
                distanceAlongSubSegment = 0.0
                distanceCoveredMeters = 0.0
            }

        case .loopReturn:
            arrivedLabel = waypoints.count >= 2 ? "Điểm 1" : "Điểm xuất phát"
            if mainSegments.isEmpty {
                activePlayPhase = .leadIn
            } else {
                activePlayPhase = .mainForward
                activeMainIndex = 0
            }
            subSegmentIndex = 0
            distanceAlongSubSegment = 0.0
            distanceCoveredMeters = 0.0
        }

        // Check whether to pause at the arrived waypoint
        let segmentRequestsPause = completedSeg?.pauseAtEnd ?? false
        let shouldPause = (waypointPauseMode == .pauseAtEachPoint) ||
            (waypointPauseMode == .continuous && segmentRequestsPause)

        if shouldPause, let pinCoord = arrivedCoord {
            currentCoordinate = pinCoord
            currentSpeedKmh = 0.0
            pauseSimulation(reason: "Đang tạm dừng tại \(arrivedLabel)")
            NavixNotifier.notifyBackgroundPause(atWaypointLabel: arrivedLabel)
            return true
        }

        persistState(immediate: false)
        return false
    }

    private func sendSimulatedLocation(coordinate: CLLocationCoordinate2D, course: Double, speed: Double) {
        let location = CLLocation(
            coordinate: coordinate,
            altitude: simulationAltitude,
            horizontalAccuracy: 4.0,
            verticalAccuracy: 4.0,
            course: course,
            speed: speed,
            timestamp: Date()
        )
        LocationSimulationManager.updateRouteLocation(location)
    }

    // MARK: - 40m Lookahead Corner Detection

    private func upcomingCornerFactor(
        in roadCoords: [CLLocationCoordinate2D],
        subIdx: Int,
        distAlong: Double
    ) -> Double {
        guard roadCoords.count >= 3, subIdx < roadCoords.count - 1 else { return 1.0 }

        let firstSegLen = distanceBetween(roadCoords[subIdx], roadCoords[subIdx + 1])
        var accumulatedDist = max(0.0, firstSegLen - distAlong)
        var vertexIdx = subIdx + 1
        var minFactor = 1.0

        while accumulatedDist <= cornerLookaheadMeters && vertexIdx + 1 < roadCoords.count {
            let p0 = roadCoords[vertexIdx - 1]
            let p1 = roadCoords[vertexIdx]
            let p2 = roadCoords[vertexIdx + 1]

            // Skip micro-segments < 2m to avoid noisy bearing jumps on dense polylines
            if distanceBetween(p0, p1) >= 2.0 && distanceBetween(p1, p2) >= 2.0 {
                let b1 = calculateBearing(from: p0, to: p1)
                let b2 = calculateBearing(from: p1, to: p2)
                var diff = abs(b2 - b1)
                if diff > 180.0 { diff = 360.0 - diff }
                if diff >= 35.0 {
                    let factor = 0.4 + (0.6 * (accumulatedDist / cornerLookaheadMeters))
                    minFactor = min(minFactor, factor)
                }
            }

            accumulatedDist += distanceBetween(p1, p2)
            vertexIdx += 1
        }

        return minFactor
    }

    private func containsSharpTurn(in coords: [CLLocationCoordinate2D]) -> Bool {
        guard coords.count >= 3 else { return false }
        for i in 1..<(coords.count - 1) {
            if distanceBetween(coords[i - 1], coords[i]) < 3.0 || distanceBetween(coords[i], coords[i + 1]) < 3.0 {
                continue
            }
            let b1 = calculateBearing(from: coords[i - 1], to: coords[i])
            let b2 = calculateBearing(from: coords[i], to: coords[i + 1])
            var diff = abs(b2 - b1)
            if diff > 180.0 { diff = 360.0 - diff }
            if diff >= 35.0 { return true }
        }
        return false
    }

    // MARK: - Overlap Scoring & Geodesic Math

    private func sampleExistingForwardLocations() -> [CLLocation] {
        var coords: [CLLocationCoordinate2D] = []
        if let lead = leadInSegment {
            coords.append(contentsOf: lead.roadCoordinates)
        }
        for seg in mainSegments {
            coords.append(contentsOf: seg.roadCoordinates)
        }
        return downsampleCoordinates(coords, minSpacingMeters: 15.0).map {
            CLLocation(latitude: $0.latitude, longitude: $0.longitude)
        }
    }

    private func overlapRatio(coords: [CLLocationCoordinate2D], against existing: [CLLocation]) -> Double {
        guard !existing.isEmpty, coords.count >= 2 else { return 0.0 }
        let sampled = downsampleCoordinates(coords, minSpacingMeters: 15.0)
        // Trim first & last 40m around shared endpoints
        guard sampled.count > 4 else { return 0.0 }
        let interior = sampled.dropFirst(2).dropLast(2)
        guard !interior.isEmpty else { return 0.0 }

        var overlapped = 0
        for c in interior {
            let loc = CLLocation(latitude: c.latitude, longitude: c.longitude)
            if existing.contains(where: { $0.distance(from: loc) < 25.0 }) {
                overlapped += 1
            }
        }
        return Double(overlapped) / Double(interior.count)
    }

    private func downsampleCoordinates(_ coords: [CLLocationCoordinate2D], minSpacingMeters: Double) -> [CLLocationCoordinate2D] {
        guard let first = coords.first else { return [] }
        var result = [first]
        var lastKept = first
        for c in coords.dropFirst() {
            if distanceBetween(lastKept, c) >= minSpacingMeters {
                result.append(c)
                lastKept = c
            }
        }
        return result
    }

    private func averageCoordinate(of locations: [CLLocation]) -> CLLocationCoordinate2D? {
        guard !locations.isEmpty else { return nil }
        let sumLat = locations.reduce(0.0) { $0 + $1.coordinate.latitude }
        let sumLon = locations.reduce(0.0) { $0 + $1.coordinate.longitude }
        return CLLocationCoordinate2D(
            latitude: sumLat / Double(locations.count),
            longitude: sumLon / Double(locations.count)
        )
    }

    private var activeLapTotalDistanceMeters: Double {
        let mainTotal = mainSegments.reduce(0.0) { $0 + $1.distanceMeters }
        switch activePlayPhase {
        case .leadInBackward:
            return leadInSegment?.distanceMeters ?? 0.0
        case .mainBackward:
            return mainTotal
        case .mainForward, .loopReturn:
            if hasFinishedLeadIn {
                let retDist = (loopMode == .loop) ? (loopReturnSegment?.distanceMeters ?? 0.0) : 0.0
                return mainTotal + retDist
            }
            return totalDistanceMeters
        case .leadIn:
            return totalDistanceMeters
        }
    }

    // MARK: - ETA

    func updateETA() {
        let referenceTotal = isSimulating ? activeLapTotalDistanceMeters : totalDistanceMeters
        guard referenceTotal > 0 else {
            etaFormattedDuration = "--"
            etaArrivalTimeString = "--:--"
            etaRemainingSeconds = 0.0
            return
        }

        let remainingDistance = max(0.0, referenceTotal - distanceCoveredMeters)
        if remainingDistance <= 0 {
            etaFormattedDuration = "0s"
            etaArrivalTimeString = "Đã đến"
            etaRemainingSeconds = 0.0
            return
        }

        let effectiveSpeedKmh = (isSimulating && currentSpeedKmh >= 5.0) ? currentSpeedKmh : globalBaseSpeedKmh
        let spdMps = max(2.5, effectiveSpeedKmh / 3.6)
        let remainingSeconds = remainingDistance / spdMps
        etaRemainingSeconds = remainingSeconds

        let totalSecs = Int(remainingSeconds)
        let hours = totalSecs / 3600
        let minutes = (totalSecs % 3600) / 60
        let seconds = totalSecs % 60

        if hours > 0 {
            etaFormattedDuration = "\(hours)h \(minutes)p"
        } else if minutes > 0 {
            etaFormattedDuration = "\(minutes)p \(seconds)s"
        } else {
            etaFormattedDuration = "\(seconds)s"
        }

        let arrivalDate = Date().addingTimeInterval(remainingSeconds)
        etaArrivalTimeString = Self.arrivalDateFormatter.string(from: arrivalDate)
    }

    // MARK: - Crash Recovery Persistence

    func persistState(immediate: Bool) {
        let snapshot = NavixStateSnapshot(
            savedAt: Date(),
            mode: persistedMode,
            singlePointCoordinate: persistedSingleCoord.map { CodableCoordinate($0) },
            singlePointTitle: persistedSingleTitle,
            isSinglePointSimulating: persistedIsSingleSimulating,
            altitudeMeters: simulationAltitude,
            leadInStartCoordinate: leadInStartCoordinate.map { CodableCoordinate($0) },
            waypoints: waypoints,
            leadInSegment: leadInSegment,
            mainSegments: mainSegments,
            loopReturnSegment: loopReturnSegment,
            isAutoRouting: isAutoRouting,
            loopMode: loopMode,
            waypointPauseMode: waypointPauseMode,
            globalBaseSpeedKmh: globalBaseSpeedKmh,
            globalSpeedVarianceKmh: globalSpeedVarianceKmh,
            isFollowCameraEnabled: isFollowingCamera,
            isSimulating: isSimulating,
            isPaused: isPaused,
            pausedReason: pausedReason,
            playPhase: activePlayPhase,
            activeMainIndex: activeMainIndex,
            subSegmentIndex: subSegmentIndex,
            distanceAlongSubSegment: distanceAlongSubSegment,
            distanceCoveredMeters: distanceCoveredMeters,
            currentCoordinate: currentCoordinate.map { CodableCoordinate($0) },
            currentCourse: currentCourse,
            currentSpeedKmh: currentSpeedKmh,
            hasFinishedLeadIn: hasFinishedLeadIn
        )

        if immediate {
            NavixStateStore.shared.saveImmediate(snapshot)
        } else {
            NavixStateStore.shared.saveDebounced(snapshot)
        }
    }

    @discardableResult
    func restoreFromSavedSnapshotIfAvailable() -> NavixStateSnapshot? {
        guard let snap = NavixStateStore.shared.loadSnapshot(), snap.hasMeaningfulState else {
            return nil
        }

        persistedMode = snap.mode
        persistedSingleCoord = snap.singlePointCoordinate?.clCoordinate
        persistedSingleTitle = snap.singlePointTitle
        persistedIsSingleSimulating = snap.isSinglePointSimulating
        simulationAltitude = snap.altitudeMeters

        leadInStartCoordinate = snap.leadInStartCoordinate?.clCoordinate
        waypoints = snap.waypoints
        leadInSegment = snap.leadInSegment
        mainSegments = snap.mainSegments
        loopReturnSegment = snap.loopReturnSegment

        isAutoRouting = snap.isAutoRouting
        loopMode = snap.loopMode
        waypointPauseMode = snap.waypointPauseMode
        globalBaseSpeedKmh = max(10.0, min(120.0, snap.globalBaseSpeedKmh))
        globalSpeedVarianceKmh = max(0.0, min(15.0, snap.globalSpeedVarianceKmh))
        isFollowingCamera = snap.isFollowCameraEnabled

        activePlayPhase = snap.playPhase
        activeMainIndex = snap.activeMainIndex
        subSegmentIndex = snap.subSegmentIndex
        distanceAlongSubSegment = snap.distanceAlongSubSegment
        distanceCoveredMeters = snap.distanceCoveredMeters
        currentCoordinate = snap.currentCoordinate?.clCoordinate
        currentCourse = snap.currentCourse
        currentSpeedKmh = snap.currentSpeedKmh > 0 ? snap.currentSpeedKmh : globalBaseSpeedKmh
        hasFinishedLeadIn = snap.hasFinishedLeadIn

        if snap.isSimulating || snap.isPaused {
            // Re-pin last coordinate safely in paused state so user can resume cleanly
            isSimulating = true
            isPaused = true
            pausedReason = snap.pausedReason ?? "Đã khôi phục phiên trước — Bấm Tiếp tục để chạy"
            if let cur = currentCoordinate {
                sendSimulatedLocation(coordinate: cur, course: -1.0, speed: 0.0)
            }
            didRestoreFromCrash = true
        } else if snap.isSinglePointSimulating, let single = snap.singlePointCoordinate?.clCoordinate {
            let loc = CLLocation(
                coordinate: single,
                altitude: snap.altitudeMeters,
                horizontalAccuracy: 4.0,
                verticalAccuracy: 4.0,
                timestamp: Date()
            )
            LocationSimulationManager.startSingleLocation(loc)
            currentCoordinate = single
            didRestoreFromCrash = true
        } else if !waypoints.isEmpty {
            didRestoreFromCrash = true
        }

        bumpRevisionAndRecalculate()
        if totalDistanceMeters > 0 {
            progressPercent = min(1.0, distanceCoveredMeters / totalDistanceMeters)
        }
        return snap
    }

    // MARK: - Geodesic Helpers

    private func distanceBetween(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        CLLocation(latitude: a.latitude, longitude: a.longitude)
            .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
    }

    private func computeInterpolatedCoordinate(
        from: CLLocationCoordinate2D,
        to: CLLocationCoordinate2D,
        fraction: Double,
        lateralOffsetMeters: Double
    ) -> CLLocationCoordinate2D {
        let lat1 = from.latitude * .pi / 180.0
        let lon1 = from.longitude * .pi / 180.0
        let lat2 = to.latitude * .pi / 180.0
        let lon2 = to.longitude * .pi / 180.0

        let avgLat = (lat1 + lat2) / 2.0
        let dx = (lon2 - lon1) * cos(avgLat) * earthRadiusMeters
        let dy = (lat2 - lat1) * earthRadiusMeters
        let len = sqrt(dx * dx + dy * dy)
        if len == 0 { return from }

        let tx = dx / len
        let ty = dy / len
        let nx = -ty
        let ny = tx

        let px = fraction * dx + lateralOffsetMeters * nx
        let py = fraction * dy + lateralOffsetMeters * ny

        let resultLat = (lat1 + (py / earthRadiusMeters)) * 180.0 / .pi
        let resultLon = (lon1 + (px / (earthRadiusMeters * cos(avgLat)))) * 180.0 / .pi
        return CLLocationCoordinate2D(latitude: resultLat, longitude: resultLon)
    }

    private func offsetCoordinate(
        from: CLLocationCoordinate2D,
        distanceMeters: Double,
        bearingDegrees: Double
    ) -> CLLocationCoordinate2D {
        let lat1 = from.latitude * .pi / 180.0
        let lon1 = from.longitude * .pi / 180.0
        let brng = bearingDegrees * .pi / 180.0
        let angDist = distanceMeters / earthRadiusMeters

        let lat2 = asin(sin(lat1) * cos(angDist) + cos(lat1) * sin(angDist) * cos(brng))
        let lon2 = lon1 + atan2(sin(brng) * sin(angDist) * cos(lat1), cos(angDist) - sin(lat1) * sin(lat2))
        return CLLocationCoordinate2D(latitude: lat2 * 180.0 / .pi, longitude: lon2 * 180.0 / .pi)
    }

    private func calculateBearing(from: CLLocationCoordinate2D, to: CLLocationCoordinate2D) -> Double {
        let lat1 = from.latitude * .pi / 180.0
        let lon1 = from.longitude * .pi / 180.0
        let lat2 = to.latitude * .pi / 180.0
        let lon2 = to.longitude * .pi / 180.0

        let dLon = lon2 - lon1
        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        let degrees = atan2(y, x) * 180.0 / .pi
        return (degrees + 360.0).truncatingRemainder(dividingBy: 360.0)
    }

    private func smoothBearing(from current: Double, to target: Double, alpha: Double) -> Double {
        let diff = ((target - current + 540.0).truncatingRemainder(dividingBy: 360.0)) - 180.0
        let next = current + diff * alpha
        return (next + 360.0).truncatingRemainder(dividingBy: 360.0)
    }
}

// MARK: - Background Audio Keep-Alive for 24/7 Route Simulation

@MainActor
final class RouteKeepAlive: NSObject {
    static let shared = RouteKeepAlive()

    private var engine = AVAudioEngine()
    private var player = AVAudioPlayerNode()
    private var isRunning = false
    private var isInterrupted = false
    private var observers: [NSObjectProtocol] = []

    func start() {
        guard !isRunning else { return }
        guard play() else { return }
        isRunning = true
        registerObservers()
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        isInterrupted = false
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
        silence()
        releaseSession()
    }

    private func play() -> Bool {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)

            // Recreate clean engine/player if previously detached or invalidated to prevent NSException
            if player.engine == nil || engine.isRunning {
                silence()
                engine = AVAudioEngine()
                player = AVAudioPlayerNode()
            }

            let format = engine.outputNode.inputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { return false }

            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)

            let frames = AVAudioFrameCount(format.sampleRate)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return false }
            buffer.frameLength = frames

            try engine.start()
            player.scheduleBuffer(buffer, at: nil, options: .loops)
            player.play()
            return true
        } catch {
            silence()
            return false
        }
    }

    private func silence() {
        if player.engine != nil {
            player.stop()
            engine.detach(player)
        }
        if engine.isRunning {
            engine.stop()
        }
        engine.reset()
    }

    private func releaseSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: [.notifyOthersOnDeactivation])
        try? session.setCategory(.ambient)
    }

    private func registerObservers() {
        let center = NotificationCenter.default

        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self else { return }
                if type == AVAudioSession.InterruptionType.began.rawValue {
                    self.isInterrupted = true
                    self.silence()
                } else if type == AVAudioSession.InterruptionType.ended.rawValue {
                    self.isInterrupted = false
                    if self.isRunning {
                        _ = self.play()
                    }
                }
            }
        })

        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, !self.isInterrupted else { return }
                if !self.engine.isRunning || !self.player.isPlaying {
                    self.silence()
                    _ = self.play()
                }
            }
        })

        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning else { return }
                self.engine = AVAudioEngine()
                self.player = AVAudioPlayerNode()
                self.isInterrupted = false
                _ = self.play()
            }
        })

        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, !self.isInterrupted else { return }
                if !self.engine.isRunning || !self.player.isPlaying {
                    self.silence()
                    _ = self.play()
                }
            }
        })
    }
}
