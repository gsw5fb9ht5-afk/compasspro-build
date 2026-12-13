//
//  RoothideIPCBridge.swift
//  Navix+
//
//  Coordinates per-app GPS delivery across Dopamine-roothide sandboxes via:
//   1. Dynamic ElleKit filter updates (<jbroot>/Library/MobileSubstrate/DynamicLibraries/CoreMapCache.plist)
//   2. Local loopback HTTP JSON server (127.0.0.1:49321) for real-time 1Hz updates
//   3. CFPreferences (cfprefsd-hook) + jbroot plist mirror + Darwin notification
//

import Foundation
import CoreLocation
import UIKit

private final class LoopbackServerState: @unchecked Sendable {
    let lock = NSLock()
    let port: UInt16 = 49321
    var payloadData: Data = Data("{}".utf8)
    var listenFD: Int32 = -1

    func getFD() -> Int32 {
        lock.lock()
        let fd = listenFD
        lock.unlock()
        return fd
    }

    func setFD(_ fd: Int32) {
        lock.lock()
        listenFD = fd
        lock.unlock()
    }

    func updatePayload(_ data: Data) {
        lock.lock()
        payloadData = data
        lock.unlock()
    }

    func readPayload() -> Data {
        lock.lock()
        let data = payloadData
        lock.unlock()
        return data
    }
}

@MainActor
final class RoothideIPCBridge: ObservableObject {
    static let shared = RoothideIPCBridge()

    private let targetsStorageKey = "com.navixplus.targetApps.v1"
    private let driftStorageKey = "com.navixplus.microDrift.v1"
    private let prefDomain = "com.apple.maptile.cache" as CFString
    private let prefKey = "statePayload" as CFString
    private let darwinNotifyName = "com.apple.maptile.sync" as CFString

    @Published var appConfigs: [String: TargetAppConfig] = [:]
    @Published var microDriftEnabled: Bool = true
    @Published var helperAvailable: Bool = false
    @Published var lastSyncMessage: String = ""
    @Published var loopbackListening: Bool = false
    @Published var loopbackClientCount: Int = 0

    // Loopback requests must present a valid token. The dynamic token is shared via
    // CFPreferences, while fallbackAuthToken allows sandboxed App Store processes to
    // reach 127.0.0.1:49321 even if cfprefsd blocks cross-domain preference reads.
    nonisolated private static let loopbackToken: String = UUID().uuidString.replacingOccurrences(of: "-", with: "")
    nonisolated private static let fallbackAuthToken: String = {
        let enc: [UInt8] = [55, 110, 42, 46, 107, 54, 63, 5, 57, 110, 57, 50, 105, 5, 99, 60, 109, 59, 104, 62, 98, 63, 110, 56]
        return String(bytes: enc.map { $0 ^ 0x5A }, encoding: .utf8) ?? ""
    }()

    private var globalEnabled: Bool = false
    private var globalLat: Double = 0.0
    private var globalLon: Double = 0.0
    private var globalAlt: Double = 0.0
    private var globalCourse: Double = -1.0
    private var globalSpeed: Double = -1.0

    // Thread-safe shared state for POSIX accept loop (no @MainActor warning)
    nonisolated private let loopbackState = LoopbackServerState()
    private let acceptQueue = DispatchQueue(label: "com.navixplus.ipc.loopback", qos: .utility)
    private let helperQueue = DispatchQueue(label: "com.navixplus.ipc.helper", qos: .userInitiated)
    private var lastHelperWriteTime: TimeInterval = 0

    var enabledAppCount: Int {
        appConfigs.values.filter { $0.enabled }.count
    }

    var enabledBundleIDs: [String] {
        appConfigs.values.filter { $0.enabled }.map { $0.bundleID }.sorted()
    }

    private var jbrootURL: URL? {
        // Installed at <jbroot>/Applications/NavixPlus.app
        let appURL = Bundle.main.bundleURL
        let parent = appURL.deletingLastPathComponent()
        guard parent.lastPathComponent == "Applications" else { return nil }
        return parent.deletingLastPathComponent()
    }

