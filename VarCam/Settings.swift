import AVFoundation
import Foundation

/// Ống kính sau của iPhone.
enum Lens: String, Codable, CaseIterable {
    case ultraWide, wide, tele

    var deviceType: AVCaptureDevice.DeviceType {
        switch self {
        case .ultraWide: return .builtInUltraWideCamera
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

/// Ánh sáng sân → cách đặt màn trập.
enum Lighting: String, Codable, CaseIterable {
    /// Nắng / trời sáng: màn trập nhanh tối đa 1/500 s, bóng không nhoè.
    case outdoor
    /// Đèn sân (điện 50 Hz ở Việt Nam): màn trập khoá đúng 1/100 s → không nháy hình.
    case mains50
    /// Để iPhone tự chỉnh hoàn toàn.
    case auto

    var label: String {
        switch self {
        case .outdoor: return "Ngoài trời"
        case .mains50: return "Đèn sân"
        case .auto: return "Tự động"
        }
    }
}

enum Resolution: String, Codable, CaseIterable {
    case p720, p1080

    var size: (width: Int, height: Int) {
        switch self {
        case .p720: return (1280, 720)
        case .p1080: return (1920, 1080)
        }
    }

    var label: String {
        switch self {
        case .p720: return "720p"
        case .p1080: return "1080p"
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
    /// Giới hạn màn trập 1/500 s để bóng không bị nhoè (ISO tự tăng bù sáng).
    var fastShutter: Bool = true
    /// Lưới căn khung trên màn hình iPhone (không có trong hình phát đi).
    var grid: Bool = true
    /// Chèn giờ HH:mm:ss vào góc trên bên phải của hình (để trống = bật).
    var clock: Bool? = nil

    var showClock: Bool { clock ?? true }
    /// Ánh sáng sân (để trống = Đèn sân 50 Hz: an toàn cả ban ngày lẫn buổi tối).
    var lighting: Lighting? = nil

    var light: Lighting { lighting ?? .mains50 }
    /// Mã PIN 4 số để tablet được điều khiển iPhone này.
    var controlPin: String? = nil
    /// Xoay hình 180° (để trống = không xoay).
    var rotate180: Bool? = nil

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
