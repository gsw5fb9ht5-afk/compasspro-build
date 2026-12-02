import Combine
import CoreLocation
import Foundation
import UIKit

private final class BackgroundSyncBox: @unchecked Sendable {
    private let lock = NSLock()
    private var isForeground: Bool = true
    private var pendingProgress: TrajectoryProgress?
    private var pendingSnapshot: SessionSnapshot?

    func setForeground(_ foreground: Bool) {
        lock.lock()
        isForeground = foreground
        lock.unlock()
    }

    func foregroundState() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isForeground
    }

    func storeBackgroundProgress(_ prog: TrajectoryProgress) {
        lock.lock()
        pendingProgress = prog
        lock.unlock()
    }

    func consumePendingProgress() -> TrajectoryProgress? {
        lock.lock()
        defer { lock.unlock() }
        let p = pendingProgress
        pendingProgress = nil
        return p
    }

    func storeBackgroundSnapshot(_ snap: SessionSnapshot) {
        lock.lock()
        pendingSnapshot = snap
        lock.unlock()
    }

    func consumePendingSnapshot() -> SessionSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        let s = pendingSnapshot
        pendingSnapshot = nil
        return s
    }

    func clearAll() {
        lock.lock()
        pendingProgress = nil
        pendingSnapshot = nil
        lock.unlock()
    }
}

/// Cầu nối quản lý toàn bộ vòng đời Virtual Accessory (CoreAccessories -> iAP2 -> MFi-v3 -> NMEA-0183)
/// cùng các lớp chống tụt/treo định vị của iOS (`FastBurst`, `KalmanReset`, PiP Refresh,
/// phát hiện chặn Dead-Reckoning >15km, và khôi phục phiên bị Jetsam).
@MainActor
public final class VirtualAccessoryBridge: ObservableObject {
    public static let shared = VirtualAccessoryBridge()

    // MARK: - Subsystems
    public let keepAlive = BackgroundKeepAlive()
    public let coreLocation = LiveCoreLocationMonitor()

    // MARK: - Published Runtime State
    @Published public private(set) var snapshot = SessionSnapshot()
    @Published public private(set) var events: [ProtocolEvent] = []
    @Published public private(set) var activeMode: LocationControlMode = .fixed
    @Published public private(set) var activeTargetCoordinate: CLLocationCoordinate2D?
    @Published public private(set) var activePlaceName: String = ""
    @Published public private(set) var lastTelemetry: LiveLocationTelemetry?
    @Published public private(set) var latestRealCoordinate: CLLocationCoordinate2D?
    @Published public private(set) var latestRealAltitude: Double = 10.0

    // Confirmation & Safety Flags
    @Published public private(set) var isAccessoryLocationConfirmed = false
    @Published public private(set) var isDeadReckoningFrozen = false
    @Published public private(set) var needsLocationServiceRefresh = false
    @Published public private(set) var needsRestoreLocationRefresh = false
    @Published public private(set) var isLocationRefreshGuideActive = false
    @Published public private(set) var isRestoreRefreshGuideActive = false
    @Published public private(set) var isRestoringRealLocation = false

    // MFi Status & Connection Verification
    @Published public private(set) var mfiSource: CredentialStore.MFiSource = .missing
    @Published public private(set) var mfiSubjectSummary: String = ""
    @Published public private(set) var isVerifyingConnection = false
    @Published public private(set) var verificationResultMessage: String?
    @Published public private(set) var isVerificationSuccess = false

    // Diagnostics & User Alerts
    @Published public private(set) var interruptedSessionToResume: InterruptedSessionRecord?
    @Published public var statusBannerMessage: String?
    @Published public var errorAlertMessage: String?

    // MARK: - User Preferences (Synced to CredentialStore)
    @Published public var intervalSeconds: Double {
        didSet { CredentialStore.shared.intervalSeconds = intervalSeconds }
    }
    @Published public var microJitterEnabled: Bool {
        didSet {
            CredentialStore.shared.microJitterEnabled = microJitterEnabled
            session?.setMicroJitterEnabled(microJitterEnabled)
        }
    }
    @Published public var gcj02CorrectionEnabled: Bool {
        didSet { CredentialStore.shared.gcj02CorrectionEnabled = gcj02CorrectionEnabled }
    }
    @Published public var backgroundIndicatorEnabled: Bool {
        didSet {
            CredentialStore.shared.backgroundLocationIndicatorEnabled = backgroundIndicatorEnabled
            keepAlive.setBackgroundIndicatorEnabled(backgroundIndicatorEnabled)
        }
    }
    @Published public var refreshCountdownPreset: RefreshCountdownPreset {
        didSet { CredentialStore.shared.refreshCountdownPreset = refreshCountdownPreset }
    }
    @Published public var refreshLeaveAction: PiPRefreshLeaveAction {
        didSet { CredentialStore.shared.refreshLeaveAction = refreshLeaveAction }
    }
    @Published public var refreshShortcutName: String {
        didSet { CredentialStore.shared.refreshShortcutName = refreshShortcutName }
    }

    // MARK: - Private State
    private var session: AccessoryLocationSession?
    private weak var boundRouteEngine: RouteSimulationEngine?
    private var lastRestoreAuthStatus: CLAuthorizationStatus = .notDetermined
    private var locationRefreshSawDisabled = false
    private var locationRefreshRetryCount = 0
    private var consecutiveLockLossCount = 0

    // Dead-reckoning screening (>15km) tracker
    private var consecutiveVertAccIncreases = 0
    private var prevVertAcc: Double = 0
    private var prevDRLat: Double = 0
    private var prevDRLon: Double = 0

    // Async watchdogs & countdown tasks
    private var lockWatchdogTask: Task<Void, Never>?
    private var subscriptionPulseTask: Task<Void, Never>?
    private var unexpectedStopRecoveryTask: Task<Void, Never>?
    private var locationStopDebounceTask: Task<Void, Never>?
    private var refreshCountdownTask: Task<Void, Never>?
    private var postRefreshRecoveryTask: Task<Void, Never>?
    private var restoreWatchdogTask: Task<Void, Never>?
    private var routeStartUnlockTask: Task<Void, Never>?

    private var activeMFiSigner: RLMFiSigner?
    private let maxEventCount = 180
    private let backgroundSyncBox = BackgroundSyncBox()
    private var lifecycleObservers: [NSObjectProtocol] = []

