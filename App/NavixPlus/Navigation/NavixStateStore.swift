//
//  NavixStateStore.swift
//  Navix+
//

import Foundation
import CoreLocation

enum NavixMode: String, CaseIterable, Identifiable, Codable {
    case single = "Điểm đơn"
    case route = "Lộ trình"

    var id: String { rawValue }
}

enum RouteLoopMode: String, CaseIterable, Identifiable, Codable {
    case normal = "normal"
    case pingPong = "pingPong"
    case loop = "loop"

    var id: String { rawValue }

    var shortTitle: String {
        switch self {
        case .normal: return "1 lần"
        case .pingPong: return "Khứ hồi"
        case .loop: return "Xoay vòng"
        }
    }

    var systemImage: String {
        switch self {
        case .normal: return "arrow.right"
        case .pingPong: return "arrow.left.arrow.right"
        case .loop: return "repeat"
        }
    }

    func next() -> RouteLoopMode {
        switch self {
        case .normal: return .pingPong
        case .pingPong: return .loop
        case .loop: return .normal
        }
    }
}

enum WaypointPauseMode: String, CaseIterable, Identifiable, Codable {
    case continuous = "continuous"
    case pauseAtEachPoint = "pauseAtEachPoint"

    var id: String { rawValue }

    var shortTitle: String {
        switch self {
        case .continuous: return "Liên tục"
        case .pauseAtEachPoint: return "Dừng điểm"
        }
    }

    var systemImage: String {
        switch self {
        case .continuous: return "play.circle"
        case .pauseAtEachPoint: return "pause.circle"
        }
    }

    func toggled() -> WaypointPauseMode {
        self == .continuous ? .pauseAtEachPoint : .continuous
    }
}

enum SegmentKind: String, Codable {
    case leadIn
    case main
    case loopReturn
}

enum ActivePlayPhase: String, Codable {
    case leadIn
    case leadInBackward
    case mainForward
    case mainBackward
    case loopReturn
}

struct CodableCoordinate: Codable, Equatable {
    var latitude: Double
    var longitude: Double

    init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    init(_ coord: CLLocationCoordinate2D) {
        self.latitude = coord.latitude
        self.longitude = coord.longitude
    }

    var clCoordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

struct RouteWaypoint: Identifiable, Equatable, Codable {
    let id: UUID
    var coordinate: CLLocationCoordinate2D
    var order: Int

    enum CodingKeys: String, CodingKey {
        case id, latitude, longitude, order
    }

    init(id: UUID = UUID(), coordinate: CLLocationCoordinate2D, order: Int) {
        self.id = id
        self.coordinate = coordinate
        self.order = order
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        let lat = try c.decode(Double.self, forKey: .latitude)
        let lon = try c.decode(Double.self, forKey: .longitude)
        coordinate = CLLocationCoordinate2D(latitude: lat, longitude: lon)
        order = try c.decode(Int.self, forKey: .order)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(coordinate.latitude, forKey: .latitude)
        try c.encode(coordinate.longitude, forKey: .longitude)
        try c.encode(order, forKey: .order)
    }

    static func == (lhs: RouteWaypoint, rhs: RouteWaypoint) -> Bool {
        lhs.id == rhs.id &&
        lhs.order == rhs.order &&
        lhs.coordinate.latitude == rhs.coordinate.latitude &&
        lhs.coordinate.longitude == rhs.coordinate.longitude
    }
}

struct RouteSegment: Identifiable, Equatable, Codable {
    let id: UUID
    var kind: SegmentKind
    var startIndex: Int
    var endIndex: Int
    var startLabel: String
    var endLabel: String
    var distanceMeters: Double
    var customSpeedKmh: Double?
    var customVarianceKmh: Double?
    var pauseAtEnd: Bool
    var isSharpTurn: Bool
    var roadCoordinates: [CLLocationCoordinate2D]
    var reverseRoadCoordinates: [CLLocationCoordinate2D]

    var title: String {
        "\(startLabel) ➔ \(endLabel)"
    }

    var effectiveReverseCoordinates: [CLLocationCoordinate2D] {
        reverseRoadCoordinates.count >= 2 ? reverseRoadCoordinates : Array(roadCoordinates.reversed())
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, startIndex, endIndex, startLabel, endLabel
        case distanceMeters, customSpeedKmh, customVarianceKmh
        case pauseAtEnd, isSharpTurn, roadCoords, reverseRoadCoords
    }

