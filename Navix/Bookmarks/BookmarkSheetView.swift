//
//  BookmarkSheetView.swift
//  Navix
//

import SwiftUI
import MapKit
import AlertKit

private enum BookmarkTab: String, CaseIterable, Identifiable {
    case places = "Địa điểm"
    case routes = "Tuyến mẫu"
    var id: String { rawValue }
}

struct BookmarkSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var bookmarkStore = BookmarkStore.shared
    @ObservedObject var routeEngine: RouteSimulationEngine

    var currentFakeCoord: CLLocationCoordinate2D?
    var searchRegion: MKCoordinateRegion
    var onSelectBookmark: (SavedBookmark) -> Void
    var onLoadSavedRoute: (SavedRoute) -> Void

    @State private var activeTab: BookmarkTab = .places
    @State private var searchQuery: String = ""
    @State private var searchResults: [MKMapItem] = []
    @State private var isSearching: Bool = false
    @State private var searchTask: DispatchWorkItem?

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                Picker("Danh mục", selection: $activeTab) {
                    ForEach(BookmarkTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                if activeTab == .places {
                    placesList
                } else {
                    routesList
                }
            }
            .navigationTitle("Đã lưu")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Đóng") {
                        dismiss()
                    }
                }
            }
        }
    }

    // MARK: - Places Tab

    private var placesList: some View {
        List {
            Section(header: Text("Tìm địa điểm để lưu")) {
                HStack {
                    Image(systemName: "magnifyingglass")
                        .foregroundColor(.secondary)
                    TextField("Nhập tên địa điểm hoặc địa chỉ...", text: $searchQuery)
                        .onChange(of: searchQuery) { newText in
                            performSearch(newText)
                        }
                    if isSearching {
                        ProgressView().scaleEffect(0.7)
                    } else if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                            searchResults = []
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.secondary)
                        }
                    }
                }

                ForEach(searchResults, id: \.self) { item in
                    HStack {
                        Image(systemName: "mappin.circle.fill")
                            .foregroundColor(.blue)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name ?? "Địa điểm")
                                .font(.subheadline.bold())
                            let subtitle = [
                                item.placemark.thoroughfare,
                                item.placemark.subLocality,
                                item.placemark.locality
                            ].compactMap { $0 }.joined(separator: ", ")
                            if !subtitle.isEmpty {
                                Text(subtitle)
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }
                        Spacer()
                        Button {
                            saveFromSearch(item)
                        } label: {
                            Text("Lưu")
                                .font(.caption.bold())
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Color.blue)
                                .foregroundColor(.white)
                                .cornerRadius(6)
                        }
                        .buttonStyle(BorderlessButtonStyle())
                    }
                }
            }

            if currentFakeCoord != nil || !routeEngine.waypoints.isEmpty {
                Section(header: Text("Lưu nhanh vị trí hiện tại")) {
                    if let fakeCoord = currentFakeCoord {
                        HStack {
                            Image(systemName: "location.fill")
                                .foregroundColor(.green)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Vị trí đang giả lập")
                                    .font(.subheadline.bold())
                                Text(String(format: "%.5f, %.5f", fakeCoord.latitude, fakeCoord.longitude))
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Button {
                                promptSavePlace(coord: fakeCoord, defaultName: "Vị trí đang giả lập")
                            } label: {
                                Text("Lưu")
                                    .font(.caption.bold())
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(Color.green)
                                    .foregroundColor(.white)
                                    .cornerRadius(6)
                            }
                            .buttonStyle(BorderlessButtonStyle())
                        }
                    }

                    ForEach(routeEngine.waypoints) { wp in
                        HStack {
                            Image(systemName: "flag.fill")
                                .foregroundColor(.orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Điểm \(wp.order) trong lộ trình")
                                    .font(.subheadline.bold())
                                Text(String(format: "%.5f, %.5f", wp.coordinate.latitude, wp.coordinate.longitude))
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Button {
                                promptSavePlace(coord: wp.coordinate, defaultName: "Điểm \(wp.order)")
                            } label: {
                                Text("Lưu")
                                    .font(.caption.bold())
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(Color.orange)
                                    .foregroundColor(.white)
                                    .cornerRadius(6)
                            }
                            .buttonStyle(BorderlessButtonStyle())
                        }
                    }
                }
            }

            Section(header: Text("Địa điểm đã lưu (\(bookmarkStore.bookmarks.count))")) {
                if bookmarkStore.bookmarks.isEmpty {
                    Text("Chưa có địa điểm nào được lưu.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .padding(.vertical, 8)
                } else {
                    ForEach(bookmarkStore.bookmarks) { bm in
                        Button {
                            onSelectBookmark(bm)
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "bookmark.circle.fill")
                                    .font(.title2)
                                    .foregroundColor(.blue)

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(bm.name)
                                        .font(.headline)
                                        .foregroundColor(.primary)
                                    if let sub = bm.subtitle, !sub.isEmpty {
                                        Text(sub)
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                            .lineLimit(1)
                                    }
                                    Text(String(format: "%.5f, %.5f", bm.latitude, bm.longitude))
                                        .font(.caption2)
                                        .foregroundColor(.gray)
                                }

                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                    }
                    .onDelete(perform: bookmarkStore.deleteBookmark)
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    // MARK: - Saved Routes Tab

    private var routesList: some View {
        List {
            if !routeEngine.waypoints.isEmpty {
                Section(header: Text("Lưu tuyến đường đang dựng")) {
                    Button {
                        promptSaveCurrentRoute()
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "plus.circle.fill")
                                .font(.title3)
                                .foregroundColor(.blue)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Lưu tuyến hiện tại (\(routeEngine.waypoints.count) điểm)")
                                    .font(.subheadline.bold())
                                    .foregroundColor(.primary)
                                Text("Lưu cả điểm đến, tốc độ từng đoạn và chế độ lặp")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                }
            }

            Section(header: Text("Tuyến đường đã lưu (\(bookmarkStore.savedRoutes.count))")) {
                if bookmarkStore.savedRoutes.isEmpty {
                    Text("Chưa có tuyến đường mẫu nào được lưu.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .padding(.vertical, 8)
                } else {
                    ForEach(bookmarkStore.savedRoutes) { route in
                        Button {
                            onLoadSavedRoute(route)
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "point.topleft.down.curvedto.point.bottomright.up.fill")
                                    .font(.title3)
                                    .foregroundColor(.blue)

                                VStack(alignment: .leading, spacing: 4) {
                                    Text(route.name)
                                        .font(.headline)
                                        .foregroundColor(.primary)
                                    HStack(spacing: 6) {
                                        Text("\(route.waypoints.count) điểm")
                                        Text("•")
                                        Text("\(Int(route.globalBaseSpeedKmh)) km/h")
                                        Text("•")
                                        Text(route.loopMode.shortTitle)
                                        Text("•")
                                        Text(route.waypointPauseMode.shortTitle)
                                    }
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                }

                                Spacer()
                                Image(systemName: "arrow.down.circle")
                                    .foregroundColor(.blue)
                            }
                            .contentShape(Rectangle())
                        }
                    }
                    .onDelete(perform: bookmarkStore.deleteSavedRoute)
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    // MARK: - Helpers

    private func performSearch(_ text: String) {
        searchTask?.cancel()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            searchResults = []
            isSearching = false
            return
        }

        isSearching = true
        let task = DispatchWorkItem { [searchRegion] in
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = trimmed
            request.region = searchRegion
            MKLocalSearch(request: request).start { response, _ in
                DispatchQueue.main.async {
                    self.isSearching = false
                    self.searchResults = response?.mapItems ?? []
                }
            }
        }
        searchTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: task)
    }

    private func saveFromSearch(_ item: MKMapItem) {
        let name = item.name ?? "Địa điểm mới"
        let coord = item.placemark.coordinate
        let subtitle = [item.placemark.locality, item.placemark.administrativeArea]
            .compactMap { $0 }
            .joined(separator: ", ")

        bookmarkStore.addBookmark(name: name, coordinate: coord, subtitle: subtitle)
        searchQuery = ""
        searchResults = []

        AlertKitAPI.present(
            title: "Đã lưu địa điểm!",
            icon: .done,
            style: .iOS17AppleMusic,
            haptic: .success
        )
    }

    private func promptSavePlace(coord: CLLocationCoordinate2D, defaultName: String) {
        UIApplication.shared.navixTextFieldAlert(
            title: "Đặt tên địa điểm",
            firstPlaceholder: defaultName,
            firstInitialText: defaultName,
            confirmTitle: "Lưu"
        ) { enteredText, _ in
            let trimmed = enteredText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let name = trimmed.isEmpty ? defaultName : trimmed
            bookmarkStore.addBookmark(name: name, coordinate: coord)
            AlertKitAPI.present(
                title: "Đã lưu địa điểm!",
                icon: .done,
                style: .iOS17AppleMusic,
                haptic: .success
            )
        }
    }

    private func promptSaveCurrentRoute() {
        let defaultName = "Tuyến \(bookmarkStore.savedRoutes.count + 1) (\(routeEngine.waypoints.count) điểm)"
        UIApplication.shared.navixTextFieldAlert(
            title: "Lưu tuyến đường mẫu",
            firstPlaceholder: "Nhập tên tuyến đường",
            firstInitialText: defaultName,
            confirmTitle: "Lưu"
        ) { enteredText, _ in
            let trimmed = enteredText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let name = trimmed.isEmpty ? defaultName : trimmed
            if let snapshot = routeEngine.buildSavedRouteSnapshot(named: name) {
                bookmarkStore.addSavedRoute(snapshot)
                AlertKitAPI.present(
                    title: "Đã lưu tuyến mẫu!",
                    icon: .done,
                    style: .iOS17AppleMusic,
                    haptic: .success
                )
            }
        }
    }
}