    private init() {
        let store = CredentialStore.shared
        self.intervalSeconds = store.intervalSeconds
        self.microJitterEnabled = store.microJitterEnabled
        self.gcj02CorrectionEnabled = store.gcj02CorrectionEnabled
        self.backgroundIndicatorEnabled = store.backgroundLocationIndicatorEnabled
        self.refreshCountdownPreset = store.refreshCountdownPreset
        self.refreshLeaveAction = store.refreshLeaveAction
        self.refreshShortcutName = store.refreshShortcutName

        if let cached = store.loadCachedRealLocation() {
            self.latestRealCoordinate = CLLocationCoordinate2D(latitude: cached.latitude, longitude: cached.longitude)
            self.latestRealAltitude = cached.altitude
        }
        if let interrupted = store.loadInterruptedSession(),
           Date().timeIntervalSince(interrupted.savedAt) < 12 * 3600 {
            self.interruptedSessionToResume = interrupted
        }

        keepAlive.setBackgroundIndicatorEnabled(store.backgroundLocationIndicatorEnabled)
        backgroundSyncBox.setForeground(UIApplication.shared.applicationState != .background)
        installLifecycleObservers()
        wireCallbacks()
        reloadMFiSigner()
        coreLocation.requestAndStart()
    }

    private func installLifecycleObservers() {
        let enterBg = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.backgroundSyncBox.setForeground(false)
            }
        }
        let enterFg = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleAppEnteredForeground()
            }
        }
        lifecycleObservers = [enterBg, enterFg]
    }

    private func handleAppEnteredForeground() {
        backgroundSyncBox.setForeground(true)
        if let pendingSnap = backgroundSyncBox.consumePendingSnapshot() {
            applySessionSnapshot(pendingSnap)
        }
        if let pendingProg = backgroundSyncBox.consumePendingProgress() {
            applyLiveTrajectoryProgress(pendingProg)
        } else if snapshot.isRunning, activeMode == .route,
                  let currentLoc = session?.currentComparisonLocation() {
            let coord = CLLocationCoordinate2D(latitude: currentLoc.latitude, longitude: currentLoc.longitude)
            boundRouteEngine?.currentCoordinate = coord
            activeTargetCoordinate = coord
        }
        coreLocation.flushLatestToUI()
    }

    private func applySessionSnapshot(_ snap: SessionSnapshot) {
        let wasRunning = snapshot.isRunning
        snapshot = snap
        if !snap.isRunning && wasRunning {
            boundRouteEngine?.isRunning = false
            backgroundSyncBox.clearAll()
            if isLocationRefreshGuideActive {
                isLocationRefreshGuideActive = false
                LocationRefreshPresenter.shared.finishLocationRefresh(
                    succeeded: false,
                    message: L10n.tr("pip.finish.stopped.message")
                )
            }
        }
    }

    private func applyLiveTrajectoryProgress(_ progress: TrajectoryProgress) {
        boundRouteEngine?.applyProgress(progress)
        let coord = CLLocationCoordinate2D(
            latitude: progress.currentLocation.latitude,
            longitude: progress.currentLocation.longitude
        )
        if activeMode == .route {
            activeTargetCoordinate = coord
        }
    }

    // MARK: - Computed Properties

    public var isSessionRunning: Bool {
        snapshot.isRunning
    }

    /// Vị trí hiện tại hiệu lực: ưu tiên tọa độ đang fake (lộ trình hoặc điểm đơn), nếu chưa fake thì dùng GPS thật mới nhất.
    public var currentEffectiveCoordinate: CLLocationCoordinate2D? {
        if let routeCoord = boundRouteEngine?.currentCoordinate, boundRouteEngine?.isRunning == true {
            return routeCoord
        }
        if let fakeCoord = activeTargetCoordinate, snapshot.isRunning {
            return fakeCoord
        }
        if let raw = coreLocation.latestRaw, raw.isProducedByAccessory != true {
            return CLLocationCoordinate2D(latitude: raw.latitude, longitude: raw.longitude)
        }
        return latestRealCoordinate
    }

    /// Khoảng cách (km) giữa vị trí GPS thật cuối cùng và điểm mục tiêu (hoặc đang fake).
    public func distanceKmFromReal(to coordinate: CLLocationCoordinate2D) -> Double? {
        guard let real = latestRealCoordinate else { return nil }
        return RouteGeometry.distanceMeters(real, coordinate) / 1000.0
    }

    public var isActiveTargetDistant: Bool {
        guard let target = activeTargetCoordinate, let km = distanceKmFromReal(to: target) else {
            return false
        }
        return km > 15.0
    }

    public func effectiveRefreshCountdownSeconds(isDistant: Bool) -> Int {
        refreshCountdownPreset.effectiveSeconds(isDistant: isDistant)
    }

    // MARK: - Wiring Subsystems

    private func wireCallbacks() {
        keepAlive.onDiagnostic = { [weak self] event, details in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let detailText = details.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ", ")
                self.appendEvent(ProtocolEvent(name: "keepalive.\(event)", detail: detailText))
            }
        }

        keepAlive.onLocationUpdate = { [weak self] loc in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.coreLocation.ingestExternalLocation(
                    loc,
                    publishToUI: self.snapshot.isRunning || self.isRestoringRealLocation
                )
            }
        }

        keepAlive.onAuthorizationChange = { [weak self] status, accuracy in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.coreLocation.syncAuthorization(status: status, accuracy: accuracy)
                self.handleAuthorizationChange(status)
            }
        }

        keepAlive.onForegroundResume = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.coreLocation.flushLatestToUI()
                if self.snapshot.isRunning && (!self.snapshot.authenticated || self.snapshot.activeSentences.isEmpty) {
                    self.session?.wakeForImmediateReconnect()
                    if self.snapshot.activeSentences.isEmpty {
                        self.keepAlive.nudgeLocationSubscription()
                    }
                }
            }
        }

        coreLocation.onTelemetryUpdate = { [weak self] telemetry in
            Task { @MainActor [weak self] in
                self?.handleTelemetryUpdate(telemetry)
            }
        }

        LocationRefreshPresenter.shared.onGuideClosed = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleRefreshGuideClosed()
            }
        }
    }

    // MARK: - MFi Management

    public func reloadMFiSigner() {
        let loaded = CredentialStore.shared.loadActiveMFiSigner()
        activeMFiSigner = loaded.signer
        mfiSource = loaded.source
        mfiSubjectSummary = loaded.signer?.leafSubjectSummary ?? ""
    }

    public func importCustomMFi(certURL: URL, keyURL: URL) throws {
        let certAccessed = certURL.startAccessingSecurityScopedResource()
        let keyAccessed = keyURL.startAccessingSecurityScopedResource()
        defer {
            if certAccessed { certURL.stopAccessingSecurityScopedResource() }
            if keyAccessed { keyURL.stopAccessingSecurityScopedResource() }
        }
        let certData = try Data(contentsOf: certURL)
        let keyData = try Data(contentsOf: keyURL)
        let signer = try CredentialStore.shared.saveCustomMFiFiles(certData: certData, keyData: keyData)
        activeMFiSigner = signer
        mfiSource = .customDocuments
        mfiSubjectSummary = signer.leafSubjectSummary
        appendEvent(ProtocolEvent(name: "mfi_imported", detail: "Chứng chỉ mới: \(signer.leafSubjectSummary)"))
    }

    public func resetCustomMFiToBundle() {
        CredentialStore.shared.clearCustomMFiFiles()
        reloadMFiSigner()
        appendEvent(ProtocolEvent(name: "mfi_reset", detail: "Đã chuyển về chứng chỉ mặc định trong app"))
    }

    // MARK: - Verification

    public func verifyVirtualConnection() {
        guard !isVerifyingConnection else { return }
        isVerifyingConnection = true
        verificationResultMessage = nil

        Task {
            do {
                try await AccessoryLocationSession.verifyConnection()
                await MainActor.run {
                    self.isVerifyingConnection = false
                    self.isVerificationSuccess = true
                    self.verificationResultMessage = "Kết nối iAP2 phụ kiện ảo thành công! Không cần Pairing File hay VPN."
                    self.appendEvent(ProtocolEvent(name: "verify_iap2_ok", detail: "Handshake SYN/ACK hợp lệ"))
                }
            } catch {
                await MainActor.run {
                    self.isVerifyingConnection = false
                    self.isVerificationSuccess = false
                    self.verificationResultMessage = "Kiểm tra thất bại: \(error.localizedDescription)"
                    self.appendEvent(ProtocolEvent(name: "verify_iap2_fail", detail: error.localizedDescription, isError: true))
                }
            }
        }
    }

    // MARK: - Fixed (Single Point) Control

    public func startFixedLocation(
        coordinate: CLLocationCoordinate2D,
        altitude: Double? = nil,
        placeName: String,
        isoCountryCode: String? = nil,
        routeEngine: RouteSimulationEngine? = nil
    ) {
        guard let signer = ensureSignerOrAlert() else { return }

        if let routeEngine {
            boundRouteEngine = routeEngine
            routeEngine.isRunning = false
        }

        let targetAlt = altitude ?? latestRealAltitude
        let nmeaTarget = makeNMEATarget(
            coordinate: coordinate,
            altitude: targetAlt,
            isoCountryCode: isoCountryCode
        )

        let wasSessionAlive = snapshot.isRunning && (session != nil)

        activeMode = .fixed
        activeTargetCoordinate = coordinate
        activePlaceName = placeName
        interruptedSessionToResume = nil
        isRestoringRealLocation = false
        needsRestoreLocationRefresh = false
        restoreWatchdogTask?.cancel()

        CredentialStore.shared.saveLastTarget(
            latitude: coordinate.latitude,
            longitude: coordinate.longitude,
            altitude: targetAlt
        )
        CredentialStore.shared.saveInterruptedSession(
            InterruptedSessionRecord(
                placeName: placeName,
                latitude: coordinate.latitude,
                longitude: coordinate.longitude,
                altitude: targetAlt
            )
        )

        // Giữ nguyên phiên iAP2 đang chạy (kể cả khi chuyển từ Lộ trình sang Điểm đơn) để không tụt về GPS thật!
        if let activeSession = session, wasSessionAlive {
            resetDeadReckoningTracker()
            isAccessoryLocationConfirmed = false
            needsLocationServiceRefresh = false
            activeSession.replaceTrajectoryDriver(nil)
            activeSession.locationBox.set(nmeaTarget)
            activeSession.notifyLocationUpdated(resetKalman: true, burstSeconds: 12.0)
            keepAlive.pulseLocationSubscription()
            scheduleLockWatchdog()
            updateDistanceWarningBanner(to: coordinate)
            appendEvent(ProtocolEvent(
                name: "target_updated_live",
                detail: String(format: "%.5f, %.5f (%@)", coordinate.latitude, coordinate.longitude, placeName)
            ))
            return
        }

        launchSession(
            mode: .fixed,
            initialTarget: nmeaTarget,
            trajectoryDriver: nil,
            signer: signer
        )
        updateDistanceWarningBanner(to: coordinate)
    }

    // MARK: - Route Simulation Control

    public func startRouteSimulation(
        routeEngine: RouteSimulationEngine,
        isoCountryCode: String? = nil
    ) {
        guard let signer = ensureSignerOrAlert() else { return }

        boundRouteEngine = routeEngine
        let anchor = currentEffectiveCoordinate ?? latestRealCoordinate ?? CredentialStore.shared.loadLastTarget()
        let wasConfirmedRunning = (snapshot.isRunning && isAccessoryLocationConfirmed)

        Task { @MainActor [weak self] in
            guard let self else { return }
            await routeEngine.recalculateNowIfNeeded(anchor: anchor)
            guard let driver = routeEngine.buildTrajectoryDriver(
                altitude: self.latestRealAltitude,
                waitForLock: !wasConfirmedRunning
            ) else {
                self.errorAlertMessage = "Không thể khởi tạo lộ trình. Vui lòng chọn ít nhất 1 điểm đến cách vị trí hiện tại trên 2m."
                return
            }

            let rawInitial = driver.currentTargetLocation()
            let initialCoord = CLLocationCoordinate2D(latitude: rawInitial.latitude, longitude: rawInitial.longitude)

            // Convert GCJ-02 -> WGS-84 inside Mainland China if enabled
            let nmeaInitial = self.makeNMEATarget(
                coordinate: initialCoord,
                altitude: rawInitial.altitude,
                isoCountryCode: isoCountryCode
            )

            self.activeMode = .route
            self.activeTargetCoordinate = initialCoord
            self.activePlaceName = "Lộ trình \(routeEngine.waypoints.count) điểm"
            self.interruptedSessionToResume = nil
            self.isRestoringRealLocation = false
            self.needsRestoreLocationRefresh = false
            self.restoreWatchdogTask?.cancel()
            CredentialStore.shared.saveInterruptedSession(nil)

            routeEngine.isRunning = true
            routeEngine.isCompleted = false
            routeEngine.isPaused = false
            routeEngine.currentCoordinate = initialCoord

            // Nếu đã có phiên iAP2 đang chạy (vd chuyển từ Điểm đơn -> Lộ trình), KHÔNG dừng phiên!
            // Thay thế driver trực tiếp để tránh tụt về GPS thật rồi mới nhảy lại.
            if let activeSession = self.session, self.snapshot.isRunning {
                activeSession.locationBox.set(nmeaInitial)
                activeSession.replaceTrajectoryDriver(driver)
                activeSession.triggerFastBurst(seconds: 12.0)
                if driver.isWaitingForLock() {
                    self.scheduleRouteStartUnlockAssist()
                }
            } else {
                self.launchSession(
                    mode: .route,
                    initialTarget: nmeaInitial,
                    trajectoryDriver: driver,
                    signer: signer
                )
            }
            self.bindRouteEngineLiveControls(routeEngine)
            self.updateDistanceWarningBanner(to: initialCoord)
        }
    }

    public func toggleRoutePause(routeEngine: RouteSimulationEngine) {
        let nextPause = !routeEngine.isPaused
        routeEngine.isPaused = nextPause
        session?.setTrajectoryPaused(nextPause)
    }

    /// Hoàn thành sớm lộ trình đang chạy và giữ nguyên tọa độ hiện tại dưới dạng Điểm đơn (không nhảy về GPS thật).
    public func completeRouteAndPinCurrentLocation(routeEngine: RouteSimulationEngine) {
        guard let currentCoord = routeEngine.currentCoordinate ?? activeTargetCoordinate else { return }
        let alt = latestRealAltitude
        routeEngine.clearWaypoints()
        startFixedLocation(
            coordinate: currentCoord,
            altitude: alt,
            placeName: String(format: "%.5f, %.5f", currentCoord.latitude, currentCoord.longitude),
            routeEngine: routeEngine
        )
    }

    /// Xóa tuyến đang vẽ nhưng giữ nguyên vị trí hiện tại (không làm nhảy GPS).
    public func clearRoutePreservingCurrentPosition(routeEngine: RouteSimulationEngine) {
        if routeEngine.isRunning && snapshot.isRunning {
            let currentCoord = routeEngine.currentCoordinate ?? activeTargetCoordinate
            routeEngine.clearWaypoints()
            if let currentCoord {
                let targetAlt = latestRealAltitude
                let nmeaTarget = makeNMEATarget(coordinate: currentCoord, altitude: targetAlt, isoCountryCode: nil)
                routeEngine.startAnchorCoordinate = currentCoord
                activeMode = .fixed
                activeTargetCoordinate = currentCoord
                activePlaceName = String(format: "%.5f, %.5f", currentCoord.latitude, currentCoord.longitude)
                session?.replaceTrajectoryDriver(nil)
                session?.locationBox.set(nmeaTarget)
                appendEvent(ProtocolEvent(name: "route_cleared_hold_position", detail: "Đã xóa lộ trình và giữ yên tại vị trí hiện tại"))
            }
        } else {
            routeEngine.clearWaypoints()
            routeEngine.startAnchorCoordinate = currentEffectiveCoordinate
        }
    }

    // MARK: - Stop & Restore Real GPS

    public func stopAndRestore(routeEngine: RouteSimulationEngine? = nil) {
        cancelTriggerTasks()
        restoreWatchdogTask?.cancel()
        refreshCountdownTask?.cancel()
        postRefreshRecoveryTask?.cancel()

        session?.stop()
        session = nil
        backgroundSyncBox.clearAll()

        activeTargetCoordinate = nil
        activePlaceName = ""
        isAccessoryLocationConfirmed = false
        isDeadReckoningFrozen = false
        needsLocationServiceRefresh = false
        statusBannerMessage = nil
        resetDeadReckoningTracker()

        if isLocationRefreshGuideActive {
            isLocationRefreshGuideActive = false
            LocationRefreshPresenter.shared.teardown()
        }

        CredentialStore.shared.saveInterruptedSession(nil)
        interruptedSessionToResume = nil

        if let engine = routeEngine ?? boundRouteEngine {
            engine.resetProgress()
        }

        // Transition back to standalone CoreLocation to re-acquire real internal GPS
        coreLocation.setExternalFeedActive(false)
        keepAlive.stop()
        isRestoringRealLocation = true
        coreLocation.requestAndStart()
        coreLocation.requestOneShot()

        appendEvent(ProtocolEvent(name: "session_stopped", detail: "Đã ngắt phụ kiện ảo và đang khôi phục GPS thật"))
        scheduleRestoreWatchdog()
    }

    // MARK: - Jetsam Recovery

    public func resumeInterruptedSession() {
        guard let record = interruptedSessionToResume else { return }
        startFixedLocation(
            coordinate: CLLocationCoordinate2D(latitude: record.latitude, longitude: record.longitude),
            altitude: record.altitude,
            placeName: record.placeName
        )
    }

    public func dismissInterruptedSession() {
        interruptedSessionToResume = nil
        CredentialStore.shared.saveInterruptedSession(nil)
    }

    // MARK: - PiP 1-Tap Location Refresh (>15km or clingy locationd)

    public func launchOneTapLocationRefresh(skipAutoSettingsJump: Bool = false) {
        guard snapshot.isRunning else { return }
        cancelTriggerTasks()
        let countdown = effectiveRefreshCountdownSeconds(isDistant: isActiveTargetDistant)
        keepAlive.beginTransientBackgroundBridge(reason: "CompassProV3.LocationRefresh")
        isLocationRefreshGuideActive = true
        locationRefreshSawDisabled = false
        locationRefreshRetryCount = 0
        lastRestoreAuthStatus = coreLocation.authorizationStatus
        LocationRefreshPresenter.shared.startLocationRefreshGuide(
            countdownSeconds: countdown,
            isDistant: isActiveTargetDistant
        )
        session?.triggerFastBurst(seconds: max(60.0, Double(countdown) + 40.0))

        guard !skipAutoSettingsJump else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self, self.isLocationRefreshGuideActive, self.snapshot.isRunning else { return }
            self.performLocationRefreshExitAction()
        }
    }

    public func launchOneTapRestoreRefresh(skipAutoSettingsJump: Bool = false) {
        restoreWatchdogTask?.cancel()
        keepAlive.beginTransientBackgroundBridge(reason: "CompassProV3.RestoreRefresh")
        isRestoreRefreshGuideActive = true
        lastRestoreAuthStatus = coreLocation.authorizationStatus
        LocationRefreshPresenter.shared.startLocationRefreshGuide(countdownSeconds: 7, isDistant: false)
        LocationRefreshPresenter.shared.updateLocationRefresh(
            step: 1,
            headline: L10n.tr("pip.step1.headline"),
            subtitle: L10n.tr("pip.step1.restore.subtitle")
        )
        guard !skipAutoSettingsJump else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self, self.isRestoreRefreshGuideActive, !self.snapshot.isRunning else { return }
            self.performLocationRefreshExitAction()
        }
    }

    public func retryAutoLock() {
        guard snapshot.isRunning else { return }
        needsLocationServiceRefresh = false
        isDeadReckoningFrozen = false
        session?.triggerFastBurst(seconds: 15.0)
        if snapshot.activeSentences.isEmpty {
            keepAlive.pulseLocationSubscription()
            handleSessionAuthenticated()
        } else {
            session?.requestLinkReconnect(reason: "manual_retry_soft_reconnect")
            keepAlive.nudgeLocationSubscription()
            scheduleLockWatchdog()
        }
    }

    /// Không nhảy loạn vào Cài đặt nữa: thực thi theo tùy chọn người dùng (Chạy Phím tắt, Về Màn hình chính, hoặc Đứng yên).
    public func performLocationRefreshExitAction() {
        switch refreshLeaveAction {
        case .runShortcut:
            runConfiguredShortcut { [weak self] opened in
                guard !opened, let self else { return }
                self.appendEvent(ProtocolEvent(
                    name: "pip_shortcut_fallback_home",
                    detail: "Không mở được Phím tắt đã nhập, chuyển về Màn hình chính"
                ))
                _ = RLSuspendApplicationToHomeScreen()
            }
        case .minimizeToHome:
            _ = RLSuspendApplicationToHomeScreen()
            appendEvent(ProtocolEvent(name: "pip_minimize_to_home", detail: "Thu app về Màn hình chính để chạy thủ công"))
        case .stayInApp:
            appendEvent(ProtocolEvent(name: "pip_stay_in_app", detail: "Giữ PiP nổi tại chỗ"))
        }
    }

    public func testRunShortcut(completion: @escaping (Bool) -> Void) {
        runConfiguredShortcut(completion: completion)
    }

    private func runConfiguredShortcut(completion: ((Bool) -> Void)? = nil) {
        let trimmed = refreshShortcutName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            completion?(false)
            return
        }
        var comps = URLComponents()
        comps.scheme = "shortcuts"
        comps.host = "run-shortcut"
        comps.queryItems = [URLQueryItem(name: "name", value: trimmed)]
        guard let url = comps.url else {
            completion?(false)
            return
        }
        UIApplication.shared.open(url, options: [:]) { [weak self] success in
            Task { @MainActor [weak self] in
                self?.appendEvent(ProtocolEvent(
                    name: success ? "pip_shortcut_opened" : "pip_shortcut_failed",
                    detail: "Shortcut: \(trimmed)",
                    isError: !success
                ))
                completion?(success)
            }
        }
    }

    // MARK: - Private Session Launch & Helpers

    private func ensureSignerOrAlert() -> RLMFiSigner? {
        if let activeMFiSigner { return activeMFiSigner }
        reloadMFiSigner()
        if let activeMFiSigner { return activeMFiSigner }
        errorAlertMessage = L10n.tr("error.mfi_unavailable")
        return nil
    }

    private func makeNMEATarget(
        coordinate: CLLocationCoordinate2D,
        altitude: Double,
        isoCountryCode: String?
    ) -> TargetLocation {
        let wgs: CLLocationCoordinate2D
        if gcj02CorrectionEnabled
            && CoordinateTransform.shouldApplyGCJ02(lat: coordinate.latitude, lon: coordinate.longitude, isoCountryCode: isoCountryCode) {
            wgs = CoordinateTransform.gcj02ToWGS84(lat: coordinate.latitude, lon: coordinate.longitude)
        } else {
            wgs = coordinate
        }
        return TargetLocation(latitude: wgs.latitude, longitude: wgs.longitude, altitude: altitude)
    }

    private func updateDistanceWarningBanner(to coordinate: CLLocationCoordinate2D) {
        if let km = distanceKmFromReal(to: coordinate), km > 15.0 {
            statusBannerMessage = String(
                format: "Khoảng cách %.0f km (>15 km). Nếu chưa nhảy vị trí, hãy tắt Wi-Fi trong Cài đặt hoặc bấm \"Làm mới GPS\".",
                km
            )
        } else {
            statusBannerMessage = nil
        }
    }

    private func bindRouteEngineLiveControls(_ engine: RouteSimulationEngine) {
        engine.onLiveSpeedChanged = { [weak self, weak engine] mps in
            guard let self else { return }
            self.session?.setTrajectorySpeed(mps)
            if let engine {
                self.session?.updateTrajectorySegmentSpeeds(
                    engine.currentSegmentSpeedsMps(),
                    fallbackGlobalSpeedMps: mps
                )
            }
        }
        engine.onLiveSegmentSpeedsChanged = { [weak self] speedMpsByID, fallbackGlobalMps in
            self?.session?.updateTrajectorySegmentSpeeds(
                speedMpsByID,
                fallbackGlobalSpeedMps: fallbackGlobalMps
            )
        }
        engine.onLivePresetChanged = { [weak self] preset in
            self?.session?.setTrajectoryPreset(preset)
        }
        engine.onLiveUsePerSegmentChanged = { [weak self, weak engine] enabled in
            guard let self else { return }
            self.session?.setTrajectoryUsePerSegmentSpeeds(enabled)
            if let engine {
                let mps = engine.globalSpeedKmh / 3.6
                self.session?.setTrajectorySpeed(mps)
                self.session?.updateTrajectorySegmentSpeeds(
                    engine.currentSegmentSpeedsMps(),
                    fallbackGlobalSpeedMps: mps
                )
            }
        }
        engine.onLiveLoopModeChanged = { _ in
            // Luôn để onLiveRouteRebuilt tính xong chặng nối mới thay driver để tránh nhảy vị trí
        }
        engine.onLiveRouteRebuilt = { [weak self, weak engine] in
            guard let self, let engine,
                  self.snapshot.isRunning,
                  self.activeMode == .route,
                  let activeSession = self.session,
                  let snap = activeSession.currentTrajectorySnapshot() else { return }
            let oldTarget = activeSession.currentComparisonLocation()
            if let rebuiltDriver = engine.buildTrajectoryDriver(
                altitude: self.latestRealAltitude,
                waitForLock: snap.isWaiting,
                initialDistanceMeters: snap.distanceMeters,
                initialLapCount: snap.lapCount,
                initialSpeedMps: snap.speedMps,
                initiallyPaused: snap.isPaused
            ) {
                let candidateTarget = rebuiltDriver.currentTargetLocation()
                let gap = RouteGeometry.distanceMeters(
                    lat1: oldTarget.latitude, lon1: oldTarget.longitude,
                    lat2: candidateTarget.latitude, lon2: candidateTarget.longitude
                )
                if gap <= 15.0 {
                    activeSession.replaceTrajectoryDriver(rebuiltDriver)
                } else {
                    // Nếu vị trí đang chạy bị lệch khỏi tuyến mới (>15m, vd tắt vòng lặp khi đang trên đường nối Cuối->1),
                    // tự nối tuyến mới bắt đầu ngay từ tọa độ hiện tại để xe chạy nối tiếp không nhảy cóc.
                    let oldCoord = CLLocationCoordinate2D(latitude: oldTarget.latitude, longitude: oldTarget.longitude)
                    Task { @MainActor [weak self, weak engine] in
                        guard let self, let engine,
                              self.snapshot.isRunning,
                              self.activeMode == .route else { return }
                        await engine.rebuildContinuationFromCurrentPosition(oldCoord)
                        guard let latestSession = self.session,
                              let latestSnap = latestSession.currentTrajectorySnapshot(),
                              let safeDriver = engine.buildTrajectoryDriver(
                                altitude: self.latestRealAltitude,
                                waitForLock: latestSnap.isWaiting,
                                initialDistanceMeters: 0.0,
                                initialLapCount: latestSnap.lapCount,
                                initialSpeedMps: latestSnap.speedMps,
                                initiallyPaused: latestSnap.isPaused
                              ) else { return }
                        latestSession.replaceTrajectoryDriver(safeDriver)
                    }
                }
            }
        }
        engine.onLiveRealisticMotionChanged = { [weak self] enabled in
            self?.session?.setTrajectoryRealisticMotion(enabled)
        }
        engine.onLiveBriefStopsChanged = { [weak self] enabled in
            self?.session?.setTrajectoryBriefStops(enabled)
        }
    }

    private func launchSession(
        mode: LocationControlMode,
        initialTarget: TargetLocation,
        trajectoryDriver: TrajectoryDriver?,
        signer: RLMFiSigner
    ) {
        cancelTriggerTasks()
        session?.stop()

        isAccessoryLocationConfirmed = false
        isDeadReckoningFrozen = false
        needsLocationServiceRefresh = false
        consecutiveLockLossCount = 0
        resetDeadReckoningTracker()

        keepAlive.prepareForSession()
        coreLocation.setExternalFeedActive(true)
        let syncBox = self.backgroundSyncBox

        let newSession = AccessoryLocationSession(
            initialLocation: initialTarget,
            microJitterEnabled: microJitterEnabled,
            trajectoryDriver: trajectoryDriver,
            onEvent: { [weak self] ev in
                Task { @MainActor [weak self] in
                    self?.appendEvent(ev)
                    if ev.isError,
                       ev.detail.contains("Không tương thích") || ev.detail.contains("incompatible") || ev.detail.contains("Thiếu chứng chỉ") {
                        self?.errorAlertMessage = ev.detail
                    }
                }
            },
            onSnapshot: { [weak self] snap in
                if !syncBox.foregroundState() && snap.isRunning {
                    syncBox.storeBackgroundSnapshot(snap)
                    return
                }
                Task { @MainActor [weak self] in
                    self?.applySessionSnapshot(snap)
                }
            },
            onTrajectoryProgress: { [weak self] progress in
                if !syncBox.foregroundState() && !progress.isCompleted && !progress.isPaused {
                    syncBox.storeBackgroundProgress(progress)
                    return
                }
                Task { @MainActor [weak self] in
                    self?.applyLiveTrajectoryProgress(progress)
                }
            },
            onAuthenticated: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleSessionAuthenticated()
                }
            },
            onLocationRequested: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleLocationRequestedBySystem()
                }
            },
            onLocationStopped: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleLocationStoppedBySystem()
                }
            },
            onSubscriptionRestarted: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.scheduleLockWatchdog()
                }
            },
            onReconnecting: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.isAccessoryLocationConfirmed = false
                    self?.resetDeadReckoningTracker()
                }
            }
        )

        if let real = latestRealCoordinate {
            newSession.setFallbackRealLocation(
                TargetLocation(latitude: real.latitude, longitude: real.longitude, altitude: latestRealAltitude)
            )
        }

        self.session = newSession
        let config = SessionConfiguration(mode: .send, intervalSeconds: intervalSeconds, durationSeconds: 0)
        newSession.start(configuration: config, mfiSigner: signer)
        appendEvent(ProtocolEvent(name: "session_started", detail: "Chế độ: \(mode.title)"))
    }

    // MARK: - Protocol & Telemetry Watchdogs

    private func handleSessionAuthenticated(forceRestartLocation: Bool = false) {
        guard snapshot.isRunning else { return }
        keepAlive.activateLocationSubscription(forceRestart: forceRestartLocation)
        coreLocation.nudgeForAccessoryLock()
        scheduleSubscriptionPulse()
        scheduleLockWatchdog()
    }

    private func handleLocationRequestedBySystem() {
        subscriptionPulseTask?.cancel()
        subscriptionPulseTask = nil
        unexpectedStopRecoveryTask?.cancel()
        unexpectedStopRecoveryTask = nil
        locationStopDebounceTask?.cancel()
        locationStopDebounceTask = nil

        if isLocationRefreshGuideActive {
            if locationRefreshSawDisabled {
                refreshCountdownTask?.cancel()
                refreshCountdownTask = nil
                LocationRefreshPresenter.shared.updateLocationRefresh(
                    step: 3,
                    headline: L10n.tr("pip.step3.subscribed.headline"),
                    subtitle: L10n.tr("pip.step3.subscribed.subtitle")
                )
                session?.triggerFastBurst(seconds: 25.0)
                schedulePostRefreshRecoveryWatchdog()
            }
            return
        }
        scheduleLockWatchdog()
        if activeMode == .route && snapshot.isRunning {
            scheduleRouteStartUnlockAssist()
        }
    }

    private func handleLocationStoppedBySystem() {
        isAccessoryLocationConfirmed = false
        consecutiveLockLossCount = 0
        resetDeadReckoningTracker()
        session?.markCoreLocationConfirmed(false)

        if isLocationRefreshGuideActive && !locationRefreshSawDisabled {
            locationStopDebounceTask?.cancel()
            locationStopDebounceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 900_000_000)
                guard !Task.isCancelled,
                      let self,
                      self.isLocationRefreshGuideActive,
                      !self.locationRefreshSawDisabled,
                      self.snapshot.isRunning,
                      self.snapshot.activeSentences.isEmpty else { return }
                self.locationRefreshSawDisabled = true
                self.startLocationRefreshCountdown()
            }
            return
        }

        if !isLocationRefreshGuideActive && snapshot.isRunning {
            unexpectedStopRecoveryTask?.cancel()
            unexpectedStopRecoveryTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled,
                      let self,
                      self.snapshot.isRunning,
                      !self.isLocationRefreshGuideActive,
                      self.snapshot.activeSentences.isEmpty else { return }
                self.appendEvent(ProtocolEvent(name: "auto_subscription_recovery", detail: "Tự đánh thức 0xFFFA sau khi hệ thống tạm dừng"))
                self.handleSessionAuthenticated(forceRestartLocation: false)
            }
        }
    }

    private func handleTelemetryUpdate(_ telemetry: LiveLocationTelemetry) {
        lastTelemetry = telemetry

        // Cache genuine non-accessory GPS whenever idle
        if !snapshot.isRunning,
           telemetry.isProducedByAccessory != true,
           telemetry.isSimulatedBySoftware != true,
           Date().timeIntervalSince(telemetry.timestamp) < 15.0 {
            let realCoord = CLLocationCoordinate2D(latitude: telemetry.latitude, longitude: telemetry.longitude)
            latestRealCoordinate = realCoord
            latestRealAltitude = telemetry.altitude
            CredentialStore.shared.saveCachedRealLocation(
                TargetLocation(latitude: telemetry.latitude, longitude: telemetry.longitude, altitude: telemetry.altitude)
            )

            if isRestoringRealLocation {
                isRestoringRealLocation = false
                needsRestoreLocationRefresh = false
                restoreWatchdogTask?.cancel()
                if isRestoreRefreshGuideActive {
                    isRestoreRefreshGuideActive = false
                    LocationRefreshPresenter.shared.finishLocationRefresh(
                        succeeded: true,
                        message: L10n.tr("pip.finish.restored.message"),
                        headline: L10n.tr("pip.finish.restored.headline")
                    )
                }
            }
            return
        }

        guard snapshot.isRunning, let activeSession = session else { return }
        guard Date().timeIntervalSince(telemetry.timestamp) < 12.0 else { return }

        let expected = activeSession.currentComparisonLocation()
        let dist = RouteGeometry.distanceMeters(
            lat1: telemetry.latitude, lon1: telemetry.longitude,
            lat2: expected.latitude, lon2: expected.longitude
        )
        let threshold = max(85.0, telemetry.horizontalAccuracy * 1.5)
        let confirmed = (telemetry.isProducedByAccessory == true) && (dist <= threshold)

        if confirmed {
            consecutiveLockLossCount = 0
            resetDeadReckoningTracker()
            isDeadReckoningFrozen = false
            needsLocationServiceRefresh = false

            if !isAccessoryLocationConfirmed {
                isAccessoryLocationConfirmed = true
                activeSession.markCoreLocationConfirmed(true)
                appendEvent(ProtocolEvent(
                    name: "corelocation_confirmed",
                    detail: String(format: "iOS đã khóa GPS phụ kiện (lệch %.1fm)", dist)
                ))
            }

            if isLocationRefreshGuideActive {
                isLocationRefreshGuideActive = false
                locationRefreshRetryCount = 0
                refreshCountdownTask?.cancel()
                postRefreshRecoveryTask?.cancel()
                keepAlive.endTransientBackgroundBridge()
                LocationRefreshPresenter.shared.finishLocationRefresh(
                    succeeded: true,
                    message: L10n.format("pip.finish.succeeded.message", activePlaceName)
                )
            }
        } else {
            if isAccessoryLocationConfirmed {
                consecutiveLockLossCount += 1
                if consecutiveLockLossCount >= 3 {
                    isAccessoryLocationConfirmed = false
                    // Không đóng băng xe giữa lộ trình khi GPS CoreLocation chỉ lệch/trễ nhịp lúc xe đang chạy.
                    if activeMode != .route || snapshot.activeSentences.isEmpty || isDeadReckoningFrozen {
                        activeSession.markCoreLocationConfirmed(false)
                    }
                }
            }

            // Detect iOS CLNmeaScreener dead_reckoning_screening_block (>15 km snapback)
            if telemetry.verticalAccuracy >= 20.0 {
                let moved = RouteGeometry.distanceMeters(
                    lat1: prevDRLat, lon1: prevDRLon,
                    lat2: telemetry.latitude, lon2: telemetry.longitude
                )
                if telemetry.verticalAccuracy > prevVertAcc && (prevVertAcc == 0 || moved < 1.5) {
                    consecutiveVertAccIncreases += 1
                } else {
                    consecutiveVertAccIncreases = 0
                }
                prevVertAcc = telemetry.verticalAccuracy
                prevDRLat = telemetry.latitude
                prevDRLon = telemetry.longitude

                if consecutiveVertAccIncreases >= 6 && !isDeadReckoningFrozen {
                    isDeadReckoningFrozen = true
                    needsLocationServiceRefresh = true
                    appendEvent(ProtocolEvent(
                        name: "dead_reckoning_screening_block",
                        detail: "Phát hiện locationd giữ GPS cũ (>15km / Wi-Fi định vị). Nên tắt Wi-Fi trong Cài đặt hoặc bấm Làm mới GPS.",
                        isError: true
                    ))
                }
            } else {
                resetDeadReckoningTracker()
            }
        }
    }

    private func handleAuthorizationChange(_ status: CLAuthorizationStatus) {
        let prev = lastRestoreAuthStatus
        lastRestoreAuthStatus = status

        if isLocationRefreshGuideActive && snapshot.isRunning {
            if status == .denied || status == .restricted {
                locationStopDebounceTask?.cancel()
                if !locationRefreshSawDisabled {
                    locationRefreshSawDisabled = true
                    startLocationRefreshCountdown()
                }
            } else if locationRefreshSawDisabled,
                      (prev == .denied || prev == .restricted),
                      (status == .authorizedAlways || status == .authorizedWhenInUse) {
                refreshCountdownTask?.cancel()
                LocationRefreshPresenter.shared.updateLocationRefresh(
                    step: 3,
                    headline: L10n.tr("pip.step3.reopened.headline"),
                    subtitle: L10n.tr("pip.step3.reopened.subtitle")
                )
                session?.triggerFastBurst(seconds: 25.0)
                schedulePostRefreshRecoveryWatchdog()
            }
            return
        }

        guard isRestoreRefreshGuideActive else { return }
        if status == .denied || status == .restricted {
            startRestoreRefreshCountdown()
        } else if (prev == .denied || prev == .restricted),
                  (status == .authorizedAlways || status == .authorizedWhenInUse) {
            refreshCountdownTask?.cancel()
            LocationRefreshPresenter.shared.updateLocationRefresh(
                step: 3,
                headline: L10n.tr("pip.step3.restoring.headline"),
                subtitle: L10n.tr("pip.step3.restoring.subtitle")
            )
            coreLocation.requestAndStart()
            coreLocation.pulseForAccessoryLock(requestSingleFix: true)
        }
    }

    private func handleRefreshGuideClosed() {
        let wasInjection = isLocationRefreshGuideActive
        let wasRestore = isRestoreRefreshGuideActive
        isLocationRefreshGuideActive = false
        isRestoreRefreshGuideActive = false
        locationRefreshSawDisabled = false
        refreshCountdownTask?.cancel()
        postRefreshRecoveryTask?.cancel()

        if wasInjection && snapshot.isRunning {
            keepAlive.endTransientBackgroundBridge()
            if !isAccessoryLocationConfirmed {
                if snapshot.activeSentences.isEmpty {
                    handleSessionAuthenticated(forceRestartLocation: false)
                } else {
                    scheduleLockWatchdog()
                }
            }
        }
        if wasRestore && !snapshot.isRunning {
            keepAlive.endTransientBackgroundBridge()
        }
    }

    // MARK: - Countdown & Watchdog Tasks

    private func scheduleSubscriptionPulse() {
        subscriptionPulseTask?.cancel()
        subscriptionPulseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled, let self, self.snapshot.isRunning, self.snapshot.activeSentences.isEmpty else { return }
            self.keepAlive.nudgeLocationSubscription()
        }
    }

    private func scheduleLockWatchdog() {
        lockWatchdogTask?.cancel()
        lockWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 7_500_000_000)
            guard !Task.isCancelled,
                  let self,
                  self.snapshot.isRunning,
                  !self.isAccessoryLocationConfirmed,
                  !self.isLocationRefreshGuideActive else { return }
            self.needsLocationServiceRefresh = true
            self.session?.triggerFastBurst(seconds: 15.0)
            self.keepAlive.nudgeLocationSubscription()
        }
    }

    private func scheduleRestoreWatchdog() {
        restoreWatchdogTask?.cancel()
        restoreWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled, let self, !self.snapshot.isRunning, self.isRestoringRealLocation else { return }
            self.needsRestoreLocationRefresh = true
        }
    }

    /// Tự động mở khóa xuất phát lộ trình sau ~1.2s khi 0xFFFA đã hoạt động,
    /// tránh kẹt vĩnh viễn nếu điểm bắt đầu trùng ngay vị trí GPS thật của máy.
    private func scheduleRouteStartUnlockAssist() {
        routeStartUnlockTask?.cancel()
        routeStartUnlockTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled,
                  let self,
                  self.snapshot.isRunning,
                  self.activeMode == .route,
                  !self.snapshot.activeSentences.isEmpty,
                  let activeSession = self.session,
                  activeSession.isTrajectoryWaitingForLock() else { return }
            activeSession.releaseTrajectoryStartLock()
            activeSession.triggerFastBurst(seconds: 12.0)
            self.appendEvent(ProtocolEvent(
                name: "route_auto_started",
                detail: "Đã mở khóa xuất phát lộ trình theo 0xFFFA"
            ))
        }
    }

    private func startLocationRefreshCountdown() {
        refreshCountdownTask?.cancel()
        postRefreshRecoveryTask?.cancel()
        keepAlive.beginTransientBackgroundBridge(reason: "CompassProV3.RefreshCountdown")
        let base = effectiveRefreshCountdownSeconds(isDistant: isActiveTargetDistant)
        let raw = locationRefreshRetryCount > 0 ? max(base, 25) : base
        let total = max(5, min(30, raw))

        refreshCountdownTask = Task { @MainActor [weak self] in
            for remaining in stride(from: total, through: 1, by: -1) {
                guard !Task.isCancelled, let self, self.isLocationRefreshGuideActive else { return }
                LocationRefreshPresenter.shared.updateLocationRefresh(
                    step: 2,
                    headline: L10n.tr("pip.step2.headline"),
                    subtitle: L10n.tr("pip.step2.subtitle"),
                    countdown: remaining
                )
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            guard !Task.isCancelled, let self, self.isLocationRefreshGuideActive else { return }
            LocationRefreshPresenter.shared.updateLocationRefresh(
                step: 3,
                headline: L10n.tr("pip.step3.enable.headline"),
                subtitle: L10n.tr("pip.step3.enable.subtitle"),
                countdown: 0
            )
        }
    }

    private func startRestoreRefreshCountdown() {
        refreshCountdownTask?.cancel()
        refreshCountdownTask = Task { @MainActor [weak self] in
            for remaining in stride(from: 6, through: 1, by: -1) {
                guard !Task.isCancelled, let self, self.isRestoreRefreshGuideActive else { return }
                LocationRefreshPresenter.shared.updateLocationRefresh(
                    step: 2,
                    headline: L10n.tr("pip.step2.restore.headline"),
                    subtitle: L10n.tr("pip.step2.subtitle"),
                    countdown: remaining
                )
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            guard !Task.isCancelled, let self, self.isRestoreRefreshGuideActive else { return }
            LocationRefreshPresenter.shared.updateLocationRefresh(
                step: 3,
                headline: L10n.tr("pip.step3.enable.headline"),
                subtitle: L10n.tr("pip.step3.restore.subtitle"),
                countdown: 0
            )
        }
    }

    private func schedulePostRefreshRecoveryWatchdog() {
        postRefreshRecoveryTask?.cancel()
        postRefreshRecoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled, let self, self.snapshot.isRunning, self.isLocationRefreshGuideActive else { return }
            if self.isAccessoryLocationConfirmed { return }
            if self.snapshot.activeSentences.isEmpty {
                self.keepAlive.refreshAfterLocationToggle()
                self.keepAlive.nudgeLocationSubscription()
            }

            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled, self.snapshot.isRunning, self.isLocationRefreshGuideActive else { return }
            if self.isAccessoryLocationConfirmed { return }
            self.session?.triggerFastBurst(seconds: 20.0)
            self.keepAlive.nudgeLocationSubscription()

            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled, self.snapshot.isRunning, self.isLocationRefreshGuideActive else { return }
            if self.isAccessoryLocationConfirmed { return }
            if self.snapshot.activeSentences.isEmpty {
                self.session?.requestLinkReconnect(reason: "post_refresh_sub_timeout")
                self.keepAlive.nudgeLocationSubscription()
            }

            try? await Task.sleep(nanoseconds: 4_500_000_000)
            guard !Task.isCancelled, self.snapshot.isRunning, self.isLocationRefreshGuideActive else { return }
            if self.isAccessoryLocationConfirmed { return }
            self.locationRefreshRetryCount += 1
            self.locationRefreshSawDisabled = false
            self.needsLocationServiceRefresh = true
            let nextSecs = min(30, max(self.effectiveRefreshCountdownSeconds(isDistant: self.isActiveTargetDistant), 25))
            LocationRefreshPresenter.shared.updateLocationRefresh(
                step: 1,
                headline: L10n.tr("pip.step3.retry_longer.headline"),
                subtitle: L10n.format("pip.step3.retry_longer.subtitle", nextSecs)
            )
        }
    }

    private func resetDeadReckoningTracker() {
        consecutiveVertAccIncreases = 0
        prevVertAcc = 0
        prevDRLat = 0
        prevDRLon = 0
    }

    private func cancelTriggerTasks() {
        lockWatchdogTask?.cancel()
        lockWatchdogTask = nil
        subscriptionPulseTask?.cancel()
        subscriptionPulseTask = nil
        unexpectedStopRecoveryTask?.cancel()
        unexpectedStopRecoveryTask = nil
        locationStopDebounceTask?.cancel()
        locationStopDebounceTask = nil
        routeStartUnlockTask?.cancel()
        routeStartUnlockTask = nil
    }

    private func appendEvent(_ event: ProtocolEvent) {
        events.insert(event, at: 0)
        if events.count > maxEventCount {
            events.removeLast(events.count - maxEventCount)
        }
    }
}
