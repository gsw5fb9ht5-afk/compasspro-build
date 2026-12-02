import Foundation
import CoreLocation

// MARK: - Presets & Configuration Models

public enum RefreshCountdownPreset: Int, CaseIterable, Codable, Identifiable, Sendable {
    case auto = 0
    case sec7 = 7
    case sec15 = 15
    case sec30 = 30

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .auto: return L10n.tr("settings.refresh_countdown.auto")
        case .sec7: return L10n.format("settings.refresh_countdown.seconds", 7)
        case .sec15: return L10n.format("settings.refresh_countdown.seconds", 15)
        case .sec30: return L10n.format("settings.refresh_countdown.seconds", 30)
        }
    }

    public func effectiveSeconds(isDistant: Bool) -> Int {
        switch self {
        case .auto:
            return isDistant ? 18 : 7
        case .sec7, .sec15, .sec30:
            return rawValue
        }
    }
}

public enum PiPRefreshLeaveAction: String, CaseIterable, Codable, Identifiable, Sendable {
    case minimizeToHome
    case runShortcut
    case stayInApp

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .minimizeToHome: return "Về Màn hình chính"
        case .runShortcut: return "Chạy Phím tắt (Shortcuts)"
        case .stayInApp: return "Giữ nguyên tại chỗ (chỉ bật PiP)"
        }
    }
}

public enum ProxyRuleFormat: String, CaseIterable, Identifiable, Sendable {
    case shadowrocket
    case surge
    case loon
    case clash

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .shadowrocket: return "Shadowrocket (.module)"
        case .surge: return "Surge (.sgmodule)"
        case .loon: return "Loon (.plugin)"
        case .clash: return "Clash / Stash / Quantumult X"
        }
    }

    public var fileExtension: String {
        switch self {
        case .shadowrocket: return "module"
        case .surge: return "sgmodule"
        case .loon: return "plugin"
        case .clash: return "txt"
        }
    }

    /// Chỉ chặn gs-loc.apple.com và gs-loc-cn.apple.com; giữ nguyên ls.apple.com để Apple Maps hoạt động bình thường.
    public var content: String {
        switch self {
        case .surge, .shadowrocket:
            return """
            #!name=CompassPro Anti-Snapback
            #!desc=Chặn domain kiểm tra Wi-Fi/BTS của Apple (gs-loc) khi fake xa >15km mà vẫn giữ Apple Maps hoạt động bình thường.

            [Rule]
            DOMAIN,gs-loc.apple.com,REJECT
            DOMAIN,gs-loc-cn.apple.com,REJECT
            """
        case .loon:
            return """
            #!name=CompassPro Anti-Snapback
            #!desc=Chặn domain kiểm tra Wi-Fi/BTS của Apple (gs-loc) khi fake xa >15km.

            [Rule]
            DOMAIN,gs-loc.apple.com,REJECT
            DOMAIN,gs-loc-cn.apple.com,REJECT
            """
        case .clash:
            return """
            # Clash / Stash / Mihomo:
            - DOMAIN,gs-loc.apple.com,REJECT
            - DOMAIN,gs-loc-cn.apple.com,REJECT

            # Quantumult X:
            host, gs-loc.apple.com, reject
            host, gs-loc-cn.apple.com, reject
            """
        }
    }

    public func writeTemporaryFile() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("CompassProRules", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("CompassPro_AntiSnapback.\(fileExtension)")
        try Data(content.utf8).write(to: url, options: .atomic)
        return url
    }
}

public struct InterruptedSessionRecord: Codable, Equatable, Sendable {
    public var placeName: String
    public var latitude: Double
    public var longitude: Double
    public var altitude: Double
    public var savedAt: Date

    public init(placeName: String, latitude: Double, longitude: Double, altitude: Double, savedAt: Date = Date()) {
        self.placeName = placeName
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.savedAt = savedAt
    }
}

public struct CachedRealLocationRecord: Codable, Equatable, Sendable {
    public var latitude: Double
    public var longitude: Double
    public var altitude: Double
    public var savedAt: Date
}

// MARK: - Credential & Settings Store

public final class CredentialStore {
    public static let shared = CredentialStore()
    private let defaults = UserDefaults.standard

