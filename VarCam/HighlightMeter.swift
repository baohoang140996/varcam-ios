import CoreVideo
import Foundation

/// Đo phần trăm điểm ảnh bị CHÁY SÁNG (gần trắng tuyệt đối) trong khung hình.
/// Dùng để chống cháy: nhiều vùng cháy → hạ sáng (bằng ISO, màn trập giữ nguyên); hết cháy → trả lại.
/// Lấy mẫu thưa (mỗi 8 điểm ngang, 4 hàng dọc) và chỉ đo 1/3 số khung → gần như không tốn máy.
final class HighlightMeter {
    private let lock = NSLock()
    private var _clipped: Double = 0
    private var _mean: Double = 0
    private var counter = 0
    private var on = false
    /// Chỉ đo khi vòng tự chỉnh sáng đang chạy (chỉnh tay / đã khoá sáng thì không ai dùng kết quả).
    var enabled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return on }
        set { lock.lock(); on = newValue; lock.unlock() }
    }

    /// Tỉ lệ điểm ảnh cháy (0…1), trung bình trượt.
    var clipped: Double { lock.lock(); defer { lock.unlock() }; return _clipped }
    /// Độ sáng trung bình (0…255).
    var mean: Double { lock.lock(); defer { lock.unlock() }; return _mean }

    func feed(_ pb: CVPixelBuffer) {
        counter += 1
        // Đo thưa hơn khi hình lớn / nhiều khung (4K, 120 khung) để đỡ tải CPU
        let big = CVPixelBufferGetWidth(pb) > 2000
        guard counter % (big ? 8 : 6) == 0, enabled else { return }   // 60 khung/giây → 10 lần/giây, vòng chỉnh sáng chỉ cần 5
        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard CVPixelBufferGetPlaneCount(pb) >= 1, let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return }
        let w = CVPixelBufferGetWidthOfPlane(pb, 0)
        let h = CVPixelBufferGetHeightOfPlane(pb, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        guard w > 32, h > 32 else { return }
        let y = base.assumingMemoryBound(to: UInt8.self)
        var hot = 0
        var n = 0
        var sum = 0
        var row = 2
        while row < h - 2 {
            let line = y + row * stride
            var x = 4
            while x < w - 4 {
                let v = Int(line[x])
                sum += v
                // Dải "video range": trắng = 235 → từ 233 trở lên coi như cháy
                if v >= 233 { hot += 1 }
                n += 1
                x += 8
            }
            row += 4
        }
        guard n > 0 else { return }
        let c = Double(hot) / Double(n)
        let m = Double(sum) / Double(n)
        lock.lock()
        _clipped += (c - _clipped) * 0.35
        _mean += (m - _mean) * 0.35
        lock.unlock()
    }
}
