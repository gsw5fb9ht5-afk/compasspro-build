import CoreLocation
import SwiftUI
import UniformTypeIdentifiers

public struct AccessorySettingsView: View {
    @ObservedObject public var bridge: VirtualAccessoryBridge

    @State private var selectedProxyFormat: ProxyRuleFormat = .shadowrocket
    @State private var copiedRuleFeedback = false
    @State private var copiedLogsFeedback = false
    @State private var copiedShortcutLinkFeedback = false
    @State private var shortcutTestFeedback: String?

    // Runtime MFi two-step file importer (.p7b then .pk8)
    @State private var showCertImporter = false
    @State private var showKeyImporter = false
    @State private var pendingCertURL: URL?
    @State private var mfiImportMessage: String?
    @State private var mfiImportIsError = false
    @State private var shareFileURL: URL?

    public init(bridge: VirtualAccessoryBridge) {
        self.bridge = bridge
    }

    public var body: some View {
        NavigationStack {
            Form {
                accessoryStatusSection
                mfiCertificateSection
                tuningSection
                antiSnapbackSection
                diagnosticsSection
            }
            .navigationTitle("Phụ kiện & Cài đặt")
            .fileImporter(
                isPresented: $showCertImporter,
                allowedContentTypes: [.data, .item],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first {
                        pendingCertURL = url
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            showKeyImporter = true
                        }
                    }
                case .failure(let error):
                    mfiImportIsError = true
                    mfiImportMessage = "Không thể chọn certificate.p7b: \(error.localizedDescription)"
                }
            }
            .fileImporter(
                isPresented: $showKeyImporter,
                allowedContentTypes: [.data, .item],
                allowsMultipleSelection: false
            ) { result in
                defer { pendingCertURL = nil }
                switch result {
                case .success(let urls):
                    guard let certURL = pendingCertURL, let keyURL = urls.first else { return }
                    do {
                        try bridge.importCustomMFi(certURL: certURL, keyURL: keyURL)
                        mfiImportIsError = false
                        mfiImportMessage = "Đã nhập cặp chứng chỉ MFi-v3 thành công!"
                    } catch {
                        mfiImportIsError = true
                        mfiImportMessage = "Chứng chỉ không hợp lệ: \(error.localizedDescription)"
                    }
                case .failure(let error):
                    mfiImportIsError = true
                    mfiImportMessage = "Không thể chọn identity.pk8: \(error.localizedDescription)"
                }
            }
            .sheet(isPresented: Binding(
                get: { shareFileURL != nil },
                set: { if !$0 { shareFileURL = nil } }
            )) {
                if let url = shareFileURL {
                    ActivityShareSheet(items: [url])
                }
            }
        }
    }

    // MARK: - Sections

    private var accessoryStatusSection: some View {
        Section {
            HStack {
                Label("Cơ chế định vị", systemImage: "cpu")
                Spacer()
                Text("Virtual Accessory iAP2")
                    .foregroundColor(.secondary)
                    .font(.subheadline)
            }

            HStack {
                Text("Phiên NMEA-0183")
                Spacer()
                if bridge.isSessionRunning {
                    Label(
                        bridge.isAccessoryLocationConfirmed ? "Đã khóa GPS Phụ kiện" : "Đang chờ iOS khóa...",
                        systemImage: bridge.isAccessoryLocationConfirmed ? "checkmark.seal.fill" : "clock.arrow.circlepath"
                    )
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(bridge.isAccessoryLocationConfirmed ? .green : .orange)
                } else {
                    Text("Sẵn sàng")
                        .foregroundColor(.secondary)
                }
            }

            if let tel = bridge.lastTelemetry {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("isProducedByAccessory:")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        Text(tel.isProducedByAccessory == true ? "TRUE (Phụ kiện MFi)" : "FALSE (Nội bộ máy)")
                            .font(.caption.monospaced().weight(.semibold))
                            .foregroundColor(tel.isProducedByAccessory == true ? .green : .orange)
                    }
                    HStack {
                        Text("isSimulatedBySoftware:")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        Text(tel.isSimulatedBySoftware == true ? "TRUE" : "FALSE")
                            .font(.caption.monospaced())
                            .foregroundColor(tel.isSimulatedBySoftware == true ? .orange : .green)
                    }
                    HStack {
                        Text("Tọa độ CoreLocation:")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        Text(String(format: "%.5f, %.5f (±%.0fm)", tel.latitude, tel.longitude, tel.horizontalAccuracy))
                            .font(.caption.monospaced())
                    }
                }
                .padding(.vertical, 2)
            }

            Button {
                bridge.verifyVirtualConnection()
            } label: {
                HStack {
                    if bridge.isVerifyingConnection {
                        ProgressView()
                            .padding(.trailing, 4)
                        Text("Đang kiểm tra bắt tay iAP2...")
                    } else {
                        Label("Kiểm tra kết nối Phụ kiện Ảo", systemImage: "bolt.shield")
                    }
                }
            }
            .disabled(bridge.isVerifyingConnection)

            if let verifyMsg = bridge.verificationResultMessage {
                Text(verifyMsg)
                    .font(.caption)
                    .foregroundColor(bridge.isVerificationSuccess ? .green : .red)
            }
        } header: {
            Text("Phụ kiện ảo & CoreLocation")
        } footer: {
            Text("Hoạt động không cần Jailbreak, không cần Pairing File hay VPN trên iOS 16–27.")
        }
    }

    private var mfiCertificateSection: some View {
        Section {
            HStack {
                Text("Nguồn chứng chỉ")
                Spacer()
                Text(bridge.mfiSource.description)
                    .font(.subheadline)
                    .foregroundColor(bridge.mfiSource == .missing ? .red : .green)
            }

            if !bridge.mfiSubjectSummary.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Subject:")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text(bridge.mfiSubjectSummary)
                        .font(.caption.monospaced())
                }
            }

            Button {
                mfiImportMessage = nil
                showCertImporter = true
            } label: {
                Label("Nhập cặp chứng chỉ (.p7b + .pk8)", systemImage: "key.viewfinder")
            }

            if bridge.mfiSource == .customDocuments {
                Button(role: .destructive) {
                    bridge.resetCustomMFiToBundle()
                    mfiImportIsError = false
                    mfiImportMessage = "Đã khôi phục chứng chỉ tích hợp sẵn."
                } label: {
                    Label("Dùng lại chứng chỉ mặc định trong app", systemImage: "arrow.uturn.backward")
                }
            }

            if let mfiImportMessage {
                Text(mfiImportMessage)
                    .font(.caption)
                    .foregroundColor(mfiImportIsError ? .red : .green)
            }
        } header: {
            Text("Chứng chỉ MFi-v3")
        } footer: {
            Text("File nhập tùy chỉnh được lưu tại Documents/MFi/ và ưu tiên dùng thay cho file mặc định.")
        }
    }

    private var tuningSection: some View {
        Section {
            Toggle("Vi sai GPS (Micro-Jitter ±0.6m)", isOn: $bridge.microJitterEnabled)
            Toggle("Tự hiệu chỉnh GCJ-02 (Trung Quốc đại lục)", isOn: $bridge.gcj02CorrectionEnabled)
            Toggle("Hiện chỉ báo định vị nền (Chấm xanh)", isOn: $bridge.backgroundIndicatorEnabled)

            Stepper(
                value: $bridge.intervalSeconds,
                in: 1.0...3.0,
                step: 0.5
            ) {
                HStack {
                    Text("Chu kỳ gửi NMEA")
                    Spacer()
                    Text(String(format: "%.1f giây", bridge.intervalSeconds))
                        .foregroundColor(.secondary)
                }
            }

            Picker("Đếm ngược PiP Làm mới GPS", selection: $bridge.refreshCountdownPreset) {
                ForEach(RefreshCountdownPreset.allCases) { preset in
                    Text(preset.title).tag(preset)
                }
            }

            Picker("Khi bật PiP Làm mới GPS", selection: $bridge.refreshLeaveAction) {
                ForEach(PiPRefreshLeaveAction.allCases) { action in
                    Text(action.title).tag(action)
                }
            }

            if bridge.refreshLeaveAction == .runShortcut {
                HStack {
                    Text("Tên Phím tắt:")
                        .foregroundColor(.secondary)
                    TextField("Ví dụ: DinhVi", text: $bridge.refreshShortcutName)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .multilineTextAlignment(.trailing)
                }

                Button {
                    let trimmed = bridge.refreshShortcutName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else {
                        shortcutTestFeedback = "Vui lòng nhập đúng tên Phím tắt đã tạo trong app Phím tắt."
                        return
                    }
                    bridge.testRunShortcut { ok in
                        shortcutTestFeedback = ok ? nil : "Không mở được Phím tắt \"\(trimmed)\". Kiểm tra lại tên chính xác."
                    }
                } label: {
                    Label("Chạy thử Phím tắt ngay", systemImage: "play.circle")
                }

                if let shortcutTestFeedback {
                    Text(shortcutTestFeedback)
                        .font(.caption)
                        .foregroundColor(.red)
                }
            }

            Button {
                UIPasteboard.general.string = "prefs:root=Privacy&path=LOCATION"
                copiedShortcutLinkFeedback = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    copiedShortcutLinkFeedback = false
                }
            } label: {
                Label(
                    copiedShortcutLinkFeedback ? "Đã sao chép link prefs:!" : "Sao chép link Dịch vụ định vị (cho Phím tắt)",
                    systemImage: "link"
                )
            }
        } header: {
            Text("Tối ưu chống phát hiện & Giữ nền")
        } footer: {
            Text("Để chạy Phím tắt 1 chạm: mở app Phím tắt (Shortcuts) → tạo phím tắt mới tên tuỳ chọn (vd: DinhVi) → thêm tác vụ \"Mở URL\" (Open URLs) dán link vừa sao chép → điền đúng tên đó vào mục trên.")
        }
    }

    private var antiSnapbackSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Label("Lưu ý khi giả lập xa >15 km", systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.orange)
                Text("iOS có thể quét trạm Wi-Fi xung quanh để đối chiếu (dead_reckoning_screening_block). Khuyến nghị tắt hẳn Wi-Fi trong ứng dụng Cài đặt (không chỉ Control Center), hoặc bật quy tắc chặn bên dưới trên Shadowrocket / Surge:")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.vertical, 4)

            Picker("Định dạng quy tắc Proxy", selection: $selectedProxyFormat) {
                ForEach(ProxyRuleFormat.allCases) { fmt in
                    Text(fmt.title).tag(fmt)
                }
            }

            Text(selectedProxyFormat.content)
                .font(.caption2.monospaced())
                .foregroundColor(.secondary)
                .textSelection(.enabled)
                .padding(.vertical, 4)

            HStack {
                Button {
                    UIPasteboard.general.string = selectedProxyFormat.content
                    copiedRuleFeedback = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        copiedRuleFeedback = false
                    }
                } label: {
                    Label(copiedRuleFeedback ? "Đã sao chép!" : "Sao chép Rule", systemImage: "doc.on.doc")
                }
                Spacer()
                Button {
                    if let url = try? selectedProxyFormat.writeTemporaryFile() {
                        shareFileURL = url
                    }
                } label: {
                    Label("Xuất file", systemImage: "square.and.arrow.up")
                }
            }
        } header: {
            Text("Chống bật lại vị trí thật (>15 km)")
        } footer: {
            Text("Chỉ chặn gs-loc.apple.com & gs-loc-cn.apple.com; giữ nguyên ls.apple.com để Apple Maps dẫn đường bình thường.")
        }
    }

    private var diagnosticsSection: some View {
        Section {
            if bridge.events.isEmpty {
                Text("Chưa có sự kiện nào.")
                    .foregroundColor(.secondary)
                    .font(.subheadline)
            } else {
                Button {
                    let logText = bridge.events.prefix(60).map {
                        let ts = ISO8601DateFormatter().string(from: $0.timestamp)
                        return "[\(ts)] \($0.name): \($0.detail)"
                    }.joined(separator: "\n")
                    UIPasteboard.general.string = logText
                    copiedLogsFeedback = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        copiedLogsFeedback = false
                    }
                } label: {
                    Label(copiedLogsFeedback ? "Đã sao chép nhật ký!" : "Sao chép nhật ký chẩn đoán", systemImage: "list.bullet.clipboard")
                }

                ForEach(bridge.events.prefix(25)) { event in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(event.name)
                                .font(.caption.monospaced().weight(.semibold))
                                .foregroundColor(event.isError ? .red : .primary)
                            Spacer()
                            Text(event.timestamp, style: .time)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        if !event.detail.isEmpty {
                            Text(event.detail)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        } header: {
            Text("Nhật ký giao thức iAP2 / MFi")
        }
    }
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