    private enum Keys {
        static let interval = "compassv3.interval"
        static let gcj02Correction = "compassv3.gcj02Correction"
        static let microJitter = "compassv3.microJitter"
        static let backgroundLocationIndicator = "compassv3.backgroundIndicator"
        static let refreshCountdownPreset = "compassv3.refreshPreset"
        static let refreshLeaveAction = "compassv3.refreshLeaveAction"
        static let refreshShortcutName = "compassv3.refreshShortcutName"
        static let interruptedSession = "compassv3.interruptedSession"
        static let lastRealLocation = "compassv3.lastRealLocation"
        static let lastLatitude = "compassv3.lastLat"
        static let lastLongitude = "compassv3.lastLon"
        static let lastAltitude = "compassv3.lastAlt"
        static let globalSpeedKmh = "compassv3.globalSpeedKmh"
        static let transportPreset = "compassv3.transportPreset"
        static let isAutoRouting = "compassv3.isAutoRouting"
        static let isLooping = "compassv3.isLooping"
    }

    public init() {}

    // MARK: - MFi-v3 Credentials (Documents/MFi override -> Bundle MFi fallback)

    public static var customMFiDirectory: URL? {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return nil
        }
        return docs.appendingPathComponent("MFi", isDirectory: true)
    }

    public enum MFiSource: Equatable {
        case customDocuments
        case appBundle
        case missing

        public var description: String {
            switch self {
            case .customDocuments: return "Tệp tùy chỉnh (Documents/MFi)"
            case .appBundle: return "Chứng chỉ tích hợp sẵn (App Bundle)"
            case .missing: return "Chưa có chứng chỉ MFi-v3"
            }
        }
    }

    public func loadActiveMFiSigner() -> (signer: RLMFiSigner?, source: MFiSource) {
        // 1. Prioritize runtime-imported custom MFi files in Documents/MFi
        if let dir = Self.customMFiDirectory {
            let certURL = dir.appendingPathComponent("certificate.p7b")
            let keyURL = dir.appendingPathComponent("identity.pk8")
            if let certData = try? Data(contentsOf: certURL),
               let keyData = try? Data(contentsOf: keyURL),
               let signer = try? RLMFiSigner(certificateData: certData, privateKeyData: keyData) {
                return (signer, .customDocuments)
            }
        }

        // 2. Fall back to bundled MFi files inside CompassPro.app/MFi/
        let bundle = Bundle.main
        if let certURL = bundle.url(forResource: "certificate", withExtension: "p7b", subdirectory: "MFi")
            ?? bundle.url(forResource: "certificate", withExtension: "p7b"),
           let keyURL = bundle.url(forResource: "identity", withExtension: "pk8", subdirectory: "MFi")
            ?? bundle.url(forResource: "identity", withExtension: "pk8"),
           let certData = try? Data(contentsOf: certURL),
           let keyData = try? Data(contentsOf: keyURL),
           let signer = try? RLMFiSigner(certificateData: certData, privateKeyData: keyData) {
            return (signer, .appBundle)
        }

        return (nil, .missing)
    }

    @discardableResult
    public func saveCustomMFiFiles(certData: Data, keyData: Data) throws -> RLMFiSigner {
        // Validate signature/key compatibility BEFORE writing to disk
        let signer = try RLMFiSigner(certificateData: certData, privateKeyData: keyData)
        guard let dir = Self.customMFiDirectory else {
            throw NSError(domain: "com.compasspro.v3.mfi", code: -1, userInfo: [NSLocalizedDescriptionKey: "Không truy cập được thư mục Documents."])
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try certData.write(to: dir.appendingPathComponent("certificate.p7b"), options: .atomic)
        try keyData.write(to: dir.appendingPathComponent("identity.pk8"), options: .atomic)
        return signer
    }

    public func clearCustomMFiFiles() {
        guard let dir = Self.customMFiDirectory else { return }
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("certificate.p7b"))
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("identity.pk8"))
    }

    // MARK: - Preferences

    public var intervalSeconds: Double {
        get {
            let v = defaults.double(forKey: Keys.interval)
            return v >= 1.0 ? v : 1.0
        }
        set { defaults.set(max(1.0, min(5.0, newValue)), forKey: Keys.interval) }
    }

    public var microJitterEnabled: Bool {
        get {
            if defaults.object(forKey: Keys.microJitter) == nil { return true }
            return defaults.bool(forKey: Keys.microJitter)
        }
        set { defaults.set(newValue, forKey: Keys.microJitter) }
    }

    public var gcj02CorrectionEnabled: Bool {
        get {
            if defaults.object(forKey: Keys.gcj02Correction) == nil { return true }
            return defaults.bool(forKey: Keys.gcj02Correction)
        }
        set { defaults.set(newValue, forKey: Keys.gcj02Correction) }
    }

    public var backgroundLocationIndicatorEnabled: Bool {
        get {
            if defaults.object(forKey: Keys.backgroundLocationIndicator) == nil { return true }
            return defaults.bool(forKey: Keys.backgroundLocationIndicator)
        }
        set { defaults.set(newValue, forKey: Keys.backgroundLocationIndicator) }
    }

    public var refreshCountdownPreset: RefreshCountdownPreset {
        get {
            guard defaults.object(forKey: Keys.refreshCountdownPreset) != nil else { return .auto }
            return RefreshCountdownPreset(rawValue: defaults.integer(forKey: Keys.refreshCountdownPreset)) ?? .auto
        }
        set { defaults.set(newValue.rawValue, forKey: Keys.refreshCountdownPreset) }
    }

    public var refreshLeaveAction: PiPRefreshLeaveAction {
        get {
            guard let raw = defaults.string(forKey: Keys.refreshLeaveAction),
                  let parsed = PiPRefreshLeaveAction(rawValue: raw) else {
                return .minimizeToHome
            }
            return parsed
        }
        set { defaults.set(newValue.rawValue, forKey: Keys.refreshLeaveAction) }
    }

    public var refreshShortcutName: String {
        get { defaults.string(forKey: Keys.refreshShortcutName) ?? "" }
        set { defaults.set(newValue, forKey: Keys.refreshShortcutName) }
    }

    public var globalSpeedKmh: Double {
        get {
            let v = defaults.double(forKey: Keys.globalSpeedKmh)
            return v >= 5.0 ? v : 40.0
        }
        set { defaults.set(max(5.0, min(120.0, newValue)), forKey: Keys.globalSpeedKmh) }
    }

    public var transportPreset: RouteTransportPreset {
        get {
            guard let raw = defaults.string(forKey: Keys.transportPreset),
                  let parsed = RouteTransportPreset(rawValue: raw) else {
                return .driving
            }
            return parsed
        }
        set { defaults.set(newValue.rawValue, forKey: Keys.transportPreset) }
    }

    public var isAutoRouting: Bool {
        get {
            if defaults.object(forKey: Keys.isAutoRouting) == nil { return true }
            return defaults.bool(forKey: Keys.isAutoRouting)
        }
        set { defaults.set(newValue, forKey: Keys.isAutoRouting) }
    }

    public var isLooping: Bool {
        get { defaults.bool(forKey: Keys.isLooping) }
        set { defaults.set(newValue, forKey: Keys.isLooping) }
    }

    public var lastAltitude: Double {
        get { defaults.object(forKey: Keys.lastAltitude) != nil ? defaults.double(forKey: Keys.lastAltitude) : 10.0 }
        set { defaults.set(newValue, forKey: Keys.lastAltitude) }
    }

    public func saveLastTarget(latitude: Double, longitude: Double, altitude: Double) {
        defaults.set(latitude, forKey: Keys.lastLatitude)
        defaults.set(longitude, forKey: Keys.lastLongitude)
        defaults.set(altitude, forKey: Keys.lastAltitude)
    }

    public func loadLastTarget() -> CLLocationCoordinate2D? {
        guard defaults.object(forKey: Keys.lastLatitude) != nil else { return nil }
        let lat = defaults.double(forKey: Keys.lastLatitude)
        let lon = defaults.double(forKey: Keys.lastLongitude)
        guard lat != 0 || lon != 0 else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    // MARK: - Jetsam Session Recovery & Cached Real GPS

    public func saveInterruptedSession(_ record: InterruptedSessionRecord?) {
        if let record, let data = try? JSONEncoder().encode(record) {
            defaults.set(data, forKey: Keys.interruptedSession)
        } else {
            defaults.removeObject(forKey: Keys.interruptedSession)
        }
    }

    public func loadInterruptedSession() -> InterruptedSessionRecord? {
        guard let data = defaults.data(forKey: Keys.interruptedSession) else { return nil }
        return try? JSONDecoder().decode(InterruptedSessionRecord.self, from: data)
    }

    public func saveCachedRealLocation(_ loc: TargetLocation) {
        let rec = CachedRealLocationRecord(latitude: loc.latitude, longitude: loc.longitude, altitude: loc.altitude, savedAt: Date())
        if let data = try? JSONEncoder().encode(rec) {
            defaults.set(data, forKey: Keys.lastRealLocation)
        }
    }

    public func loadCachedRealLocation() -> CachedRealLocationRecord? {
        guard let data = defaults.data(forKey: Keys.lastRealLocation) else { return nil }
        return try? JSONDecoder().decode(CachedRealLocationRecord.self, from: data)
    }
}
