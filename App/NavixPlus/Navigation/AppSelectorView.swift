//
//  AppSelectorView.swift
//  Navix+
//

import SwiftUI
import CoreLocation
import AlertKit

private enum AppListFilter: String, CaseIterable, Identifiable {
    case user = "Ứng dụng"
    case system = "Hệ thống"
    case selected = "Đã chọn"
    var id: String { rawValue }
}

struct AppSelectorView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var ipcBridge = RoothideIPCBridge.shared

    var currentMapCoordinate: CLLocationCoordinate2D?

    @State private var installedApps: [InstalledAppInfo] = []
    @State private var isLoading = true
    @State private var filter: AppListFilter = .user
    @State private var searchText: String = ""

    private var filteredApps: [InstalledAppInfo] {
        var list = installedApps

        // Append any manually-added bundle IDs not found in LSApplicationWorkspace
        let knownIDs = Set(list.map { $0.bundleIdentifier })
        for (bid, cfg) in ipcBridge.appConfigs where !knownIDs.contains(bid) {
            let synthetic = InstalledAppInfo()
            synthetic.bundleIdentifier = bid
            synthetic.displayName = cfg.displayName
            synthetic.isSystemApp = false
            list.append(synthetic)
        }

        switch filter {
        case .user:
            list = list.filter { !$0.isSystemApp }
        case .system:
            list = list.filter { $0.isSystemApp }
        case .selected:
            list = list.filter { ipcBridge.appConfigs[$0.bundleIdentifier]?.enabled == true }
        }

        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty {
            list = list.filter {
                $0.displayName.localizedCaseInsensitiveContains(q) ||
                $0.bundleIdentifier.localizedCaseInsensitiveContains(q)
            }
        }
        return list
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                Picker("Bộ lọc", selection: $filter) {
                    ForEach(AppListFilter.allCases) { f in
                        if f == .selected {
                            Text("\(f.rawValue) (\(ipcBridge.enabledAppCount))").tag(f)
                        } else {
                            Text(f.rawValue).tag(f)
                        }
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                List {
                    Section {
                        statusHeaderCard
                    }

                    Section(header: Text("Tùy chọn chống quét & đồng bộ")) {
                        Toggle(isOn: Binding(
                            get: { ipcBridge.microDriftEnabled },
                            set: { ipcBridge.setMicroDrift($0) }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Dao động nhẹ khi đứng yên")
                                    .font(.subheadline.weight(.medium))
                                Text("Tránh đứng chết tọa độ 8 số thập phân (Micro-drift ±1.5m)")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }

                        HStack(spacing: 10) {
                            Button {
                                promptManualBundleID()
                            } label: {
                                Label("Thêm Bundle ID", systemImage: "plus.app")
                                    .font(.caption.bold())
                                    .padding(.vertical, 6)
                                    .padding(.horizontal, 10)
                                    .background(Color.blue.opacity(0.12))
                                    .foregroundColor(.blue)
                                    .cornerRadius(8)
                            }
                            .buttonStyle(.borderless)

                            Spacer()

                            if ipcBridge.enabledAppCount > 0 {
                                Button {
                                    ipcBridge.disableAllApps()
                                    AlertKitAPI.present(title: "Đã tắt toàn bộ app", icon: .done, style: .iOS17AppleMusic, haptic: .success)
                                } label: {
                                    Label("Tắt tất cả", systemImage: "xmark.circle")
                                        .font(.caption.bold())
                                        .padding(.vertical, 6)
                                        .padding(.horizontal, 10)
                                        .background(Color.red.opacity(0.12))
                                        .foregroundColor(.red)
                                        .cornerRadius(8)
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }

                    Section(header: Text("Danh sách (\(filteredApps.count))")) {
                        if isLoading {
                            HStack {
                                Spacer()
                                ProgressView("Đang tải ứng dụng...")
                                Spacer()
                            }
                            .padding(.vertical, 20)
                        } else if filteredApps.isEmpty {
                            Text("Không tìm thấy ứng dụng phù hợp.")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                                .padding(.vertical, 12)
                        } else {
                            ForEach(filteredApps, id: \.bundleIdentifier) { app in
                                appRow(app)
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .searchable(text: $searchText, prompt: "Tìm tên app hoặc Bundle ID...")
            }
            .navigationTitle("Chọn ứng dụng Fake GPS")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Xong") {
                        dismiss()
                    }
                }
            }
            .onAppear {
                loadAppsIfNeeded()
            }
        }
        .navigationViewStyle(.stack)
    }

    private var statusHeaderCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "shield.lefthalf.filled.badge.checkmark")
                    .font(.title3)
                    .foregroundColor(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Đang chọn \(ipcBridge.enabledAppCount) ứng dụng")
                        .font(.subheadline.bold())
                    Text("Các app KHÔNG chọn sẽ không bị nạp thư viện và giữ nguyên GPS thật.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }

            if !ipcBridge.lastSyncMessage.isEmpty {
                Text(ipcBridge.lastSyncMessage)
                    .font(.caption2)
                    .foregroundColor(.blue)
            }

            Text("IPC nội bộ: \(ipcBridge.loopbackListening ? "Đang bật" : "Chưa mở") • Đã kết nối \(ipcBridge.loopbackClientCount) lượt")
                .font(.caption2)
                .foregroundColor(ipcBridge.loopbackClientCount > 0 ? .green : .secondary)

            Text("Lưu ý: Sau khi mới bật một app, bấm \"Mở lại app\" 1 lần để hệ thống nạp cấu hình cho app đó.")
                .font(.caption2)
                .foregroundColor(.orange)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func appRow(_ app: InstalledAppInfo) -> some View {
        let cfg = ipcBridge.appConfigs[app.bundleIdentifier]
        let isEnabled = cfg?.enabled ?? false

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                if let uiImg = app.icon {
                    Image(uiImage: uiImg)
                        .resizable()
                        .frame(width: 38, height: 38)
                        .clipShape(RoundedRectangle(cornerRadius: 9))
                } else {
                    Image(systemName: "app.fill")
                        .font(.system(size: 28))
                        .foregroundColor(.blue)
                        .frame(width: 38, height: 38)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(app.displayName)
                        .font(.subheadline.bold())
                        .lineLimit(1)
                    Text(app.bundleIdentifier)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                Toggle("", isOn: Binding(
                    get: { isEnabled },
                    set: { newVal in
                        impactHaptic(.light)
                        ipcBridge.setAppEnabled(bundleID: app.bundleIdentifier, displayName: app.displayName, enabled: newVal)
                    }
                ))
                .labelsHidden()
            }

            if isEnabled {
                HStack(spacing: 8) {
                    if let cfg, cfg.useCustomCoordinate {
                        Text(String(format: "Riêng: %.4f, %.4f", cfg.customLatitude, cfg.customLongitude))
                            .font(.caption2.bold())
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.purple.opacity(0.15))
                            .foregroundColor(.purple)
                            .cornerRadius(5)
                    } else {
                        Text("Theo bản đồ Navix+")
                            .font(.caption2.bold())
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.blue.opacity(0.14))
                            .foregroundColor(.blue)
                            .cornerRadius(5)
                    }

                    Spacer()

                    Menu {
                        Button("Dùng bản đồ / lộ trình Navix+") {
                            ipcBridge.setCustomCoordinate(bundleID: app.bundleIdentifier, displayName: app.displayName, useCustom: false)
                        }
                        if let mapCoord = currentMapCoordinate {
                            Button("Ghim vị trí đang xem trên bản đồ") {
                                ipcBridge.setCustomCoordinate(
                                    bundleID: app.bundleIdentifier,
                                    displayName: app.displayName,
                                    useCustom: true,
                                    coordinate: mapCoord
                                )
                            }
                        }
                        Button("Nhập tọa độ riêng cho app này...") {
                            promptCustomCoord(for: app)
                        }
                    } label: {
                        Text("Tọa độ")
                            .font(.caption2.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color(.systemGray5))
                            .foregroundColor(.primary)
                            .cornerRadius(6)
                    }

                    Button {
                        ipcBridge.relaunchTargetApp(bundleID: app.bundleIdentifier)
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.clockwise")
                            Text("Mở lại")
                        }
                        .font(.caption2.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.green.opacity(0.16))
                        .foregroundColor(.green)
                        .cornerRadius(6)
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
        .padding(.vertical, 3)
    }

    private func loadAppsIfNeeded() {
        guard installedApps.isEmpty else { return }
        let scale = UIScreen.main.scale
        DispatchQueue.global(qos: .userInitiated).async {
            let fetched = InstalledAppsProvider.fetchInstalledApps(withScale: scale)
            DispatchQueue.main.async {
                self.installedApps = fetched
                self.isLoading = false
            }
        }
    }

    private func promptManualBundleID() {
        UIApplication.shared.navixTextFieldAlert(
            title: "Thêm Bundle ID thủ công",
            firstPlaceholder: "Ví dụ: com.grabtaxi.passenger",
            secondPlaceholder: "Tên hiển thị (tùy chọn)",
            confirmTitle: "Thêm & Bật"
        ) { bidText, nameText in
            let bid = (bidText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !bid.isEmpty else { return }
            let name = (nameText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            ipcBridge.setAppEnabled(bundleID: bid, displayName: name.isEmpty ? bid : name, enabled: true)
            AlertKitAPI.present(title: "Đã thêm \(bid)", icon: .done, style: .iOS17AppleMusic, haptic: .success)
        }
    }

    private func promptCustomCoord(for app: InstalledAppInfo) {
        UIApplication.shared.navixTextFieldAlert(
            title: "Tọa độ riêng: \(app.displayName)",
            message: "Nhập riêng hoặc dán cặp \"lat, lon\" vào ô đầu",
            firstPlaceholder: "Vĩ độ (hoặc dán lat, lon)",
            secondPlaceholder: "Kinh độ (tùy chọn)",
            keyboardType: .numbersAndPunctuation,
            confirmTitle: "Áp dụng"
        ) { first, second in
            guard let coord = parseCoordinateInput(first: first, second: second) else {
                UIApplication.shared.navixAlert(title: "Lỗi", body: "Tọa độ không hợp lệ!")
                return
            }
            ipcBridge.setCustomCoordinate(
                bundleID: app.bundleIdentifier,
                displayName: app.displayName,
                useCustom: true,
                coordinate: coord
            )
            AlertKitAPI.present(title: "Đã ghim riêng cho \(app.displayName)", icon: .done, style: .iOS17AppleMusic, haptic: .success)
        }
    }
}
