//
//  NavixMainView.swift
//  Navix
//

import SwiftUI
import CoreLocation
import MapKit
import AlertKit

@MainActor
final class LocationSearchManager: ObservableObject {
    @Published var query: String = ""
    @Published var searchResults: [MKMapItem] = []
    @Published var isSearching: Bool = false
    var activeRegion = MKCoordinateRegion(
        center: DeviceLocationManager.vietnamFallbackCoordinate,
        latitudinalMeters: 500_000,
        longitudinalMeters: 500_000
    )
    private var searchTask: DispatchWorkItem?

    func search(_ text: String) {
        query = text
        searchTask?.cancel()

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            searchResults = []
            isSearching = false
            return
        }

        isSearching = true
        let targetRegion = activeRegion
        let task = DispatchWorkItem { [weak self] in
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = trimmed
            request.region = targetRegion
            MKLocalSearch(request: request).start { response, _ in
                Task { @MainActor [weak self] in
                    self?.isSearching = false
                    self?.searchResults = response?.mapItems ?? []
                }
            }
        }
        searchTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: task)
    }

    func dismissResults() {
        searchResults = []
        isSearching = false
        searchTask?.cancel()
    }

    func clear() {
        query = ""
        searchResults = []
        isSearching = false
        searchTask?.cancel()
    }
}

struct NavixMainView: View {
    @StateObject private var routeEngine = RouteSimulationEngine.shared
    @StateObject private var searchManager = LocationSearchManager()
    @ObservedObject private var deviceLocation = DeviceLocationManager.shared

    @FocusState private var isSearchFocused: Bool

    @State private var mode: NavixMode = .single
    @State private var altitudeText: String = "0.0"
    @State private var tappedCoordinate: EquatableCoordinate? = nil
    @State private var mapCenterRequest: MapCenterRequest? = nil

    // Preview Pin State
    @State private var previewCoordinate: CLLocationCoordinate2D? = nil
    @State private var previewTitle: String = ""

    // Waypoint direct edit / move State
    @State private var selectedWaypointForEdit: RouteWaypoint? = nil
    @State private var movingWaypointID: UUID? = nil

    // Sheets & Alerts
    @State private var showBookmarkSheet: Bool = false
    @State private var showSegmentSheet: Bool = false
    @State private var showCenteredStopAlert: Bool = false
    @State private var stopAlertDismissWorkItem: DispatchWorkItem? = nil
    @State private var userLocationTrigger: Int = 0
    @State private var didCheckInitialRecovery: Bool = false

    private var locationButtonBottomPadding: CGFloat {
        if previewCoordinate != nil || selectedWaypointForEdit != nil || movingWaypointID != nil {
            return 140
        } else if mode == .route {
            return routeEngine.isSimulating ? 215 : 200
        } else {
            return 24
        }
    }

    var body: some View {
        NavigationStack {
            mainContainer
        }
    }

