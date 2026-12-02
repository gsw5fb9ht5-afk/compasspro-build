import Combine
import CoreLocation
import MapKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Search Completer Helper

@MainActor
private final class MapSearchCompleter: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    @Published var queryFragment: String = "" {
        didSet {
            let trimmed = queryFragment.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                results = []
                completer.queryFragment = ""
            } else {
                completer.queryFragment = trimmed
            }
        }
    }

    @Published var results: [MKLocalSearchCompletion] = []
    private let completer = MKLocalSearchCompleter()

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest, .query]
    }

    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        let items = Array(completer.results.prefix(8))
        Task { @MainActor [weak self] in
            self?.results = items
        }
    }

    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        Task { @MainActor [weak self] in
            self?.results = []
        }
    }

    /// Parses "lat, lon" strings pasted into the search box.
    func parsedDirectCoordinate() -> CLLocationCoordinate2D? {
        let cleaned = queryFragment
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ";", with: ",")
        let parts = cleaned.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard parts.count == 2,
              let lat = L10n.parseDouble(parts[0]),
              let lon = L10n.parseDouble(parts[1]),
              (-90.0...90.0).contains(lat),
              (-180.0...180.0).contains(lon) else {
            return nil
        }
        let coord = CLLocationCoordinate2D(latitude: lat, longitude: lon)
        return CLLocationCoordinate2DIsValid(coord) ? coord : nil
    }
}

@MainActor
private final class ReverseGeocodeHelper: ObservableObject {
    private let geocoder = CLGeocoder()
    private var generation: UInt64 = 0

    func lookup(
        _ coord: CLLocationCoordinate2D,
        completion: @escaping @MainActor (String, String?) -> Void
    ) {
        geocoder.cancelGeocode()
        generation &+= 1
        let expectedGen = generation
        let location = CLLocation(latitude: coord.latitude, longitude: coord.longitude)
        geocoder.reverseGeocodeLocation(location) { [weak self] placemarks, _ in
            guard let place = placemarks?.first else { return }
            let parts = [place.name, place.subLocality, place.locality ?? place.administrativeArea]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            var unique: [String] = []
            for p in parts where !unique.contains(p) {
                unique.append(p)
            }
            let title = unique.prefix(2).joined(separator: ", ")
            let iso = place.isoCountryCode
            Task { @MainActor [weak self] in
                guard let self, self.generation == expectedGen else { return }
                if !title.isEmpty {
                    completion(title, iso)
                }
            }
        }
    }
}

// MARK: - Main Map & Simulation View

public struct LocSimView: View {
    @ObservedObject public var bridge: VirtualAccessoryBridge
    @ObservedObject public var routeEngine: RouteSimulationEngine
    @ObservedObject public var bookmarkManager: BookmarkManager
    @Binding public var mode: LocationControlMode

    @StateObject private var searchCompleter = MapSearchCompleter()
    @StateObject private var reverseGeocoder = ReverseGeocodeHelper()

    // Map & Preview State
    @State private var focusCoordinate: CLLocationCoordinate2D?
    @State private var zoomTrigger = UUID()

    @State private var previewPinCoordinate: CLLocationCoordinate2D?
    @State private var previewPlaceName: String = "Điểm đã chọn"
    @State private var previewISOCountry: String?

    // UI Sheets & Alerts
    @State private var showBookmarksSheet = false
    @State private var showSegmentSpeedSheet = false
    @State private var showGPXImporter = false
    @State private var showManualCoordAlert = false
    @State private var manualLatText = ""
    @State private var manualLonText = ""
    @State private var showSaveBookmarkPrompt = false
    @State private var newBookmarkTitle = ""
    @State private var showStopConfirmation = false
    @State private var isRouteCardMinimized = false

