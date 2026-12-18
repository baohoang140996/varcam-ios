import CoreVideo
import Foundation

/// Phát hiện hình bị nháy (sọc sáng tối do đèn điện) khi đang dùng màn trập nhanh.
///
/// Màn trập ngắn hơn 1/100 s dưới đèn 50 Hz → mỗi hàng ảnh (cảm biến quét từng hàng) phơi ở pha sáng/tối khác
/// nhau → các dải ngang sáng tối, chạy dần giữa các khung. Đo độ sáng trung bình theo 64 dải ngang:
///  - so với "ảnh chuẩn" chụp ở 1/100 s ngay trước khi thử màn trập nhanh (cảnh tĩnh triệt tiêu, chỉ còn sọc nháy);
///  - so với khung liền trước (sọc nháy chạy giữa các khung; cầu thủ di chuyển chỉ ảnh hưởng vài dải → lấy trung vị).
/// Chạy trên hàng đợi hình; đọc kết quả từ hàng đợi khác qua khoá.
final class FlickerDetector {
    enum Mode { case off, reference, watch }

    private static let strips = 64
    private let lock = NSLock()
    private var mode: Mode = .off
    private var ref = [Double](repeating: 0, count: strips)
    private var refFrames = 0
    private var prev: [Double]?
    private var skip = 0
    private var flags: [Bool] = []
    private var tick = 0
    /// Đang trong giai đoạn thử (so với ảnh chuẩn) — chỉ vài giây đầu, sau đó chỉ so khung liền trước.
    private var probeUntil = Date.distantPast
    private var _flickering = false

    var active: Bool { lock.lock(); defer { lock.unlock() }; return mode != .off }
    var flickering: Bool { lock.lock(); defer { lock.unlock() }; return _flickering }
    var hasReference: Bool { lock.lock(); defer { lock.unlock() }; return refFrames >= 10 }

    func setMode(_ m: Mode, probeSeconds: Double = 0) {
        lock.lock()
        if m == .reference && mode != .reference { refFrames = 0 }
        mode = m
        prev = nil
        flags.removeAll()
        _flickering = false
        skip = 4
        probeUntil = probeSeconds > 0 ? Date().addingTimeInterval(probeSeconds) : .distantPast
        lock.unlock()
    }

    /// Màn trập / ISO vừa đổi → bỏ vài khung đầu (máy chưa áp xong).
    func exposureChanged() {
        lock.lock()
        skip = max(skip, 3)
        prev = nil
        lock.unlock()
    }

    func feed(_ pb: CVPixelBuffer) {
        lock.lock()
        let m = mode
        if m == .off { lock.unlock(); return }
        if skip > 0 { skip -= 1; lock.unlock(); return }
        // Đỡ nóng máy: không đo mọi khung.
        //  - ảnh chuẩn: 1/6 số khung là đủ (trung bình trượt);
        //  - canh nháy sau giai đoạn thử: 2 khung LIỀN NHAU trong mỗi 6 khung; thấy nghi nháy là đo lại mọi khung ngay.
        tick = (tick + 1) % 6
        if m == .reference {
            if tick != 0 { lock.unlock(); return }
        } else if Date() >= probeUntil && flags.count >= 6 && !flags.contains(true) {
            if tick > 1 { lock.unlock(); return }
            if tick == 0 { prev = nil }
        }
        lock.unlock()

        guard let p = profile(pb) else { return }

        lock.lock()
        defer { lock.unlock() }
        switch mode {
        case .off:
            return
        case .reference:
            // Trung bình trượt của ảnh ở 1/100 s (không nháy)
            let a = refFrames == 0 ? 1.0 : 0.15
            for i in 0..<Self.strips { ref[i] += (p[i] - ref[i]) * a }
            refFrames += 1
        case .watch:
            var flag = false
            let paired = prev != nil
            if let q = prev, median(absDiff(p, q)) > 0.022 { flag = true }
            if Date() < probeUntil && refFrames >= 10 {
                let r = zip(p, ref).map { $0 / max($1, 1e-3) }
                let mr = median(r)
                if mr > 0, median(r.map { abs($0 / mr - 1) }) > 0.035 { flag = true }
            }
            prev = p
            guard paired || flag else { return }   // khung đầu của cặp: chưa có gì để so
            flags.append(flag)
            if flags.count > 12 { flags.removeFirst(flags.count - 12) }
            _flickering = flags.count >= 6 && flags.filter { $0 }.count >= 5
        }
    }

    /// Độ sáng trung bình 64 dải ngang (đã chia cho độ sáng chung → không phụ thuộc ISO).
    private func profile(_ pb: CVPixelBuffer) -> [Double]? {
        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard CVPixelBufferGetPlaneCount(pb) >= 1, let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return nil }
        let w = CVPixelBufferGetWidthOfPlane(pb, 0)
        let h = CVPixelBufferGetHeightOfPlane(pb, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        guard w > 64, h > Self.strips * 2 else { return nil }
        let y = base.assumingMemoryBound(to: UInt8.self)
        var out = [Double](repeating: 0, count: Self.strips)
        let stripH = h / Self.strips
        var total = 0.0
        for s in 0..<Self.strips {
            var sum = 0
            var n = 0
            var row = s * stripH
            let end = row + stripH
            while row < end {
                let line = y + row * stride
                var x = 8
                while x < w - 8 { sum += Int(line[x]); n += 1; x += 16 }
                row += 2
            }
            let v = n > 0 ? Double(sum) / Double(n) : 0
            out[s] = v
            total += v
        }
        let mean = total / Double(Self.strips)
        guard mean > 8 else { return nil }   // quá tối, không đo được
        return out.map { $0 / mean }
    }

    private func absDiff(_ a: [Double], _ b: [Double]) -> [Double] { zip(a, b).map { abs($0 - $1) } }

    private func median(_ v: [Double]) -> Double {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        return s[s.count / 2]
    }
}