    @ViewBuilder
    private var mainContainer: some View {
        ZStack(alignment: .top) {
            NavixMapView(
                tappedCoordinate: $tappedCoordinate,
                centerRequest: $mapCenterRequest,
                userLocationTrigger: $userLocationTrigger,
                isRouteMode: mode == .route,
                waypoints: routeEngine.waypoints,
                leadInStartCoordinate: routeEngine.leadInStartCoordinate,
                segments: routeEngine.displaySegments,
                routeRevision: routeEngine.routeRevision,
                currentSimulatedCoord: routeEngine.currentCoordinate ?? LocationSimulationManager.currentSimulatedCoordinate,
                currentCourse: routeEngine.currentCourse,
                isFollowingVehicle: routeEngine.isFollowingCamera,
                previewCoord: previewCoordinate,
                onSelectWaypoint: { wpID in
                    handleWaypointPinTapped(wpID)
                },
                onUserPannedMap: {
                    routeEngine.isFollowingCamera = false
                },
                onRegionChanged: { region in
                    searchManager.activeRegion = region
                    routeEngine.fallbackMapCenter = region.center
                }
            )
            .ignoresSafeArea(edges: .bottom)
            .onAppear {
                DeviceLocationManager.shared.requestAndStart()
                restoreSessionIfNeededOnce()
            }

            if isSearchFocused {
                Color.black.opacity(0.001)
                    .ignoresSafeArea()
                    .onTapGesture {
                        isSearchFocused = false
                        searchManager.dismissResults()
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    }
            }

            // Top Floating Search Bar + Status Banners
            VStack(spacing: 8) {
                searchBarView

                if isSearchFocused && !searchManager.searchResults.isEmpty {
                    searchResultsDropdown
                }

                if movingWaypointID != nil {
                    movingWaypointBanner
                } else if deviceLocation.recoveryMessage != nil {
                    gpsRecoveryBanner
                } else if routeEngine.didRestoreFromCrash || routeEngine.isPaused {
                    statusRecoveryOrPauseBanner
                }

                if deviceLocation.isUsingWifi,
                   (LocationSimulationManager.isSimulatingActive || routeEngine.isSimulating),
                   deviceLocation.isFarFromReal(routeEngine.currentCoordinate ?? LocationSimulationManager.currentSimulatedCoordinate) {
                    wifiFarWarningBanner
                }
            }
            .padding(.top, 8)

            // Right Floating Camera Controls
            VStack {
                Spacer()
                HStack {
                    Spacer()
                    VStack(spacing: 10) {
                        if routeEngine.isSimulating {
                            Button {
                                impactHaptic(.light)
                                routeEngine.isFollowingCamera.toggle()
                                if routeEngine.isFollowingCamera, let cur = routeEngine.currentCoordinate {
                                    mapCenterRequest = MapCenterRequest(coordinate: cur)
                                }
                            } label: {
                                Image(systemName: routeEngine.isFollowingCamera ? "scope" : "viewfinder")
                                    .font(.system(size: 17, weight: .semibold))
                                    .foregroundColor(routeEngine.isFollowingCamera ? .white : .blue)
                                    .frame(width: 44, height: 44)
                                    .background(routeEngine.isFollowingCamera ? Color.blue : Color(UIColor.secondarySystemGroupedBackground))
                                    .clipShape(Circle())
                                    .shadow(color: Color.black.opacity(0.18), radius: 5, x: 0, y: 2)
                            }
                        }

                        Button {
                            impactHaptic(.medium)
                            routeEngine.isFollowingCamera = false
                            userLocationTrigger += 1
                        } label: {
                            Image(systemName: "location.fill")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundColor(.blue)
                                .frame(width: 44, height: 44)
                                .background(Color(UIColor.secondarySystemGroupedBackground))
                                .clipShape(Circle())
                                .shadow(color: Color.black.opacity(0.18), radius: 5, x: 0, y: 2)
                        }
                    }
                    .padding(.trailing, 16)
                    .padding(.bottom, locationButtonBottomPadding)
                    .animation(.spring(response: 0.35, dampingFraction: 0.8), value: locationButtonBottomPadding)
                }
            }

            // Bottom Overlays
            VStack {
                Spacer()

                if let previewCoord = previewCoordinate {
                    previewConfirmationCard(coordinate: previewCoord)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 12)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if let editWp = selectedWaypointForEdit {
                    waypointEditCard(editWp)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 12)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if mode == .route {
                    routeControlPanel
                        .padding(.horizontal, 12)
                        .padding(.bottom, 12)
                }
            }

            if showCenteredStopAlert {
                centeredStopAlertView
            }
        }
        .onChange(of: mode) { newMode in
            selectedWaypointForEdit = nil
            movingWaypointID = nil
            routeEngine.recordModeChanged(newMode)
        }
        .onChange(of: tappedCoordinate) { newValue in
            guard let coord = newValue?.coordinate else { return }
            searchManager.dismissResults()

            if let movingID = movingWaypointID {
                routeEngine.moveWaypoint(id: movingID, to: coord)
                movingWaypointID = nil
                AlertKitAPI.present(title: "Đã dời điểm!", icon: .done, style: .iOS17AppleMusic, haptic: .success)
                return
            }

            if selectedWaypointForEdit != nil {
                selectedWaypointForEdit = nil
            }

            if previewCoordinate != nil {
                previewCoordinate = coord
            } else if mode == .single {
                previewCoordinate = coord
                previewTitle = "Vị trí đã chọn"
            } else {
                routeEngine.addWaypoint(coord)
            }
        }
        .sheet(isPresented: $showBookmarkSheet) {
            BookmarkSheetView(
                routeEngine: routeEngine,
                currentFakeCoord: routeEngine.currentCoordinate ?? LocationSimulationManager.currentSimulatedCoordinate,
                searchRegion: searchManager.activeRegion,
                onSelectBookmark: { selectedBm in
                    previewCoordinate = selectedBm.coordinate
                    previewTitle = selectedBm.name
                    mapCenterRequest = MapCenterRequest(coordinate: selectedBm.coordinate)
                },
                onLoadSavedRoute: { saved in
                    mode = .route
                    routeEngine.loadSavedRoute(saved)
                    if let first = saved.waypoints.first?.clCoordinate {
                        mapCenterRequest = MapCenterRequest(coordinate: first)
                    }
                    AlertKitAPI.present(title: "Đã nạp \(saved.name)", icon: .done, style: .iOS17AppleMusic, haptic: .success)
                }
            )
        }
        .sheet(isPresented: $showSegmentSheet) {
            SegmentSpeedSheet(routeEngine: routeEngine)
        }
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Picker("Chế độ", selection: $mode) {
                    ForEach(NavixMode.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 175)
            }

            ToolbarItem(placement: .navigationBarTrailing) {
                HStack(spacing: 8) {
                    Button(action: showManualCoordAlert) {
                        Image(systemName: "mappin.and.ellipse")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.blue)
                            .frame(width: 34, height: 34)
                            .background(Color(.systemGray6))
                            .clipShape(Circle())
                    }

                    Button(action: showAltitudeAlert) {
                        Image(systemName: "mountain.2.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.blue)
                            .frame(width: 34, height: 34)
                            .background(Color(.systemGray6))
                            .clipShape(Circle())
                    }

                    Button {
                        showBookmarkSheet = true
                    } label: {
                        Image(systemName: "bookmark.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.blue)
                            .frame(width: 34, height: 34)
                            .background(Color(.systemGray6))
                            .clipShape(Circle())
                    }

                    Button {
                        triggerStopGPS()
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 34, height: 34)
                            .background(Color.red)
                            .clipShape(Circle())
                            .shadow(color: Color.red.opacity(0.35), radius: 3, x: 0, y: 1)
                    }
                }
            }
        }
    }

    // MARK: - Session Restore

    private func restoreSessionIfNeededOnce() {
        guard !didCheckInitialRecovery else { return }
        didCheckInitialRecovery = true
        guard let snap = routeEngine.restoreFromSavedSnapshotIfAvailable() else { return }

        mode = snap.mode
        altitudeText = String(format: "%.1f", snap.altitudeMeters)
        if let centerTarget = snap.currentCoordinate?.clCoordinate ?? snap.singlePointCoordinate?.clCoordinate ?? snap.waypoints.first?.coordinate {
            mapCenterRequest = MapCenterRequest(coordinate: centerTarget)
        }
    }

    // MARK: - Search Views

    private var searchBarView: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundColor(.blue)
                .font(.system(size: 15, weight: .semibold))

            TextField("Tìm địa điểm, địa chỉ...", text: $searchManager.query)
                .textFieldStyle(PlainTextFieldStyle())
                .font(.subheadline)
                .focused($isSearchFocused)
                .onChange(of: searchManager.query) { newText in
                    searchManager.search(newText)
                }
                .onChange(of: isSearchFocused) { focused in
                    if focused && !searchManager.query.isEmpty && searchManager.searchResults.isEmpty {
                        searchManager.search(searchManager.query)
                    }
                }

            if searchManager.isSearching {
                ProgressView().scaleEffect(0.7)
            } else if !searchManager.query.isEmpty {
                Button {
                    searchManager.clear()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                        .font(.system(size: 14))
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(UIColor.secondarySystemGroupedBackground))
                .shadow(color: Color.black.opacity(0.14), radius: 6, x: 0, y: 3)
        )
        .padding(.leading, 16)
        .padding(.trailing, 68)
    }

    private var searchResultsDropdown: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(searchManager.searchResults, id: \.self) { item in
                    Button {
                        selectSearchResult(item)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "mappin.circle.fill")
                                .font(.title3)
                                .foregroundColor(.blue)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name ?? "Địa điểm")
                                    .font(.subheadline.bold())
                                    .foregroundColor(.primary)
                                    .lineLimit(1)

                                let subtitle = [
                                    item.placemark.subThoroughfare,
                                    item.placemark.thoroughfare,
                                    item.placemark.subLocality,
                                    item.placemark.locality,
                                    item.placemark.administrativeArea
                                ].compactMap { $0 }.joined(separator: ", ")

                                if !subtitle.isEmpty {
                                    Text(subtitle)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                }
                            }

                            Spacer()
                            Image(systemName: "arrow.up.left")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                    }
                    Divider().padding(.horizontal, 14)
                }
            }
        }
        .frame(maxHeight: 220)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(Color(UIColor.secondarySystemGroupedBackground))
                .shadow(color: Color.black.opacity(0.18), radius: 8, x: 0, y: 4)
        )
        .padding(.leading, 16)
        .padding(.trailing, 68)
    }

    private func selectSearchResult(_ item: MKMapItem) {
        let coord = item.placemark.coordinate
        mapCenterRequest = MapCenterRequest(coordinate: coord)
        previewCoordinate = coord
        previewTitle = item.name ?? "Địa điểm đã chọn"
        isSearchFocused = false
        searchManager.clear()
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    // MARK: - Top Status / Recovery / Moving Banners

    private var movingWaypointBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "hand.tap.fill")
                .foregroundColor(.blue)
            Text("Chạm lên bản đồ để dời vị trí điểm")
                .font(.caption.bold())
            Spacer()
            Button("Hủy") {
                movingWaypointID = nil
            }
            .font(.caption.bold())
            .foregroundColor(.red)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(UIColor.secondarySystemGroupedBackground))
                .shadow(color: Color.black.opacity(0.12), radius: 4, x: 0, y: 2)
        )
        .padding(.horizontal, 16)
    }

    @ViewBuilder
    private var statusRecoveryOrPauseBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: routeEngine.isPaused ? "pause.circle.fill" : "clock.arrow.circlepath")
                .foregroundColor(routeEngine.isPaused ? .orange : .blue)
            Text(routeEngine.pausedReason ?? "Đã khôi phục phiên làm việc trước")
                .font(.caption.bold())
                .lineLimit(2)
            Spacer()
            if routeEngine.isPaused {
                Button("Tiếp tục") {
                    routeEngine.didRestoreFromCrash = false
                    routeEngine.resumeSimulation()
                }
                .font(.caption.bold())
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.green)
                .foregroundColor(.white)
                .cornerRadius(6)
            }
            Button {
                routeEngine.didRestoreFromCrash = false
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.bold())
                    .foregroundColor(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(UIColor.secondarySystemGroupedBackground))
                .shadow(color: Color.black.opacity(0.12), radius: 4, x: 0, y: 2)
        )
        .padding(.horizontal, 16)
    }

    // MARK: - Preview Pin Card & Waypoint Edit Card

    private var gpsRecoveryBanner: some View {
        HStack(spacing: 8) {
            if deviceLocation.isRecoveringRealGPS {
                ProgressView()
                    .scaleEffect(0.8)
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.green)
            }
            Text(deviceLocation.recoveryMessage ?? "")
                .font(.caption.bold())
                .lineLimit(2)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(UIColor.secondarySystemGroupedBackground).opacity(0.96))
                .shadow(color: Color.black.opacity(0.12), radius: 4, x: 0, y: 2)
        )
        .padding(.horizontal, 16)
    }

    private var wifiFarWarningBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "wifi.exclamationmark")
                .foregroundColor(.orange)
            Text("Đang bật Wi-Fi khi fake xa — nên tắt hẳn Wi-Fi trong Cài đặt & dùng 4G")
                .font(.caption2.bold())
                .lineLimit(2)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.orange.opacity(0.14))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(Color.orange.opacity(0.45), lineWidth: 1)
                )
        )
        .padding(.horizontal, 16)
    }

    @ViewBuilder
    private func previewConfirmationCard(coordinate: CLLocationCoordinate2D) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "mappin.and.ellipse")
                    .font(.title3)
                    .foregroundColor(.orange)

                VStack(alignment: .leading, spacing: 1) {
                    Text(previewTitle.isEmpty ? "Vị trí đã chọn" : previewTitle)
                        .font(.subheadline.bold())
                        .lineLimit(1)
                    Text(String(format: "%.6f, %.6f", coordinate.latitude, coordinate.longitude))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Spacer()

                Button {
                    withAnimation {
                        previewCoordinate = nil
                        previewTitle = ""
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundColor(.secondary)
                }
            }

            HStack(spacing: 10) {
                Button("Hủy") {
                    withAnimation {
                        previewCoordinate = nil
                        previewTitle = ""
                    }
                }
                .font(.caption.bold())
                .padding(.vertical, 7)
                .padding(.horizontal, 14)
                .background(Color(.systemGray5))
                .foregroundColor(.primary)
                .cornerRadius(8)

                Button {
                    confirmPreviewPin(at: coordinate)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: mode == .single ? "location.fill" : "plus.circle.fill")
                        Text(mode == .single ? "Xác nhận giả lập GPS" : "Thêm vào lộ trình")
                    }
                    .font(.caption.bold())
                    .padding(.vertical, 7)
                    .padding(.horizontal, 14)
                    .background(Color.blue)
                    .foregroundColor(.white)
                    .cornerRadius(8)
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(Color(UIColor.secondarySystemGroupedBackground))
                .shadow(color: Color.black.opacity(0.15), radius: 6, x: 0, y: 3)
        )
    }

    private func confirmPreviewPin(at coordinate: CLLocationCoordinate2D) {
        let name = previewTitle.isEmpty ? "Vị trí đã chọn" : previewTitle
        withAnimation {
            previewCoordinate = nil
            previewTitle = ""
        }

        if mode == .single {
            let alt = Double(altitudeText) ?? 0.0
            startSingleSimulation(at: coordinate, title: name, altitude: alt, toastTitle: "Đã tới \(name)")
        } else {
            routeEngine.addWaypoint(coordinate)
            AlertKitAPI.present(title: "Đã thêm \(name)", icon: .done, style: .iOS17AppleMusic, haptic: .success)
        }
    }

    private func handleWaypointPinTapped(_ wpID: UUID) {
        guard let idx = routeEngine.waypoints.firstIndex(where: { $0.id == wpID }) else { return }
        if !routeEngine.canEditWaypoint(at: idx) {
            AlertKitAPI.present(title: "Điểm đã đi qua", icon: .error, style: .iOS17AppleMusic, haptic: .error)
            return
        }
        withAnimation {
            selectedWaypointForEdit = routeEngine.waypoints[idx]
        }
    }

    @ViewBuilder
    private func waypointEditCard(_ wp: RouteWaypoint) -> some View {
        VStack(spacing: 8) {
            HStack {
                Image(systemName: "mappin.circle.fill")
                    .font(.title3)
                    .foregroundColor(.blue)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Điểm \(wp.order)")
                        .font(.subheadline.bold())
                    Text(String(format: "%.6f, %.6f", wp.coordinate.latitude, wp.coordinate.longitude))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button {
                    withAnimation { selectedWaypointForEdit = nil }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundColor(.secondary)
                }
            }

            HStack(spacing: 10) {
                Button {
                    movingWaypointID = wp.id
                    selectedWaypointForEdit = nil
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                        Text("Dời vị trí")
                    }
                    .font(.caption.bold())
                    .padding(.vertical, 7)
                    .padding(.horizontal, 12)
                    .background(Color.blue)
                    .foregroundColor(.white)
                    .cornerRadius(8)
                }

                Button {
                    routeEngine.removeWaypoint(id: wp.id)
                    selectedWaypointForEdit = nil
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "trash")
                        Text("Xóa điểm này")
                    }
                    .font(.caption.bold())
                    .padding(.vertical, 7)
                    .padding(.horizontal, 12)
                    .background(Color.red.opacity(0.15))
                    .foregroundColor(.red)
                    .cornerRadius(8)
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(Color(UIColor.secondarySystemGroupedBackground))
                .shadow(color: Color.black.opacity(0.15), radius: 6, x: 0, y: 3)
        )
    }

    // MARK: - Route Control Panel

    private var routeControlPanel: some View {
        VStack(spacing: 6) {
            statsSummaryRow
            routeModeTogglesRow
            liveSpeedSliderRow

            if routeEngine.isSimulating {
                ProgressView(value: routeEngine.progressPercent)
                    .progressViewStyle(LinearProgressViewStyle(tint: .blue))
                    .scaleEffect(x: 1, y: 0.8)
                    .padding(.horizontal, 10)
            }

            actionButtonsRow
        }
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(Color(UIColor.secondarySystemGroupedBackground))
                .shadow(color: Color.black.opacity(0.14), radius: 6, x: 0, y: 3)
        )
    }

    private var statsSummaryRow: some View {
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                Text(String(format: "%.0f", routeEngine.currentSpeedKmh))
                    .font(.subheadline.bold())
                Text("km/h")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            Divider().frame(height: 14)

            HStack(spacing: 2) {
                Text(formatDistanceMeters(routeEngine.totalDistanceMeters))
                    .font(.caption.bold())
                Text("(\(routeEngine.waypoints.count)đ)")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            if !routeEngine.waypoints.isEmpty {
                Divider().frame(height: 14)
                HStack(spacing: 3) {
                    Image(systemName: "clock")
                        .font(.system(size: 10))
                        .foregroundColor(.blue)
                    Text(routeEngine.etaFormattedDuration)
                        .font(.caption.bold())
                    Text("(\(routeEngine.etaArrivalTimeString))")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }

            Spacer()

            if routeEngine.isCalculatingRoute {
                ProgressView().scaleEffect(0.65)
            }
        }
        .padding(.horizontal, 10)
    }

    /// Mode toggles row: [Liên tục / Dừng điểm] to the LEFT of [Đường / Thẳng], followed by 3-state loop button.
    private var routeModeTogglesRow: some View {
        HStack(spacing: 6) {
            // Left of route mode button: Continuous vs Pause at each waypoint
            Button {
                routeEngine.toggleWaypointPauseMode()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: routeEngine.waypointPauseMode.systemImage)
                        .font(.system(size: 11, weight: .semibold))
                    Text(routeEngine.waypointPauseMode.shortTitle)
                        .font(.caption2.bold())
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(routeEngine.waypointPauseMode == .pauseAtEachPoint ? Color.purple.opacity(0.18) : Color(.systemGray5))
                .foregroundColor(routeEngine.waypointPauseMode == .pauseAtEachPoint ? .purple : .primary)
                .cornerRadius(6)
            }

            // Road vs Straight (recalculates existing segments)
            Button {
                routeEngine.toggleAutoRouting()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: routeEngine.isAutoRouting ? "car.fill" : "point.topleft.down.curvedto.point.bottomright.up")
                        .font(.system(size: 11, weight: .semibold))
                    Text(routeEngine.isAutoRouting ? "Đường" : "Thẳng")
                        .font(.caption2.bold())
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(routeEngine.isAutoRouting ? Color.blue.opacity(0.18) : Color(.systemGray5))
                .foregroundColor(routeEngine.isAutoRouting ? .blue : .primary)
                .cornerRadius(6)
            }

            // 3-Mode Loop button: 1 lần / Khứ hồi / Xoay vòng
            Button {
                routeEngine.cycleLoopMode()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: routeEngine.loopMode.systemImage)
                        .font(.system(size: 11, weight: .semibold))
                    Text(routeEngine.loopMode.shortTitle)
                        .font(.caption2.bold())
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(routeEngine.loopMode == .normal ? Color(.systemGray5) : Color.teal.opacity(0.2))
                .foregroundColor(routeEngine.loopMode == .normal ? .primary : .teal)
                .cornerRadius(6)
            }

            Spacer()
        }
        .padding(.horizontal, 10)
    }

    private var liveSpeedSliderRow: some View {
        HStack(spacing: 6) {
            Button {
                routeEngine.setGlobalSpeedKmh(routeEngine.globalBaseSpeedKmh - 5)
            } label: {
                Text("-5")
                    .font(.caption2.bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color(.systemGray5))
                    .cornerRadius(4)
            }

            Slider(
                value: Binding(
                    get: { routeEngine.globalBaseSpeedKmh },
                    set: { routeEngine.setGlobalSpeedKmh($0) }
                ),
                in: 10...120,
                step: 1
            )

            Button {
                routeEngine.setGlobalSpeedKmh(routeEngine.globalBaseSpeedKmh + 5)
            } label: {
                Text("+5")
                    .font(.caption2.bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color(.systemGray5))
                    .cornerRadius(4)
            }

            Text("\(Int(routeEngine.globalBaseSpeedKmh)) km/h")
                .font(.caption.bold())
                .frame(width: 52, alignment: .trailing)
        }
        .padding(.horizontal, 10)
    }

    private var actionButtonsRow: some View {
        HStack(spacing: 6) {
            if routeEngine.isSimulating {
                Button {
                    routeEngine.completeRouteAndClear()
                    AlertKitAPI.present(title: "Đã hoàn thành!", icon: .done, style: .iOS17AppleMusic, haptic: .success)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "flag.checkered")
                            .font(.system(size: 12, weight: .bold))
                        Text("Hoàn thành")
                    }
                    .font(.caption.bold())
                    .padding(.vertical, 7)
                    .padding(.horizontal, 10)
                    .background(Color.blue)
                    .foregroundColor(.white)
                    .cornerRadius(8)
                }
            } else {
                Button {
                    routeEngine.clearRoute()
                    AlertKitAPI.present(title: "Đã xóa tuyến đường!", icon: .done, style: .iOS17AppleMusic, haptic: .success)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "trash")
                        Text("Xóa")
                    }
                    .font(.caption.bold())
                    .padding(.vertical, 7)
                    .padding(.horizontal, 10)
                    .background(Color(.systemGray5))
                    .foregroundColor(.red)
                    .cornerRadius(8)
                }
                .disabled(routeEngine.waypoints.isEmpty || (routeEngine.isSimulating && !routeEngine.canEditWaypoint(at: routeEngine.waypoints.count - 1)))
            }

            Button {
                routeEngine.removeLastWaypoint()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.uturn.backward")
                    Text("Lùi")
                }
                .font(.caption)
                .padding(.vertical, 7)
                .padding(.horizontal, 8)
                .background(Color(.systemGray5))
                .foregroundColor(.primary)
                .cornerRadius(8)
            }
            .disabled(routeEngine.waypoints.isEmpty || (routeEngine.isSimulating && !routeEngine.canEditWaypoint(at: routeEngine.waypoints.count - 1)))

            Button {
                showSegmentSheet = true
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "speedometer")
                    Text("Đoạn (\(routeEngine.displaySegments.count))")
                }
                .font(.caption)
                .padding(.vertical, 7)
                .padding(.horizontal, 8)
                .background(Color.blue.opacity(0.12))
                .foregroundColor(.blue)
                .cornerRadius(8)
            }
            .disabled(routeEngine.displaySegments.isEmpty)

            Spacer()

            if !routeEngine.isSimulating {
                Button {
                    routeEngine.startSimulation()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "play.fill")
                        Text("Chạy")
                    }
                    .font(.subheadline.bold())
                    .foregroundColor(.white)
                    .padding(.vertical, 7)
                    .padding(.horizontal, 14)
                    .background(!routeEngine.waypoints.isEmpty ? Color.green : Color.gray)
                    .cornerRadius(8)
                }
                .disabled(routeEngine.waypoints.isEmpty || (routeEngine.isSimulating && !routeEngine.canEditWaypoint(at: routeEngine.waypoints.count - 1)))
            } else {
                Button {
                    if routeEngine.isPaused {
                        routeEngine.resumeSimulation()
                    } else {
                        routeEngine.pauseSimulation(reason: "Đã tạm dừng")
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: routeEngine.isPaused ? "play.fill" : "pause.fill")
                        Text(routeEngine.isPaused ? "Tiếp tục" : "Tạm dừng")
                    }
                    .font(.subheadline.bold())
                    .foregroundColor(.white)
                    .padding(.vertical, 7)
                    .padding(.horizontal, 10)
                    .background(routeEngine.isPaused ? Color.green : Color.orange)
                    .cornerRadius(8)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 2)
    }

    // MARK: - Stop GPS Alert Overlay

    private var centeredStopAlertView: some View {
        ZStack {
            Color.black.opacity(0.4)
                .ignoresSafeArea()
                .onTapGesture {
                    stopAlertDismissWorkItem?.cancel()
                    withAnimation(.easeInOut(duration: 0.25)) {
                        showCenteredStopAlert = false
                    }
                }

            VStack(spacing: 16) {
                Image(systemName: "location.slash.fill")
                    .font(.system(size: 54, weight: .bold))
                    .foregroundColor(.red)

                Text("ĐANG TRẢ GPS THẬT...")
                    .font(.system(size: 22, weight: .black))
                    .foregroundColor(.primary)

                Text("Đã tắt giả lập. Chờ thanh trạng thái báo GPS thật ổn định trước khi mở app khác.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 8)
            }
            .padding(.vertical, 28)
            .padding(.horizontal, 32)
            .background(
                RoundedRectangle(cornerRadius: 24)
                    .fill(Color(UIColor.systemBackground))
                    .shadow(color: Color.black.opacity(0.35), radius: 25, x: 0, y: 12)
            )
            .scaleEffect(showCenteredStopAlert ? 1.0 : 0.8)
            .transition(.scale.combined(with: .opacity))
        }
        .zIndex(999)
    }

    // MARK: - Simulation Actions & Dialogs

    private func startSingleSimulation(
        at coordinate: CLLocationCoordinate2D,
        title: String?,
        altitude: Double,
        toastTitle: String = "Đã bật GPS!"
    ) {
        let location = CLLocation(
            coordinate: coordinate,
            altitude: altitude,
            horizontalAccuracy: 4.0,
            verticalAccuracy: 4.0,
            timestamp: Date()
        )
        LocationSimulationManager.startSingleLocation(location, enableDrift: true)
        RouteKeepAlive.shared.start()
        routeEngine.recordSinglePointStarted(coordinate: coordinate, title: title, altitude: altitude)
        AlertKitAPI.present(title: toastTitle, icon: .done, style: .iOS17AppleMusic, haptic: .success)
    }

    private func triggerStopGPS() {
        routeEngine.stopSimulation()

        stopAlertDismissWorkItem?.cancel()
        withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) {
            showCenteredStopAlert = true
        }

        let work = DispatchWorkItem {
            withAnimation(.easeInOut(duration: 0.25)) {
                showCenteredStopAlert = false
            }
        }
        stopAlertDismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    private func showManualCoordAlert() {
        UIApplication.shared.navixTextFieldAlert(
            title: "Nhập tọa độ (WGS-84)",
            message: "Nhập riêng hoặc dán cặp \"Vĩ độ, Kinh độ\" vào ô đầu",
            firstPlaceholder: "Vĩ độ (hoặc dán lat, lon)",
            secondPlaceholder: "Kinh độ (tùy chọn nếu đã dán)",
            keyboardType: .numbersAndPunctuation,
            confirmTitle: mode == .single ? "Giả lập" : "Thêm điểm"
        ) { firstText, secondText in
            guard let coordinate = parseCoordinateInput(first: firstText, second: secondText) else {
                UIApplication.shared.navixAlert(title: "Lỗi", body: "Tọa độ không hợp lệ!")
                return
            }
            mapCenterRequest = MapCenterRequest(coordinate: coordinate)
            let alt = Double(altitudeText) ?? 0.0
            if mode == .single {
                startSingleSimulation(at: coordinate, title: "Tọa độ nhập tay", altitude: alt)
            } else {
                routeEngine.addWaypoint(coordinate)
            }
        }
    }

    private func showAltitudeAlert() {
        UIApplication.shared.navixTextFieldAlert(
            title: "Cài đặt độ cao",
            firstPlaceholder: "Độ cao (mét)",
            firstInitialText: altitudeText,
            keyboardType: .numbersAndPunctuation,
            confirmTitle: "Áp dụng"
        ) { enteredAlt, _ in
            guard let raw = enteredAlt?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let altVal = Double(raw), altVal.isFinite else { return }

            altitudeText = raw
            routeEngine.simulationAltitude = altVal

            if mode == .single, let activeSingle = LocationSimulationManager.currentSimulatedCoordinate {
                startSingleSimulation(at: activeSingle, title: routeEngine.persistedSingleTitle, altitude: altVal)
            } else {
                routeEngine.persistState(immediate: true)
            }
        }
    }
}