    public init(
        bridge: VirtualAccessoryBridge,
        routeEngine: RouteSimulationEngine,
        bookmarkManager: BookmarkManager,
        mode: Binding<LocationControlMode>
    ) {
        self.bridge = bridge
        self.routeEngine = routeEngine
        self.bookmarkManager = bookmarkManager
        self._mode = mode
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            CustomMapView(
                focusCoordinate: $focusCoordinate,
                zoomTrigger: $zoomTrigger,
                mode: mode,
                previewPinCoordinate: previewPinCoordinate,
                previewPlaceName: previewPlaceName,
                activeFixedCoordinate: (bridge.isSessionRunning && bridge.activeMode == .fixed) ? bridge.activeTargetCoordinate : nil,
                isAccessoryConfirmed: bridge.isAccessoryLocationConfirmed,
                startAnchorCoordinate: routeEngine.startAnchorCoordinate,
                waypoints: routeEngine.waypoints,
                leadInPath: routeEngine.leadInPath,
                mainSegmentPaths: routeEngine.mainSegmentPaths,
                loopClosingPath: routeEngine.loopClosingPath,
                movingVehicleCoordinate: (bridge.isSessionRunning && bridge.activeMode == .route) ? (routeEngine.currentCoordinate ?? bridge.activeTargetCoordinate) : nil,
                transportPreset: routeEngine.transportPreset,
                initialFallbackCoordinate: initialMapCoordinate,
                onMapTap: handleMapTap,
                onPreviewPinMoved: handlePreviewPinMoved
            )
            .ignoresSafeArea(edges: .top)

            // Top overlay controls (Search + Mode Picker + Recovery/Warning Banners)
            VStack(spacing: 8) {
                topBarSection
                searchBarSection
                bannersSection
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)

            // Bottom-Right Floating Zoom-to-Location Button with dynamic padding
            HStack {
                Spacer()
                Button {
                    focusCoordinate = bridge.currentEffectiveCoordinate ?? initialMapCoordinate
                    zoomTrigger = UUID()
                } label: {
                    Image(systemName: bridge.isSessionRunning ? "location.fill" : "location")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundColor(bridge.isAccessoryLocationConfirmed ? .green : .accentColor)
                        .frame(width: 44, height: 44)
                        .background(.ultraThinMaterial, in: Circle())
                        .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
                }
            }
            .padding(.trailing, 14)
            .padding(.bottom, dynamicZoomButtonBottomPadding)
            .animation(.easeInOut(duration: 0.2), value: dynamicZoomButtonBottomPadding)

            // Bottom HUD / Action Cards
            bottomActionOverlay
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
        }
        .onAppear {
            if mode == .route {
                routeEngine.updateStartAnchorIfIdle(bridge.currentEffectiveCoordinate)
            }
        }
        .onChange(of: mode) { newMode in
            if newMode == .route {
                previewPinCoordinate = nil
                routeEngine.updateStartAnchorIfIdle(bridge.currentEffectiveCoordinate)
            }
        }
        .onReceive(bridge.$latestRealCoordinate) { newReal in
            if mode == .route && !routeEngine.isRunning && !showSegmentSpeedSheet {
                routeEngine.updateStartAnchorIfIdle(bridge.currentEffectiveCoordinate ?? newReal)
            }
        }
        .sheet(isPresented: $showBookmarksSheet) {
            BookMarkSlider(
                bookmarkManager: bookmarkManager,
                currentCoordinate: previewPinCoordinate ?? bridge.currentEffectiveCoordinate
            ) { selected in
                handlePickedCoordinate(selected.coordinate, name: selected.name, isoCountry: nil)
            }
        }
        .sheet(isPresented: $showSegmentSpeedSheet) {
            SegmentSpeedSheet(routeEngine: routeEngine)
        }
        .fileImporter(
            isPresented: $showGPXImporter,
            allowedContentTypes: [.data, .item],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                importGPXFile(url)
            }
        }
        .alert("Nhập tọa độ thủ công", isPresented: $showManualCoordAlert) {
            TextField("Vĩ độ (ví dụ: 21.0285)", text: $manualLatText)
                .keyboardType(.numbersAndPunctuation)
            TextField("Kinh độ (ví dụ: 105.8542)", text: $manualLonText)
                .keyboardType(.numbersAndPunctuation)
            Button("Đi tới") {
                if let lat = L10n.parseDouble(manualLatText),
                   let lon = L10n.parseDouble(manualLonText),
                   (-90.0...90.0).contains(lat),
                   (-180.0...180.0).contains(lon) {
                    let coord = CLLocationCoordinate2D(latitude: lat, longitude: lon)
                    handlePickedCoordinate(coord, name: String(format: "%.4f, %.4f", lat, lon), isoCountry: nil)
                }
            }
            Button("Hủy", role: .cancel) {}
        }
        .alert("Lưu vị trí hiện tại", isPresented: $showSaveBookmarkPrompt) {
            TextField("Tên vị trí", text: $newBookmarkTitle)
            Button("Lưu") {
                if let coord = previewPinCoordinate ?? bridge.activeTargetCoordinate {
                    bookmarkManager.addBookmark(name: newBookmarkTitle, coordinate: coord)
                }
            }
            Button("Hủy", role: .cancel) {}
        }
        .alert("Dừng giả lập vị trí?", isPresented: $showStopConfirmation) {
            if bridge.activeMode == .route && routeEngine.isRunning {
                Button("Giữ đứng yên tại đây") {
                    bridge.completeRouteAndPinCurrentLocation(routeEngine: routeEngine)
                    mode = .fixed
                }
            }
            Button("Dừng & Về GPS thật", role: .destructive) {
                previewPinCoordinate = nil
                bridge.stopAndRestore(routeEngine: routeEngine)
            }
            Button("Tiếp tục chạy", role: .cancel) {}
        } message: {
            if !bridge.isSessionRunning {
                Text("Hiện chưa bật giả lập. Bấm Dừng nếu bạn muốn làm mới và kéo lại GPS thật của thiết bị.")
            } else if bridge.activeMode == .route {
                Text("Bạn có thể giữ nguyên vị trí hiện tại (Điểm đơn) hoặc ngắt phụ kiện ảo để về GPS thật.")
            } else {
                Text("Thiết bị sẽ ngắt phụ kiện GPS ảo và khôi phục lại tọa độ thực tế từ cảm biến máy.")
            }
        }
        .alert("Thông báo Virtual Accessory", isPresented: Binding(
            get: { bridge.errorAlertMessage != nil },
            set: { if !$0 { bridge.errorAlertMessage = nil } }
        )) {
            Button("Đóng", role: .cancel) {}
        } message: {
            Text(bridge.errorAlertMessage ?? "")
        }
    }

    // MARK: - Computed Helpers

    private var initialMapCoordinate: CLLocationCoordinate2D? {
        bridge.currentEffectiveCoordinate
            ?? CredentialStore.shared.loadLastTarget()
    }

    private var dynamicZoomButtonBottomPadding: CGFloat {
        if previewPinCoordinate != nil { return 165 }
        if mode == .fixed {
            if bridge.isSessionRunning && bridge.activeMode == .fixed { return 130 }
            return 24
        } else {
            if isRouteCardMinimized { return 125 }
            return 275
        }
    }

    // MARK: - Top Controls & Search

    private var topBarSection: some View {
        HStack(spacing: 6) {
            Picker("Chế độ", selection: $mode) {
                Text("Điểm đơn").tag(LocationControlMode.fixed)
                Text("Lộ trình").tag(LocationControlMode.route)
            }
            .pickerStyle(.segmented)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))

            Button {
                showBookmarksSheet = true
            } label: {
                Image(systemName: "bookmark.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 34, height: 34)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
            }

            Button {
                showStopConfirmation = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "stop.circle.fill")
                        .font(.system(size: 14, weight: .bold))
                    Text("Dừng")
                        .font(.caption.weight(.bold))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 8)
                .frame(height: 34)
                .background(
                    (bridge.isSessionRunning ? Color.red : Color.red.opacity(0.65)),
                    in: RoundedRectangle(cornerRadius: 10)
                )
            }

            Menu {
                Button {
                    manualLatText = ""
                    manualLonText = ""
                    showManualCoordAlert = true
                } label: {
                    Label("Nhập tọa độ thủ công", systemImage: "number")
                }

                Button {
                    showGPXImporter = true
                } label: {
                    Label("Nhập lộ trình từ tệp GPX", systemImage: "doc.badge.plus")
                }

                if bridge.isSessionRunning {
                    Divider()
                    Button {
                        bridge.launchOneTapLocationRefresh()
                    } label: {
                        Label("Làm mới GPS (PiP)", systemImage: "arrow.triangle.2.circlepath")
                    }
                    Button {
                        bridge.retryAutoLock()
                    } label: {
                        Label("Thử khóa lại iAP2", systemImage: "bolt.horizontal.circle")
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 38, height: 34)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private var searchBarSection: some View {
        VStack(spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)

                TextField("Tìm địa điểm hoặc dán tọa độ (lat, lon)...", text: $searchCompleter.queryFragment)
                .textInputAutocapitalization(.never)
                .disableAutocorrection(true)

                if !searchCompleter.queryFragment.isEmpty {
                    Button {
                        searchCompleter.queryFragment = ""
                        searchCompleter.results = []
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
            .shadow(color: .black.opacity(0.08), radius: 4, y: 2)

            let directCoord = searchCompleter.parsedDirectCoordinate()
            if directCoord != nil || !searchCompleter.results.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if let coord = directCoord {
                            Button {
                                searchCompleter.queryFragment = ""
                                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                                handlePickedCoordinate(coord, name: String(format: "%.5f, %.5f", coord.latitude, coord.longitude), isoCountry: nil)
                            } label: {
                                HStack {
                                    Image(systemName: "mappin.and.ellipse")
                                        .foregroundColor(.orange)
                                    Text(String(format: "Chọn tọa độ %.5f, %.5f", coord.latitude, coord.longitude))
                                        .font(.subheadline.weight(.medium))
                                        .foregroundColor(.primary)
                                    Spacer()
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                            }
                            Divider()
                        }

                        ForEach(searchCompleter.results, id: \.self) { item in
                            Button {
                                resolveSearchCompletion(item)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                    if !item.subtitle.isEmpty {
                                        Text(item.subtitle)
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                            }
                            Divider()
                        }
                    }
                }
                .frame(maxHeight: 220)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                .shadow(color: .black.opacity(0.14), radius: 8, y: 4)
            }
        }
    }

    private var bannersSection: some View {
        VStack(spacing: 6) {
            if let interrupted = bridge.interruptedSessionToResume, !bridge.isSessionRunning {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.clockwise.circle.fill")
                        .foregroundColor(.blue)
                        .font(.title3)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Khôi phục phiên trước?")
                            .font(.caption.weight(.bold))
                        Text(interrupted.placeName)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button("Chạy lại") {
                        bridge.resumeInterruptedSession()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button {
                        bridge.dismissInterruptedSession()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .padding(10)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
            }

            if bridge.isSessionRunning,
               (bridge.needsLocationServiceRefresh || bridge.isDeadReckoningFrozen || (!bridge.isAccessoryLocationConfirmed && bridge.isActiveTargetDistant)) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: bridge.isDeadReckoningFrozen ? "exclamationmark.triangle.fill" : "antenna.radiowaves.left.and.right")
                            .foregroundColor(.orange)
                        Text(bridge.statusBannerMessage ?? "iOS đang giữ bộ đệm vị trí cũ. Dùng PiP Làm mới để ép chuyển sang GPS ảo.")
                            .font(.caption)
                            .foregroundColor(.primary)
                    }
                    HStack(spacing: 8) {
                        Button {
                            bridge.launchOneTapLocationRefresh()
                        } label: {
                            Label("Làm mới GPS (PiP)", systemImage: "pip.enter")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .controlSize(.small)

                        Button("Thử khóa lại") {
                            bridge.retryAutoLock()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(10)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            } else if !bridge.isSessionRunning && bridge.needsRestoreLocationRefresh {
                HStack(spacing: 10) {
                    Image(systemName: "location.slash.fill")
                        .foregroundColor(.orange)
                    Text("iOS chưa nhả vị trí phụ kiện. Bấm để làm mới về GPS thật.")
                        .font(.caption)
                    Spacer()
                    Button("Làm mới GPS thật") {
                        bridge.launchOneTapRestoreRefresh()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(10)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    // MARK: - Bottom HUD Cards

    @ViewBuilder
    private var bottomActionOverlay: some View {
        if let preview = previewPinCoordinate {
            previewConfirmCard(preview: preview)
        } else if mode == .fixed {
            singleModeBottomCard
        } else {
            routeModeBottomCard
        }
    }

    private func previewConfirmCard(preview: CLLocationCoordinate2D) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "mappin.circle.fill")
                    .foregroundColor(.orange)
                    .font(.title2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(previewPlaceName)
                        .font(.headline)
                        .lineLimit(1)
                    HStack(spacing: 8) {
                        Text(String(format: "%.5f, %.5f", preview.latitude, preview.longitude))
                            .font(.caption.monospaced())
                            .foregroundColor(.secondary)
                        if let km = bridge.distanceKmFromReal(to: preview) {
                            Text(km >= 1.0 ? String(format: "• Cách %.1f km", km) : String(format: "• Cách %.0f m", km * 1000))
                                .font(.caption.weight(.semibold))
                                .foregroundColor(km > 15.0 ? .orange : .secondary)
                        }
                    }
                    Text("Giữ & kéo ghim cam hoặc chạm bản đồ để chỉnh vị trí")
                        .font(.caption2)
                        .foregroundColor(.orange)
                }
                Spacer()
                Button {
                    newBookmarkTitle = previewPlaceName
                    showSaveBookmarkPrompt = true
                } label: {
                    Image(systemName: "bookmark.badge.plus")
                        .font(.title3)
                }
            }

            HStack(spacing: 10) {
                Button {
                    previewPinCoordinate = nil
                } label: {
                    Text("Hủy")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                if mode == .fixed {
                    Button {
                        let coord = preview
                        let name = previewPlaceName
                        let country = previewISOCountry
                        previewPinCoordinate = nil
                        bridge.startFixedLocation(
                            coordinate: coord,
                            placeName: name,
                            isoCountryCode: country,
                            routeEngine: routeEngine
                        )
                    } label: {
                        Label(bridge.isSessionRunning ? "Chuyển tới đây" : "Bắt đầu giả lập", systemImage: "location.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button {
                        let coord = preview
                        previewPinCoordinate = nil
                        routeEngine.addWaypoint(coord, currentAnchor: bridge.currentEffectiveCoordinate)
                    } label: {
                        Label("Thêm vào lộ trình", systemImage: "plus.circle.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
    }

    @ViewBuilder
    private var singleModeBottomCard: some View {
        if bridge.isSessionRunning && bridge.activeMode == .fixed, let active = bridge.activeTargetCoordinate {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Circle()
                        .fill(bridge.isAccessoryLocationConfirmed ? Color.green : Color.orange)
                        .frame(width: 10, height: 10)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(bridge.activePlaceName.isEmpty ? "Đang giữ vị trí ảo" : bridge.activePlaceName)
                            .font(.subheadline.weight(.bold))
                            .lineLimit(1)
                        Text(String(format: "%.5f, %.5f · %@", active.latitude, active.longitude, bridge.isAccessoryLocationConfirmed ? "Đã khóa MFi ✓" : "Đang khóa GPS ảo..."))
                            .font(.caption2.monospaced())
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Button {
                        bridge.launchOneTapLocationRefresh()
                    } label: {
                        Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                            .font(.title2)
                            .foregroundColor(.orange)
                    }

                    Button(role: .destructive) {
                        showStopConfirmation = true
                    } label: {
                        Text("Dừng")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)
                }
            }
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
        }
    }

    private var routeModeBottomCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Card Header + Collapse Toggle
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(routeEngine.isRunning ? routeEngine.statusMessage : "Lộ trình từ vị trí hiện tại")
                        .font(.subheadline.weight(.bold))
                        .lineLimit(1)
                    if routeEngine.waypoints.isEmpty {
                        Text("Chạm bản đồ để thêm Điểm 1, 2... (luôn đi từ vị trí hiện tại tới Điểm 1)")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    } else {
                        let summaryParts = [
                            routeEngine.leadInDistanceMeters > 2 ? "Dẫn: \(RouteGeometry.formatDistance(routeEngine.leadInDistanceMeters))" : nil,
                            routeEngine.mainRouteDistanceMeters > 2 ? "Chính: \(RouteGeometry.formatDistance(routeEngine.mainRouteDistanceMeters))" : nil,
                            routeEngine.loopClosingDistanceMeters > 2 ? "Nối vòng: \(RouteGeometry.formatDistance(routeEngine.loopClosingDistanceMeters))" : nil,
                        ].compactMap { $0 }
                        Text("\(routeEngine.waypoints.count) điểm · \(summaryParts.joined(separator: " | ")) · ~\(RouteGeometry.formatETA(seconds: routeEngine.isRunning ? routeEngine.estimatedRemainingSeconds : routeEngine.estimatedTotalSeconds))")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer()
                if routeEngine.isCalculatingRoute {
                    ProgressView()
                        .controlSize(.small)
                }
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isRouteCardMinimized.toggle()
                    }
                } label: {
                    Image(systemName: isRouteCardMinimized ? "chevron.up.circle.fill" : "chevron.down.circle.fill")
                        .font(.title3)
                        .foregroundColor(.secondary)
                }
            }

            if routeEngine.isRunning {
                ProgressView(value: routeEngine.progressFraction)
                    .tint(routeEngine.activePhase == .leadIn ? .teal : (routeEngine.activePhase == .loopClosing ? .purple : .blue))
            }

            if !isRouteCardMinimized {
                // Global Speed Slider + Per-Segment Sheet Trigger
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Image(systemName: "speedometer")
                            .foregroundColor(.accentColor)
                        SmoothSpeedSlider(value: routeEngine.globalSpeedKmh) { newVal in
                            routeEngine.globalSpeedKmh = newVal
                        }
                        VStack(alignment: .trailing, spacing: 0) {
                            Text("\(Int(routeEngine.globalSpeedKmh.rounded())) km/h")
                                .font(.caption.monospacedDigit().weight(.semibold))
                            if routeEngine.isRunning {
                                Text("thực ~\(Int(routeEngine.currentSpeedKmhDisplay.rounded()))")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(.secondary)
                            }
                        }
                        .frame(width: 68, alignment: .trailing)

                        Button {
                            showSegmentSpeedSheet = true
                        } label: {
                            Image(systemName: "slider.horizontal.3")
                        }
                        .buttonStyle(.bordered)
                        .tint(routeEngine.hasCustomSegmentSpeeds ? Color.orange : Color.accentColor)
                        .controlSize(.small)
                        .disabled(routeEngine.allPlannedSegments.isEmpty)
                    }

                    if routeEngine.hasCustomSegmentSpeeds {
                        HStack(spacing: 6) {
                            Text("Đang có chặng chỉnh tốc độ riêng")
                                .font(.caption2)
                                .foregroundColor(.orange)
                            Spacer()
                            Button("Đồng bộ tốc độ chung") {
                                routeEngine.resetAllSegmentSpeedsToGlobal()
                            }
                            .font(.caption2.weight(.semibold))
                        }
                    }
                }

                // Toggles & Loop Mode
                HStack(spacing: 6) {
                    Toggle("Bám đường", isOn: $routeEngine.isAutoRouting)
                        .toggleStyle(.button)
                        .controlSize(.mini)

                    Picker("Vòng lặp", selection: $routeEngine.loopMode) {
                        Text("1 lần").tag(RouteLoopMode.once)
                        Text("Lặp Cuối→1").tag(RouteLoopMode.loop)
                        Text("Khứ hồi").tag(RouteLoopMode.roundTrip)
                    }
                    .pickerStyle(.menu)
                    .controlSize(.mini)

                    Toggle("Tự nhiên ±15%", isOn: $routeEngine.realisticMotionEnabled)
                        .toggleStyle(.button)
                        .controlSize(.mini)
                }

                // Controls Row
                HStack(spacing: 8) {
                    if !routeEngine.isRunning {
                        Button {
                            routeEngine.removeLastWaypoint()
                        } label: {
                            Image(systemName: "arrow.uturn.backward")
                        }
                        .buttonStyle(.bordered)
                        .disabled(routeEngine.waypoints.isEmpty)

                        Button {
                            bridge.clearRoutePreservingCurrentPosition(routeEngine: routeEngine)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.bordered)
                        .tint(.red)
                        .disabled(routeEngine.waypoints.isEmpty)

                        Button {
                            showGPXImporter = true
                        } label: {
                            Text("GPX")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)

                        Spacer()

                        Button {
                            bridge.startRouteSimulation(routeEngine: routeEngine)
                        } label: {
                            Label("Bắt đầu chạy", systemImage: "play.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!routeEngine.canStartRoute)
                    } else {
                        Button {
                            bridge.toggleRoutePause(routeEngine: routeEngine)
                        } label: {
                            Label(routeEngine.isPaused ? "Tiếp tục" : "Tạm dừng", systemImage: routeEngine.isPaused ? "play.fill" : "pause.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(routeEngine.isPaused ? .green : .orange)

                        Button(role: .destructive) {
                            showStopConfirmation = true
                        } label: {
                            Label("Dừng", systemImage: "stop.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                    }
                }
            } else if routeEngine.isRunning {
                // Minimized running bar
                HStack {
                    Text(String(format: "%.0f km/h · Vòng %d", routeEngine.currentSpeedKmhDisplay, routeEngine.lapCount))
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                    Spacer()
                    Button {
                        bridge.toggleRoutePause(routeEngine: routeEngine)
                    } label: {
                        Image(systemName: routeEngine.isPaused ? "play.fill" : "pause.fill")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button(role: .destructive) {
                        showStopConfirmation = true
                    } label: {
                        Image(systemName: "stop.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)
                }
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
    }

    // MARK: - Actions

    private func handleMapTap(_ coordinate: CLLocationCoordinate2D) {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        if mode == .fixed || previewPinCoordinate != nil {
            movePreviewPin(to: coordinate, resolveAddress: true)
        } else {
            routeEngine.addWaypoint(coordinate, currentAnchor: bridge.currentEffectiveCoordinate)
        }
    }

    private func handlePreviewPinMoved(_ coordinate: CLLocationCoordinate2D, isFinal: Bool) {
        previewPinCoordinate = coordinate
        previewPlaceName = String(format: "%.5f, %.5f", coordinate.latitude, coordinate.longitude)
        if isFinal {
            previewISOCountry = nil
            reverseGeocoder.lookup(coordinate) { resolvedName, iso in
                guard let current = previewPinCoordinate,
                      RouteGeometry.distanceMeters(current, coordinate) < 2.0 else { return }
                previewPlaceName = resolvedName
                previewISOCountry = iso
            }
        }
    }

    private func movePreviewPin(to coordinate: CLLocationCoordinate2D, resolveAddress: Bool) {
        previewPinCoordinate = coordinate
        previewPlaceName = String(format: "%.5f, %.5f", coordinate.latitude, coordinate.longitude)
        previewISOCountry = nil
        if resolveAddress {
            reverseGeocoder.lookup(coordinate) { resolvedName, iso in
                guard let current = previewPinCoordinate,
                      RouteGeometry.distanceMeters(current, coordinate) < 2.0 else { return }
                previewPlaceName = resolvedName
                previewISOCountry = iso
            }
        }
    }

    private func resolveSearchCompletion(_ completion: MKLocalSearchCompletion) {
        let request = MKLocalSearch.Request(completion: completion)
        searchCompleter.queryFragment = ""
        searchCompleter.results = []
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)

        MKLocalSearch(request: request).start { response, _ in
            guard let item = response?.mapItems.first else { return }
            let coord = item.placemark.coordinate
            let name = item.name ?? completion.title
            let iso = item.placemark.isoCountryCode
            Task { @MainActor in
                handlePickedCoordinate(coord, name: name, isoCountry: iso)
            }
        }
    }

    private func handlePickedCoordinate(_ coord: CLLocationCoordinate2D, name: String, isoCountry: String?) {
        focusCoordinate = coord
        zoomTrigger = UUID()
        // Luôn đặt ghim xem trước màu cam để người dùng kiểm tra và bấm xác nhận trước (kể cả khi ở chế độ Lộ trình)
        previewPinCoordinate = coord
        previewPlaceName = name
        previewISOCountry = isoCountry
    }

    private func importGPXFile(_ url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { return }
        let coords = GPXRouteParser.parse(data: data)
        guard !coords.isEmpty else {
            bridge.errorAlertMessage = "Tệp GPX không chứa điểm tọa độ hợp lệ."
            return
        }
        mode = .route
        routeEngine.loadGPXCoordinates(coords, currentAnchor: bridge.currentEffectiveCoordinate)
        if let first = coords.first {
            focusCoordinate = first
            zoomTrigger = UUID()
        }
    }
}

// MARK: - Drag-Safe Speed Slider & Per-Segment Speed Configuration Sheet

private struct SmoothSpeedSlider: View {
    let value: Double
    let onCommit: (Double) -> Void

    @State private var draftValue: Double
    @State private var isDragging = false

    init(value: Double, onCommit: @escaping (Double) -> Void) {
        self.value = value
        self.onCommit = onCommit
        self._draftValue = State(initialValue: max(5.0, min(120.0, value.rounded())))
    }

    var body: some View {
        Slider(
            value: $draftValue,
            in: 5...120,
            step: 1,
            onEditingChanged: { editing in
                isDragging = editing
                onCommit(draftValue.rounded())
            }
        )
        .onChange(of: draftValue) { newVal in
            if isDragging {
                onCommit(newVal.rounded())
            }
        }
        .onChange(of: value) { externalVal in
            let snapped = max(5.0, min(120.0, externalVal.rounded()))
            if !isDragging && abs(snapped - draftValue) >= 0.5 {
                draftValue = snapped
            }
        }
    }
}

private struct SegmentSpeedRow: View {
    let segmentID: String
    let phase: RoutePhase
    let title: String
    let distanceMeters: Double
    let isOverridden: Bool
    let externalSpeedKmh: Double
    let onSpeedChange: (Double) -> Void
    let onResetOverride: () -> Void

    @State private var draftSpeedKmh: Double
    @State private var isDragging = false

    init(
        segmentID: String,
        phase: RoutePhase,
        title: String,
        distanceMeters: Double,
        isOverridden: Bool,
        externalSpeedKmh: Double,
        onSpeedChange: @escaping (Double) -> Void,
        onResetOverride: @escaping () -> Void
    ) {
        self.segmentID = segmentID
        self.phase = phase
        self.title = title
        self.distanceMeters = distanceMeters
        self.isOverridden = isOverridden
        self.externalSpeedKmh = externalSpeedKmh
        self.onSpeedChange = onSpeedChange
        self.onResetOverride = onResetOverride
        self._draftSpeedKmh = State(initialValue: max(5.0, min(120.0, externalSpeedKmh.rounded())))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(phaseColor)
                    .frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                    Text("\(phaseBadgeTitle) · \(RouteGeometry.formatDistance(distanceMeters))")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Spacer()
                if isOverridden {
                    Button("Theo chung") {
                        onResetOverride()
                    }
                    .font(.caption2.weight(.semibold))
                    .buttonStyle(.bordered)
                    .tint(.orange)
                    .controlSize(.mini)
                } else {
                    Text("Chung")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.12), in: Capsule())
                }
            }

            HStack(spacing: 8) {
                Button {
                    adjustBy(-5)
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .font(.title3)
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)

                Slider(
                    value: $draftSpeedKmh,
                    in: 5...120,
                    step: 1,
                    onEditingChanged: { editing in
                        isDragging = editing
                        onSpeedChange(draftSpeedKmh.rounded())
                    }
                )
                .onChange(of: draftSpeedKmh) { newVal in
                    if isDragging {
                        onSpeedChange(newVal.rounded())
                    }
                }

                Button {
                    adjustBy(5)
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.title3)
                        .foregroundColor(.accentColor)
                }
                .buttonStyle(.plain)

                Text("\(Int(draftSpeedKmh.rounded())) km/h")
                    .font(.caption.monospacedDigit().weight(.bold))
                    .frame(width: 64, alignment: .trailing)
            }
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
        .onChange(of: externalSpeedKmh) { updated in
            let snapped = max(5.0, min(120.0, updated.rounded()))
            if !isDragging && abs(snapped - draftSpeedKmh) >= 0.5 {
                draftSpeedKmh = snapped
            }
        }
    }

    private func adjustBy(_ delta: Double) {
        let next = max(5.0, min(120.0, (draftSpeedKmh + delta).rounded()))
        draftSpeedKmh = next
        onSpeedChange(next)
    }

    private var phaseColor: Color {
        switch phase {
        case .leadIn: return .teal
        case .mainRoute: return .blue
        case .loopClosing: return .purple
        case .completed: return .green
        }
    }

    private var phaseBadgeTitle: String {
        switch phase {
        case .leadIn: return "Đoạn dẫn tự thêm"
        case .mainRoute: return "Đoạn chính"
        case .loopClosing: return "Chặng đóng vòng"
        case .completed: return "Hoàn tất"
        }
    }
}

public struct SegmentSpeedSheet: View {
    @ObservedObject public var routeEngine: RouteSimulationEngine
    @Environment(\.dismiss) private var dismiss

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("TÙY CHỈNH TỔNG QUÁT")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.secondary)

                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("Tốc độ chung")
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                Text("\(Int(routeEngine.globalSpeedKmh.rounded())) km/h")
                                    .font(.subheadline.monospacedDigit().weight(.bold))
                                    .foregroundColor(.accentColor)
                            }

                            HStack(spacing: 8) {
                                Button {
                                    routeEngine.globalSpeedKmh = max(5.0, routeEngine.globalSpeedKmh.rounded() - 5.0)
                                } label: {
                                    Image(systemName: "minus.circle.fill")
                                        .font(.title3)
                                        .foregroundColor(.secondary)
                                }
                                .buttonStyle(.plain)

                                SmoothSpeedSlider(value: routeEngine.globalSpeedKmh) { newVal in
                                    routeEngine.globalSpeedKmh = newVal
                                }

                                Button {
                                    routeEngine.globalSpeedKmh = min(120.0, routeEngine.globalSpeedKmh.rounded() + 5.0)
                                } label: {
                                    Image(systemName: "plus.circle.fill")
                                        .font(.title3)
                                        .foregroundColor(.accentColor)
                                }
                                .buttonStyle(.plain)
                            }

                            Button("Đặt lại tất cả chặng theo tốc độ chung") {
                                routeEngine.resetAllSegmentSpeedsToGlobal()
                            }
                            .font(.subheadline.weight(.medium))
                            .buttonStyle(.bordered)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(12)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text("TỐC ĐỘ TỪNG CHẶNG (\(routeEngine.allPlannedSegments.count) CHẶNG)")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.secondary)

                        ForEach(routeEngine.allPlannedSegments) { segment in
                            SegmentSpeedRow(
                                segmentID: segment.id,
                                phase: segment.phase,
                                title: segment.title,
                                distanceMeters: segment.distanceMeters,
                                isOverridden: segment.isOverridden,
                                externalSpeedKmh: segment.speedKmh,
                                onSpeedChange: { kmh in
                                    routeEngine.setSegmentSpeed(segmentID: segment.id, speedKmh: kmh)
                                },
                                onResetOverride: {
                                    routeEngine.clearSegmentSpeedOverride(segmentID: segment.id)
                                }
                            )
                        }

                        Text("Chặng màu xanh ngọc là đường dẫn tự thêm từ vị trí hiện tại tới Điểm 1; màu xanh dương là chặng chính; màu tím là chặng khép vòng Cuối → 1. Thay đổi áp dụng trực tiếp ngay cả khi xe đang chạy.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 4)
                    }
                }
                .padding(16)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Tốc độ từng chặng")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Xong") { dismiss() }
                }
            }
        }
    }
}