    init(
        id: UUID = UUID(),
        kind: SegmentKind,
        startIndex: Int,
        endIndex: Int,
        startLabel: String,
        endLabel: String,
        distanceMeters: Double,
        customSpeedKmh: Double? = nil,
        customVarianceKmh: Double? = nil,
        pauseAtEnd: Bool = false,
        isSharpTurn: Bool = false,
        roadCoordinates: [CLLocationCoordinate2D],
        reverseRoadCoordinates: [CLLocationCoordinate2D] = []
    ) {
        self.id = id
        self.kind = kind
        self.startIndex = startIndex
        self.endIndex = endIndex
        self.startLabel = startLabel
        self.endLabel = endLabel
        self.distanceMeters = distanceMeters
        self.customSpeedKmh = customSpeedKmh
        self.customVarianceKmh = customVarianceKmh
        self.pauseAtEnd = pauseAtEnd
        self.isSharpTurn = isSharpTurn
        self.roadCoordinates = roadCoordinates
        self.reverseRoadCoordinates = reverseRoadCoordinates
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        kind = try c.decode(SegmentKind.self, forKey: .kind)
        startIndex = try c.decode(Int.self, forKey: .startIndex)
        endIndex = try c.decode(Int.self, forKey: .endIndex)
        startLabel = try c.decode(String.self, forKey: .startLabel)
        endLabel = try c.decode(String.self, forKey: .endLabel)
        distanceMeters = try c.decode(Double.self, forKey: .distanceMeters)
        customSpeedKmh = try c.decodeIfPresent(Double.self, forKey: .customSpeedKmh)
        customVarianceKmh = try c.decodeIfPresent(Double.self, forKey: .customVarianceKmh)
        pauseAtEnd = try c.decodeIfPresent(Bool.self, forKey: .pauseAtEnd) ?? false
        isSharpTurn = try c.decodeIfPresent(Bool.self, forKey: .isSharpTurn) ?? false
        let forward = try c.decode([CodableCoordinate].self, forKey: .roadCoords)
        let reverse = try c.decodeIfPresent([CodableCoordinate].self, forKey: .reverseRoadCoords) ?? []
        roadCoordinates = forward.map { $0.clCoordinate }
        reverseRoadCoordinates = reverse.map { $0.clCoordinate }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(kind, forKey: .kind)
        try c.encode(startIndex, forKey: .startIndex)
        try c.encode(endIndex, forKey: .endIndex)
        try c.encode(startLabel, forKey: .startLabel)
        try c.encode(endLabel, forKey: .endLabel)
        try c.encode(distanceMeters, forKey: .distanceMeters)
        try c.encodeIfPresent(customSpeedKmh, forKey: .customSpeedKmh)
        try c.encodeIfPresent(customVarianceKmh, forKey: .customVarianceKmh)
        try c.encode(pauseAtEnd, forKey: .pauseAtEnd)
        try c.encode(isSharpTurn, forKey: .isSharpTurn)
        try c.encode(roadCoordinates.map { CodableCoordinate($0) }, forKey: .roadCoords)
        try c.encode(reverseRoadCoordinates.map { CodableCoordinate($0) }, forKey: .reverseRoadCoords)
    }

    static func == (lhs: RouteSegment, rhs: RouteSegment) -> Bool {
        lhs.id == rhs.id &&
        lhs.kind == rhs.kind &&
        lhs.startLabel == rhs.startLabel &&
        lhs.endLabel == rhs.endLabel &&
        lhs.distanceMeters == rhs.distanceMeters &&
        lhs.customSpeedKmh == rhs.customSpeedKmh &&
        lhs.customVarianceKmh == rhs.customVarianceKmh &&
        lhs.pauseAtEnd == rhs.pauseAtEnd &&
        lhs.isSharpTurn == rhs.isSharpTurn &&
        lhs.roadCoordinates.count == rhs.roadCoordinates.count &&
        lhs.reverseRoadCoordinates.count == rhs.reverseRoadCoordinates.count
    }
}

// MARK: - Per-App Configuration (Roothide)

struct TargetAppConfig: Codable, Equatable {
    var bundleID: String
    var displayName: String
    var enabled: Bool
    var useCustomCoordinate: Bool
    var customLatitude: Double
    var customLongitude: Double
    var customAltitude: Double
}

struct NavixStateSnapshot: Codable {
    var savedAt: Date
    var mode: NavixMode
    var singlePointCoordinate: CodableCoordinate?
    var singlePointTitle: String?
    var isSinglePointSimulating: Bool
    var altitudeMeters: Double

    var leadInStartCoordinate: CodableCoordinate?
    var waypoints: [RouteWaypoint]
    var leadInSegment: RouteSegment?
    var mainSegments: [RouteSegment]
    var loopReturnSegment: RouteSegment?

    var isAutoRouting: Bool
    var loopMode: RouteLoopMode
    var waypointPauseMode: WaypointPauseMode
    var globalBaseSpeedKmh: Double
    var globalSpeedVarianceKmh: Double
    var isFollowCameraEnabled: Bool

    var isSimulating: Bool
    var isPaused: Bool
    var pausedReason: String?
    var playPhase: ActivePlayPhase
    var activeMainIndex: Int
    var subSegmentIndex: Int
    var distanceAlongSubSegment: Double
    var distanceCoveredMeters: Double
    var currentCoordinate: CodableCoordinate?
    var currentCourse: Double
    var currentSpeedKmh: Double
    var hasFinishedLeadIn: Bool

    var hasMeaningfulState: Bool {
        !waypoints.isEmpty || isSinglePointSimulating || isSimulating || isPaused
    }
}

final class NavixStateStore {
    static let shared = NavixStateStore()

    private let ioQueue = DispatchQueue(label: "com.navixplus.statestore.io", qos: .utility)
    private var pendingSaveWork: DispatchWorkItem?
    private let fileURL: URL

    private init() {
        let baseDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = baseDir.appendingPathComponent("NavixPlusState", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.fileURL = dir.appendingPathComponent("last_state.json")
    }

    func saveImmediate(_ snapshot: NavixStateSnapshot) {
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.pendingSaveWork?.cancel()
            self.pendingSaveWork = nil
            self.writeSnapshot(snapshot)
        }
    }

    func saveDebounced(_ snapshot: NavixStateSnapshot, delay: TimeInterval = 0.4) {
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.pendingSaveWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.writeSnapshot(snapshot)
            }
            self.pendingSaveWork = work
            self.ioQueue.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    func loadSnapshot() -> NavixStateSnapshot? {
        ioQueue.sync {
            guard FileManager.default.fileExists(atPath: fileURL.path),
                  let data = try? Data(contentsOf: fileURL) else {
                return nil
            }
            return try? JSONDecoder().decode(NavixStateSnapshot.self, from: data)
        }
    }

    func clear() {
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.pendingSaveWork?.cancel()
            self.pendingSaveWork = nil
            try? FileManager.default.removeItem(at: self.fileURL)
        }
    }

    private func writeSnapshot(_ snapshot: NavixStateSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: fileURL, options: [.atomic])
    }
}
