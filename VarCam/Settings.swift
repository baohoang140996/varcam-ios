import AVFoundation
import CoreGraphics
import Foundation

/// Ống kính sau của iPhone.
enum Lens: String, Codable, CaseIterable {
    case ultraWide, wide, tele

    var deviceType: AVCaptureDevice.DeviceType {
        switch self {
        case .ultraWide:
            // Ống kính 0.5× chỉ có từ iOS 13 (bản Lite chạy được trên iOS 12)
            if #available(iOS 13.0, *) { return .builtInUltraWideCamera }
            return .builtInWideAngleCamera
        case .wide: return .builtInWideAngleCamera
        case .tele: return .builtInTelephotoCamera
        }
    }

    var label: String {
        switch self {
        case .ultraWide: return "0.5×"
        case .wide: return "1×"
        case .tele: return "Tele"
        }
    }
}

/// Ánh sáng sân → cách đặt màn trập. Mọi chế độ (trừ "iPhone tự chỉnh") đều ƯU TIÊN MÀN TRẬP rồi mới tới ISO.
enum Lighting: String, Codable, CaseIterable {
    /// Mặc định: 1/100 s không nháy; đủ sáng thì thử màn trập nhanh, đo thấy nháy → về 1/100 s.
    case smart
    /// Đèn sân (điện 50 Hz ở Việt Nam): màn trập khoá đúng 1/100 s → không nháy hình.
    case mains50
    /// Nắng / trời sáng: màn trập nhanh 1/1000 → 1/250 s, bóng không nhoè.
    case outdoor
    /// Để iPhone tự chỉnh hoàn toàn.
    case auto
    /// Chỉnh tay (M): người dùng tự đặt màn trập + ISO. Khẩu độ iPhone cố định.
    case manual

    var label: String {
        switch self {
        case .smart: return "Thông minh"
        case .mains50: return "Đèn sân"
        case .outdoor: return "Ngoài trời"
        case .auto: return "Tự động"
        case .manual: return "Chỉnh tay"
        }
    }
}

/// Cách thu mic.
enum MicMode: String, Codable, CaseIterable {
    /// Toàn sân: mic sau, thu đa hướng, TẮT lọc ồn / tự cân âm lượng của iOS (giữ tiếng bóng, tiếng người ở xa) + khuếch đại nhẹ.
    case court
    /// Giọng nói: để iOS tự xử lý như quay video thường (lọc ồn, ưu tiên tiếng gần).
    case voice

    var label: String {
        switch self {
        case .court: return "Toàn sân"
        case .voice: return "Giọng nói"
        }
    }
}

/// Kiểu lưới căn khung trên màn hình iPhone (chỉ để căn vạch sân, không có trong hình phát đi).
enum GridStyle: String, Codable, CaseIterable {
    case thirds, quarters, fine, g8, g10, g12, diagonal

    var label: String {
        switch self {
        case .thirds: return "3×3"
        case .quarters: return "4×4"
        case .fine: return "6×6"
        case .g8: return "8×8"
        case .g10: return "10×10"
        case .g12: return "12×12"
        case .diagonal: return "Chéo"
        }
    }

    /// Lưới dày (≥ 8 ô): nét mờ hơn cho đỡ rối hình.
    var dense: Bool { self == .g8 || self == .g10 || self == .g12 }

    /// Các đoạn thẳng cần vẽ, toạ độ 0…1 theo khung hình (dấu + nhỏ ở giữa thì nơi vẽ tự thêm).
    var segments: [(CGPoint, CGPoint)] {
        func grid(_ n: Int) -> [(CGPoint, CGPoint)] {
            (1..<n).flatMap { i -> [(CGPoint, CGPoint)] in
                let t = CGFloat(i) / CGFloat(n)
                return [(CGPoint(x: t, y: 0), CGPoint(x: t, y: 1)), (CGPoint(x: 0, y: t), CGPoint(x: 1, y: t))]
            }
        }
        switch self {
        case .thirds: return grid(3)
        case .quarters: return grid(4)
        case .fine: return grid(6)
        case .g8: return grid(8)
        case .g10: return grid(10)
        case .g12: return grid(12)
        case .diagonal:
            // 2 đường chéo + đường ngang / dọc qua tâm: căn máy thẳng và cân giữa sân khi đặt góc chéo
            return [(CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 1)), (CGPoint(x: 1, y: 0), CGPoint(x: 0, y: 1))] + grid(2)
        }
    }
}

enum Resolution: String, Codable, CaseIterable {
    case p720, p1080, p2160

    var size: (width: Int, height: Int) {
        switch self {
        case .p720: return (1280, 720)
        case .p1080: return (1920, 1080)
        case .p2160: return (3840, 2160)
        }
    }

    var label: String {
        switch self {
        case .p720: return "720p"
        case .p1080: return "1080p"
        case .p2160: return "4K"
        }
    }
}

/// Cấu hình phát hình, lưu lại giữa các lần mở app.
struct StreamSettings: Codable, Equatable {
    /// Tên hiện trên tablet khi tìm camera.
    var name: String = "VAR Cam iPhone"
    var resolution: Resolution = .p1080
    var fps: Int = 60
    var bitrateMbps: Int = 10
    var lens: Lens = .wide
    var audio: Bool = true
    /// Cách thu mic (để trống = Toàn sân).
    var micMode: MicMode? = nil

    var mic: MicMode { micMode ?? .court }
    /// Giới hạn màn trập 1/500 s để bóng không bị nhoè (ISO tự tăng bù sáng).
    var fastShutter: Bool = true
    /// Lưới căn khung trên màn hình iPhone (không có trong hình phát đi).
    var grid: Bool = true
    /// Kiểu lưới (để trống = 3×3).
    var gridStyle: GridStyle? = nil
    var gridKind: GridStyle { gridStyle ?? .thirds }
    /// Chèn giờ HH:mm:ss vào góc trên bên phải của hình (để trống = bật).
    var clock: Bool? = nil

    var showClock: Bool { clock ?? true }
    /// Ánh sáng sân (để trống = Đèn sân 50 Hz: an toàn cả ban ngày lẫn buổi tối).
    var lighting: Lighting? = nil

    var light: Lighting { lighting ?? .smart }
    /// Chế độ Chỉnh tay: màn trập 1/x s (lưu x) và ISO. Để trống = 1/100 s, ISO 400.
    var manualShutter: Int? = nil
    var manualISO: Int? = nil

    var shutterDenom: Int { manualShutter ?? 100 }
    var isoValue: Int { manualISO ?? 400 }
    /// Các mức chọn nhanh (máy sẽ lọc theo khả năng thật của ống kính + fps).
    static let shutterSteps = [30, 50, 60, 100, 120, 200, 250, 500, 1000, 2000, 4000]
    static let isoSteps = [25, 50, 100, 200, 400, 800, 1600, 3200]
    /// Mã PIN 4 số để tablet được điều khiển iPhone này.
    var controlPin: String? = nil
    /// Xoay hình 180° (để trống = không xoay).
    var rotate180: Bool? = nil
    /// Chế độ ngoài trời / mát máy: người dùng tự bật (30 khung/giây, ≤ 1080p, ≤ 8 Mbps, mã hoá tiết kiệm điện).
    var cool: Bool? = nil
    var coolMode: Bool { cool ?? false }

    var rotated: Bool { rotate180 ?? false }

    private static let key = "streamSettings"

    static func load() -> StreamSettings {
        guard let data = UserDefaults.standard.data(forKey: key),
              let s = try? JSONDecoder().decode(StreamSettings.self, from: data) else { return StreamSettings() }
        return s
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: StreamSettings.key)
        }
    }
}
