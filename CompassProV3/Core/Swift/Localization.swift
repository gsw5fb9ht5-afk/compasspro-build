import Foundation

public enum AppLanguage: String, CaseIterable, Codable, Identifiable, Sendable {
    case system
    case vi

    public var id: String { rawValue }
    public var title: String { "Tiếng Việt" }
    public var locale: Locale { Locale(identifier: "vi_VN") }
    public var resolvedCode: String { "vi" }
    public var isRTL: Bool { false }
}

public enum L10n {
    public static let languageDefaultsKey = "compassv3.language"

    private static let table: [String: String] = [
        // PiP Guide
        "pip.header": "CompassPro · Làm mới GPS",
        "pip.step_badge": "Bước %d/3",
        "pip.preparing.headline": "Đang chuẩn bị làm mới...",
        "pip.preparing.subtitle": "Làm theo hướng dẫn nổi để bật/tắt Dịch vụ định vị",
        "pip.step1.headline": "① Tắt Dịch vụ định vị",
        "pip.step1.subtitle": "Vào Dịch vụ định vị → gạt Tắt để chạy đếm ngược 7s",
        "pip.step1.subtitle_seconds": "Mở Quyền riêng tư → Dịch vụ định vị → Tắt %ds",
        "pip.step1.distant_subtitle_seconds": "Tắt Dịch vụ định vị %ds & tắt hẳn Wi-Fi trong Cài đặt",
        "pip.step1.restore.subtitle": "Xóa bộ nhớ đệm phụ kiện; đếm ngược 7s sẽ tự bắt đầu",
        "pip.step2.headline": "② Đang xóa bộ nhớ đệm GPS",
        "pip.step2.restore.headline": "② Đang xóa cache phụ kiện",
        "pip.step2.subtitle": "Giữ Dịch vụ định vị TẮT cho tới khi đếm ngược xong",
        "pip.step3.enable.headline": "③ Bật lại Dịch vụ định vị",
        "pip.step3.enable.subtitle": "Hệ thống sẽ khóa GPS ảo tự động ngay lập tức",
        "pip.step3.restore.subtitle": "iOS sẽ trả về GPS thật ngay lập tức",
        "pip.step3.reopened.headline": "③ Đã bật Dịch vụ định vị",
        "pip.step3.reopened.subtitle": "Đang khóa GPS phụ kiện, vui lòng chờ 1–2s...",
        "pip.step3.subscribed.headline": "③ Đã đăng ký GPS phụ kiện",
        "pip.step3.subscribed.subtitle": "Đang đồng bộ tọa độ mục tiêu...",
        "pip.step3.retry_longer.headline": "Đang khóa lại · Hãy gạt TẮT thêm lần nữa",
        "pip.step3.retry_longer.subtitle": "Tắt Dịch vụ định vị thêm %ds & đảm bảo đã tắt Wi-Fi trong Cài đặt",
        "pip.step3.restoring.headline": "③ Đang nhận lại GPS thật...",
        "pip.step3.restoring.subtitle": "Đã bật Dịch vụ định vị, vui lòng chờ 1–2s",
        "pip.countdown.seconds": "%d s",
        "pip.countdown.now": "BẬT LẠI NGAY!",
        "pip.finish.succeeded.headline": "Đã khóa GPS Phụ kiện",
        "pip.finish.succeeded.message": "Đã chuyển tới \"%@\". Có thể chuyển sang app khác.",
        "pip.finish.restored.headline": "Đã khôi phục GPS thật",
        "pip.finish.restored.message": "Đã về lại vị trí thực tế của máy.",
        "pip.finish.cancelled.headline": "Đã hủy làm mới",
        "pip.finish.stopped.message": "Đã dừng phiên định vị",

        // Settings / Refresh presets
        "settings.refresh_countdown.auto": "Tự động (7s gần / 18s xa)",
        "settings.refresh_countdown.seconds": "%d giây",

        // Errors
        "error.mfi_unavailable": "Thiếu chứng chỉ MFi-v3 (certificate.p7b / identity.pk8). Vui lòng nhập file MFi trong tab Phụ kiện & Cài đặt.",
        "error.virtual.no_framework": "Không thể tải CoreAccessories.framework trên iOS này.",
        "error.virtual.no_client": "Không tìm thấy ACCTransportClient tương thích.",
        "error.virtual.incompatible_abi": "Giao diện phụ kiện ảo không tương thích (%@).",
        "error.virtual.socketpair": "Lỗi tạo socketpair phụ kiện ảo: %s",
        "error.virtual.create_conn": "Hệ thống từ chối tạo kết nối phụ kiện ảo.",
        "error.virtual.create_endpoint": "Hệ thống từ chối tạo endpoint iAP2.",
        "error.virtual.no_detection": "Endpoint ảo không phản hồi nhận diện iAP2.",

        // Trajectory modes
        "mode.fixed": "Điểm đơn",
        "mode.route": "Lộ trình",
        "mode.joystick": "Joystick",
        "route.goal.none": "Không giới hạn",
        "route.goal.distance": "Theo quãng đường",
        "route.goal.laps": "Theo số vòng",
        "route.creation.road": "Theo đường bộ",
        "route.creation.freehand": "Vẽ tay",
        "route.preset.walking": "Đi bộ",
        "route.preset.running": "Chạy bộ",
        "route.preset.cycling": "Xe đạp",
        "route.preset.driving": "Ô tô / Xe",
        "route.loop.once": "Dừng khi tới đích",
        "route.loop.round_trip": "Khứ hồi",
        "route.loop.closed": "Lặp nối Cuối → 1",
    ]

    public static var currentLanguage: AppLanguage { .vi }
    public static var resolvedLanguageCode: String { "vi" }
    public static var isRTL: Bool { false }
    public static var isChinese: Bool { false }
    public static var activeBundle: Bundle { .main }

    public static func invalidateCache() {}

    public static func tr(_ key: String) -> String {
        table[key] ?? key
    }

    public static func format(_ key: String, _ args: CVarArg...) -> String {
        let template = tr(key)
        return String(format: template, locale: Locale(identifier: "en_US_POSIX"), arguments: args)
    }

    public static func parseDouble(_ raw: String) -> Double? {
        var trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "−", with: "-")
        if !trimmed.contains(".") {
            let commas = trimmed.filter { $0 == "," }.count
            if commas == 1 {
                trimmed = trimmed.replacingOccurrences(of: ",", with: ".")
            }
        }
        return Double(trimmed)
    }
}