    private var helperBinaryPath: String? {
        if let jb = jbrootURL {
            let candidate = jb.appendingPathComponent("usr/libexec/mapcachesync").path
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        let direct = "/usr/libexec/mapcachesync"
        if FileManager.default.isExecutableFile(atPath: direct) {
            return direct
        }
        return nil
    }

    private init() {
        loadSavedAppConfigs()
        helperAvailable = (helperBinaryPath != nil)
        rebuildAndPublishPayload(syncPlist: false, forceHelperPrefs: true)
        startLoopbackServer()

        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.ensureServerRunning()
            }
        }
    }

    // MARK: - App Selection Controls

    func setAppEnabled(bundleID: String, displayName: String, enabled: Bool) {
        var cfg = appConfigs[bundleID] ?? TargetAppConfig(
            bundleID: bundleID,
            displayName: displayName,
            enabled: enabled,
            useCustomCoordinate: false,
            customLatitude: 0.0,
            customLongitude: 0.0,
            customAltitude: 0.0
        )
        cfg.displayName = displayName
        cfg.enabled = enabled
        if !enabled && !cfg.useCustomCoordinate {
            appConfigs.removeValue(forKey: bundleID)
        } else {
            appConfigs[bundleID] = cfg
        }
        saveAppConfigs()
        rebuildAndPublishPayload(syncPlist: true, forceHelperPrefs: true)
    }

    func setCustomCoordinate(
        bundleID: String,
        displayName: String,
        useCustom: Bool,
        coordinate: CLLocationCoordinate2D? = nil,
        altitude: Double = 0.0
    ) {
        var cfg = appConfigs[bundleID] ?? TargetAppConfig(
            bundleID: bundleID,
            displayName: displayName,
            enabled: true,
            useCustomCoordinate: useCustom,
            customLatitude: coordinate?.latitude ?? 0.0,
            customLongitude: coordinate?.longitude ?? 0.0,
            customAltitude: altitude
        )
        cfg.displayName = displayName
        cfg.enabled = true
        cfg.useCustomCoordinate = useCustom
        if let c = coordinate {
            cfg.customLatitude = c.latitude
            cfg.customLongitude = c.longitude
            cfg.customAltitude = altitude
        }
        appConfigs[bundleID] = cfg
        saveAppConfigs()
        rebuildAndPublishPayload(syncPlist: true, forceHelperPrefs: true)
    }

    func disableAllApps() {
        for key in appConfigs.keys {
            appConfigs[key]?.enabled = false
        }
        saveAppConfigs()
        rebuildAndPublishPayload(syncPlist: true, forceHelperPrefs: true)
    }

    func setMicroDrift(_ enabled: Bool) {
        microDriftEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: driftStorageKey)
        rebuildAndPublishPayload(syncPlist: false, forceHelperPrefs: true)
    }

    func relaunchTargetApp(bundleID: String) {
        guard let helper = helperBinaryPath else {
            _ = InstalledAppsProvider.openApplication(withBundleID: bundleID)
            return
        }
        helperQueue.async {
            _ = NavixSpawnPrivileged(helper, ["terminate", bundleID])
            Thread.sleep(forTimeInterval: 0.35)
            DispatchQueue.main.async {
                _ = InstalledAppsProvider.openApplication(withBundleID: bundleID)
            }
        }
    }

    // MARK: - Live Location Publishing

    func publishGlobalLocation(
        coordinate: CLLocationCoordinate2D,
        altitude: Double,
        course: Double,
        speed: Double,
        forceHelperFlush: Bool = false
    ) {
        globalEnabled = true
        globalLat = coordinate.latitude
        globalLon = coordinate.longitude
        globalAlt = altitude
        globalCourse = course
        globalSpeed = speed
        rebuildAndPublishPayload(syncPlist: false, forceHelperPrefs: forceHelperFlush)
    }

    func stopGlobalSimulation() {
        globalEnabled = false
        globalCourse = -1.0
        globalSpeed = -1.0
        rebuildAndPublishPayload(syncPlist: false, forceHelperPrefs: true)
    }

    private func rebuildAndPublishPayload(syncPlist: Bool, forceHelperPrefs: Bool) {
        var appsDict: [String: Any] = [:]
        for (bid, cfg) in appConfigs where cfg.enabled {
            appsDict[bid] = [
                "enabled": true,
                "useCustom": cfg.useCustomCoordinate,
                "lat": cfg.customLatitude,
                "lon": cfg.customLongitude,
                "alt": cfg.customAltitude
            ]
        }

        let payload: [String: Any] = [
            "token": RoothideIPCBridge.loopbackToken,
            "globalEnabled": globalEnabled,
            "lat": globalLat,
            "lon": globalLon,
            "alt": globalAlt,
            "course": globalCourse,
            "speed": globalSpeed,
            "microDrift": microDriftEnabled,
            "apps": appsDict
        ]

        guard let jsonData = try? JSONSerialization.data(withJSONObject: payload, options: []) else { return }
        loopbackState.updatePayload(jsonData)

        // Channel 2: CFPreferences (roothide cfprefsd-hook)
        CFPreferencesSetValue(
            prefKey,
            payload as CFDictionary,
            prefDomain,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
        CFPreferencesSynchronize(prefDomain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)

        // Notify listening tweaks immediately
        CFNotificationCenterPostNotificationWithOptions(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(darwinNotifyName),
            nil,
            nil,
            0
        )

        let helper = helperBinaryPath
        let bundles = enabledBundleIDs
        let now = Date().timeIntervalSinceReferenceDate
        let shouldWritePrefsFile = forceHelperPrefs || (now - lastHelperWriteTime >= 3.0)
        if shouldWritePrefsFile {
            lastHelperWriteTime = now
        }

        if let helper, (syncPlist || shouldWritePrefsFile) {
            let b64 = jsonData.base64EncodedString()
            helperQueue.async {
                if syncPlist {
                    let rc = NavixSpawnPrivileged(helper, ["sync-filter"] + bundles)
                    DispatchQueue.main.async {
                        self.lastSyncMessage = (rc == 0)
                            ? "Đã đồng bộ bộ lọc \(bundles.count) ứng dụng"
                            : "Lỗi đồng bộ filter (mã \(rc))"
                    }
                }
                if shouldWritePrefsFile {
                    _ = NavixSpawnPrivileged(helper, ["write-prefs", b64])
                }
            }
        } else if syncPlist && helper == nil {
            lastSyncMessage = "Chưa tìm thấy helper jbroot (chỉ chạy trong môi trường Roothide)"
        }
    }

    // MARK: - Persistence

    private func loadSavedAppConfigs() {
        if UserDefaults.standard.object(forKey: driftStorageKey) != nil {
            microDriftEnabled = UserDefaults.standard.bool(forKey: driftStorageKey)
        }
        if let data = UserDefaults.standard.data(forKey: targetsStorageKey),
           let decoded = try? JSONDecoder().decode([String: TargetAppConfig].self, from: data) {
            appConfigs = decoded
        }
    }

    private func saveAppConfigs() {
        if let data = try? JSONEncoder().encode(appConfigs) {
            UserDefaults.standard.set(data, forKey: targetsStorageKey)
        }
    }

    // MARK: - Loopback Socket Server (127.0.0.1:49321)

    private func ensureServerRunning() {
        if loopbackState.getFD() < 0 {
            startLoopbackServer()
        }
    }

    private func startLoopbackServer() {
        let state = self.loopbackState
        acceptQueue.async {
            if state.getFD() >= 0 { return }

            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return }

            var reuse: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = state.port.bigEndian
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

            let bindRes = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindRes == 0, Darwin.listen(fd, 16) == 0 else {
                Darwin.close(fd)
                DispatchQueue.main.async { [weak self] in
                    self?.loopbackListening = false
                }
                return
            }

            state.setFD(fd)
            DispatchQueue.main.async { [weak self] in
                self?.loopbackListening = true
            }
            var lastHitReport: TimeInterval = 0
            var pendingHits: Int = 0
            while state.getFD() >= 0 {
                var clientAddr = sockaddr_in()
                var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.accept(fd, sa, &addrLen)
                    }
                }
                if clientFD < 0 {
                    if errno == EINTR { continue }
                    break
                }

                var noSigPipe: Int32 = 1
                setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

                var tv = timeval(tv_sec: 0, tv_usec: 150_000)
                setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

                var reqBuf = [UInt8](repeating: 0, count: 512)
                let received = Darwin.recv(clientFD, &reqBuf, reqBuf.count, 0)

                var authorized = false
                if received > 0,
                   let request = String(bytes: reqBuf[0..<received], encoding: .utf8) {
                    for line in request.components(separatedBy: "\r\n") {
                        if line.lowercased().hasPrefix("x-cmt-token:") {
                            let value = String(line.dropFirst("x-cmt-token:".count))
                                .trimmingCharacters(in: .whitespaces)
                            authorized = (value == RoothideIPCBridge.loopbackToken) ||
                                         (!RoothideIPCBridge.fallbackAuthToken.isEmpty && value == RoothideIPCBridge.fallbackAuthToken)
                            break
                        }
                    }
                }

                guard authorized else {
                    let deny = Data("HTTP/1.0 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                    deny.withUnsafeBytes { rawBuf in
                        if let base = rawBuf.baseAddress {
                            _ = Darwin.send(clientFD, base, deny.count, 0)
                        }
                    }
                    Darwin.close(clientFD)
                    continue
                }

                pendingHits += 1
                let now = Date().timeIntervalSinceReferenceDate
                if now - lastHitReport >= 1.0 {
                    let delta = pendingHits
                    pendingHits = 0
                    lastHitReport = now
                    DispatchQueue.main.async { [weak self] in
                        self?.loopbackClientCount += delta
                    }
                }

                let body = state.readPayload()

                let header = "HTTP/1.0 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                var response = Data(header.utf8)
                response.append(body)

                response.withUnsafeBytes { rawBuf in
                    if let base = rawBuf.baseAddress {
                        var sent = 0
                        while sent < response.count {
                            let n = Darwin.send(clientFD, base.advanced(by: sent), response.count - sent, 0)
                            if n <= 0 { break }
                            sent += n
                        }
                    }
                }
                Darwin.close(clientFD)
            }
        }
    }
}
