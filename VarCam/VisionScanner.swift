import CoreVideo
import Foundation
import QuartzCore
#if !VARCAM_LITE
import Vision
#endif

/// Quét người + tư thế NGAY TRÊN iPhone (Vision, chạy trên chip AI) để tablet tính điểm (người dùng 14/12: tablet vừa trộn
/// hình vừa phát live, AI trên tablet chỉ nhìn ~3 lần/giây hình đã nén; iPhone nhìn hình gốc nét, ~10 lần/giây).
///
/// Tablet hỏi `POST /vision {"after": seq}` → các lần quét mới. Chỉ quét khi tablet đang hỏi (≤ 10 s trước) → không hỏi thì
/// không tốn pin / không nóng máy. Kết quả mỗi người giống hệt bộ nhận diện trên tablet (để dùng chung code tính điểm):
/// chân (giữa đáy khung), khung người, màu áo + quần, độ cao tay so với vai, bóng trong tay — toạ độ 0…1 trên hình gửi đi.
final class VisionScanner {
    struct Person {
        var foot: (Float, Float)
        var box: (Float, Float, Float, Float)      // trái, trên, phải, dưới (0…1, gốc trên-trái)
        var sig: [Float]                           // áo r,g,b + quần r,g,b
        var arm: Float?
        var ball: Float?
    }
    struct Frame { let seq: Int; let t: Double; let people: [Person] }

    /// Ưu tiên thấp hơn hàng đợi camera + mã hoá: máy bận thì quét chậm lại chứ hình gửi tablet không hụt khung.
    private let queue = DispatchQueue(label: "vision.scan", qos: .utility)
    private let lock = NSLock()
    private var frames: [Frame] = []
    private var seq = 0
    private var busy = false
    private var lastRunMs = 0.0
    private var lastAskMs = -1e12
    private var costMs = 0.0
    private var runs: [Double] = []
    /// 4 góc sân tablet đã kẻ (0…1): gần-trái, gần-phải, xa-trái, xa-phải → quét thêm vùng sân XA phóng to (người nhỏ).
    private var court: [Float]? = nil
    /// Đọc tư thế tay + bóng (chỉ để AI tính điểm, đã tắt từ 17/12). Mặc định KHÔNG: tự chuyển cảnh chỉ cần chân + màu áo,
    /// mà phần này chạy thêm 1 lần cho cả khung + 1 lần cho mỗi người. Cần lại thì tablet gửi "pose": true.
    private var poseOn = false
    func setPose(_ on: Bool) { lock.lock(); poseOn = on; lock.unlock() }

    func setCourt(_ c: [Float]?) { lock.lock(); court = (c?.count == 8) ? c : nil; lock.unlock() }
    private func courtHint() -> [Float]? { lock.lock(); defer { lock.unlock() }; return court }

    static func nowMs() -> Double { CACurrentMediaTime() * 1000 }

    /// Tablet còn đang hỏi kết quả?
    var active: Bool { lock.lock(); defer { lock.unlock() }; return VisionScanner.nowMs() - lastAskMs < 10_000 }

    /// Mức giảm tải vì nóng của app (AppModel): 1 = quét thưa, 2 = ngừng quét (tablet tự quét thay).
    private var heatLevel = 0
    var heat: Int {
        get { lock.lock(); defer { lock.unlock() }; return heatLevel }
        set { lock.lock(); heatLevel = newValue; lock.unlock() }
    }
    /// Tình trạng cho nhật ký: đang quét?, lần/giây, ms/lần.
    func stats() -> (active: Bool, rate: Double, costMs: Double) {
        lock.lock(); defer { lock.unlock() }
        let t = VisionScanner.nowMs()
        return (t - lastAskMs < 10_000, Double(runs.filter { t - $0 <= 5_000 }.count) / 5.0, costMs)
    }

    /// Khoảng cách giữa 2 lần quét theo nhiệt độ máy: nóng thì quét thưa lại (ưu tiên hình gửi đi). nil = không quét.
    private func intervalMs() -> Double? {
        if heatLevel >= 2 { return nil }
        if heatLevel == 1 { return 300 }
        switch ProcessInfo.processInfo.thermalState {
        // Thử trên video 14/12: 5 lần/giây 48/48, 10 lần/giây 46/48, 3,3 lần/giây 44/48 → 5 lần/giây (đúng nhất + mát máy)
        case .nominal: return 200
        case .fair: return 250
        case .serious: return 300
        default: return 500
        }
    }

    /// Gọi với mỗi khung hình (luồng camera). Rất nhẹ khi không quét.
    func feed(_ pb: CVPixelBuffer) {
        #if VARCAM_LITE
        return
        #else
        let now = VisionScanner.nowMs()
        lock.lock()
        let iv = intervalMs()
        let go = iv != nil && now - lastAskMs < 10_000 && !busy && now - lastRunMs >= iv!
        if go { busy = true; lastRunMs = now }
        lock.unlock()
        guard go else { return }
        queue.async {
            let t0 = VisionScanner.nowMs()
            // autoreleasepool: Vision giữ bộ nhớ đệm ảnh tới khi pool được xả → không xả thì sau ~2000 lần hết bộ nhớ đệm
            // ("Failed to create CVPixelBuffer", thử 14/12: quét trống từ phút thứ 4)
            let people = autoreleasepool { (try? self.scan(pb)) ?? [] }
            let t1 = VisionScanner.nowMs()
            self.lock.lock()
            self.seq += 1
            self.frames.append(Frame(seq: self.seq, t: now, people: people))
            if self.frames.count > 40 { self.frames.removeFirst(self.frames.count - 40) }
            self.costMs += (t1 - t0 - self.costMs) * 0.2
            self.runs.append(t1); self.runs.removeAll { t1 - $0 > 5_000 }
            self.busy = false
            self.lock.unlock()
        }
        #endif
    }

    /// Trả lời tablet: các lần quét có số thứ tự > [after].
    func reply(after: Int) -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        let now = VisionScanner.nowMs()
        // after rất lớn = tablet/Mac chỉ hỏi giờ để đồng bộ camera → không quét (trước đây mỗi lần hỏi là quét thêm 10 s)
        if after < 1_000_000_000 { lastAskMs = now }
        var out: [[String: Any]] = []
        for f in frames where f.seq > after {
            let p: [[Double]] = f.people.map { q in
                [Double(q.foot.0), Double(q.foot.1), Double(q.box.0), Double(q.box.1), Double(q.box.2), Double(q.box.3)] +
                    q.sig.map { Double($0) } + [Double(q.arm ?? -99), Double(q.ball ?? -1)]
            }
            out.append(["q": f.seq, "t": f.t, "p": p])
        }
        #if VARCAM_LITE
        let ok = false
        #else
        let ok = true
        #endif
        // pts = "host": giờ đóng trong khung hình cùng đồng hồ với "now" (tablet chỉ canh giờ theo iPhone khi có dòng này)
        return ["ok": ok, "pts": "host", "heat": heatLevel, "now": now, "seq": seq, "costMs": costMs, "rate": Double(runs.count) / 5.0, "frames": out]
    }

    #if !VARCAM_LITE
    // MARK: - Quét

    func scan(_ pb: CVPixelBuffer) throws -> [Person] {
        lock.lock(); let wantPose = poseOn; lock.unlock()
        let rects = VNDetectHumanRectanglesRequest()
        if #available(iOS 15.0, *) { rects.upperBodyOnly = false }
        let pose = VNDetectHumanBodyPoseRequest()
        let h = VNImageRequestHandler(cvPixelBuffer: pb, orientation: .up, options: [:])
        try h.perform(wantPose ? [rects, pose] : [rects])
        let img = YUV(pb)
        var poses = (wantPose ? pose.results ?? [] : []).compactMap { Joints($0) }
        var out: [Person] = []
        var boxes = (rects.results ?? []).map { o -> (Float, Float, Float, Float) in
            let b = o.boundingBox
            return (Float(b.minX), Float(1 - b.maxY), Float(b.maxX), Float(1 - b.minY))
        }
        // Nửa sân xa: người nhỏ → Vision chỉ thấy khi vùng quét đủ nhỏ (~480 px ngang trên hình 1080p, thử 14/12 trên video:
        // cả nửa sân xa 1 lần vẫn sót người) → chia nửa sân xa thành các ô ~1/4 khung, chồng lên nhau 1/4.
        // Lưu ý: kết quả tìm người khi có regionOfInterest vẫn tính theo CẢ khung hình (khác tìm tư thế: theo vùng).
        if let roi = farROI() {
            let tw = min(roi.2 - roi.0, 0.25), step = tw * 0.75
            let n = max(1, Int(ceil((roi.2 - roi.0 - tw) / step)) + 1)
            let reqs: [VNDetectHumanRectanglesRequest] = (0..<n).map { k in
                let x0 = n == 1 ? roi.0 : roi.0 + (roi.2 - roi.0 - tw) * Float(k) / Float(n - 1)
                let r2 = VNDetectHumanRectanglesRequest()
                if #available(iOS 15.0, *) { r2.upperBodyOnly = false }
                r2.regionOfInterest = CGRect(x: CGFloat(x0), y: CGFloat(1 - roi.3), width: CGFloat(tw), height: CGFloat(roi.3 - roi.1))
                return r2
            }
            try? h.perform(reqs)
            for r2 in reqs {
                for o in r2.results ?? [] {
                    let b = o.boundingBox
                    let nb = (Float(b.minX), Float(1 - b.maxY), Float(b.maxX), Float(1 - b.minY))
                    // Người bị cắt ở mép ô (khung chạm mép ô) → bỏ, ô bên cạnh thấy đủ
                    if let k = boxes.firstIndex(where: { overlap($0, nb) > 0.5 }) {
                        if nb.3 - nb.1 > boxes[k].3 - boxes[k].1 { boxes[k] = nb }
                    } else { boxes.append(nb) }
                }
            }
        }
        for b in boxes.prefix(14) {
            // Tư thế của người này: lấy bộ khớp có giữa vai nằm trong khung; không có (người nhỏ / sân xa) → đọc riêng
            // trên vùng quanh người (Vision tự cắt + phóng to)
            var j: Joints? = nil
            if let k = poses.firstIndex(where: { $0.inside(b) }) { j = poses.remove(at: k) }
            let bhPx = (b.3 - b.1) * Float(img?.h ?? 1080)
            if wantPose && j == nil && bhPx >= 32 {
                let r = VNDetectHumanBodyPoseRequest()
                let cx = (b.0 + b.2) / 2, cy = (b.1 + b.3) / 2
                let half = max((b.2 - b.0) * 0.9, (b.3 - b.1) * 0.65)
                let x0 = max(0, cx - half), x1 = min(1, cx + half), y0 = max(0, cy - half), y1 = min(1, cy + half)
                if x1 - x0 > 0.01 && y1 - y0 > 0.01 {
                    // regionOfInterest gốc dưới-trái
                    r.regionOfInterest = CGRect(x: CGFloat(x0), y: CGFloat(1 - y1), width: CGFloat(x1 - x0), height: CGFloat(y1 - y0))
                    try? h.perform([r])
                    j = (r.results ?? []).compactMap { Joints($0, roi: (x0, y0, x1, y1)) }.first { $0.inside(b) }
                }
            }
            var p = Person(foot: ((b.0 + b.2) / 2, b.3), box: b, sig: [], arm: nil, ball: nil)
            if let img {
                if let s = img.mean(b, fx: 0.25, fy0: 0.25, fy1: 0.55) {
                    p.sig = s
                    if let q = img.mean(b, fx: 0.3, fy0: 0.58, fy1: 0.75) { p.sig += q }
                }
            }
            if let j, let a = j.arm() {
                p.arm = a.arm
                if let img { p.ball = img.ball(wrists: j.wrists, torso: a.torso, boxH: b.3 - b.1) }
            }
            out.append(p)
        }
        return out
    }

    /// Vùng nửa sân xa như tablet (AutoDirector.withFarZoom): từ lưới tới vạch cuối xa, thêm chỗ đứng sau vạch + chiều cao
    /// người, gốc trên-trái. Vị trí lưới tính bằng phép chiếu sân (ảnh nghiêng nên lưới không nằm giữa 2 vạch cuối).
    private func farROI() -> (Float, Float, Float, Float)? {
        guard let c = courtHint(), let m = VisionScanner.homography(
            src: [(0, 0), (20, 0), (0, 44), (20, 44)],
            dst: [(c[0], c[1]), (c[2], c[3]), (c[4], c[5]), (c[6], c[7])]) else { return nil }
        let q = [(0, 22), (20, 22), (0, 44), (20, 44)].map { VisionScanner.apply(m, Float($0.0), Float($0.1)) }
        let minY = q.map { $0.1 }.min()!, maxY = q.map { $0.1 }.max()!, h0 = maxY - minY
        let l = max(0, q.map { $0.0 }.min()! - 0.05), r = min(1, q.map { $0.0 }.max()! + 0.05)
        let t = max(0, minY - h0 * 0.9 - 0.05), b = min(1, maxY + 0.03)
        return (r - l > 0.05 && b - t > 0.05) ? (l, t, r, b) : nil
    }

    /// Ma trận chiếu 3×3 từ 4 cặp điểm.
    static func homography(src: [(Float, Float)], dst: [(Float, Float)]) -> [Double]? {
        var a = [[Double]](repeating: [Double](repeating: 0, count: 9), count: 8)
        for i in 0..<4 {
            let x = Double(src[i].0), y = Double(src[i].1), u = Double(dst[i].0), v = Double(dst[i].1)
            a[2 * i] = [x, y, 1, 0, 0, 0, -u * x, -u * y, u]
            a[2 * i + 1] = [0, 0, 0, x, y, 1, -v * x, -v * y, v]
        }
        for c in 0..<8 {
            var p = c
            for r in c..<8 where abs(a[r][c]) > abs(a[p][c]) { p = r }
            if abs(a[p][c]) < 1e-12 { return nil }
            a.swapAt(c, p)
            for r in 0..<8 where r != c {
                let f = a[r][c] / a[c][c]
                for k in c..<9 { a[r][k] -= f * a[c][k] }
            }
        }
        return (0..<8).map { a[$0][8] / a[$0][$0] } + [1]
    }

    static func apply(_ m: [Double], _ x: Float, _ y: Float) -> (Float, Float) {
        let X = Double(x), Y = Double(y), d = m[6] * X + m[7] * Y + m[8]
        return (Float((m[0] * X + m[1] * Y + m[2]) / d), Float((m[3] * X + m[4] * Y + m[5]) / d))
    }

    /// Phần giao / khung nhỏ hơn (người bị cắt ở mép ô vẫn nhận ra là cùng 1 người).
    private func overlap(_ a: (Float, Float, Float, Float), _ b: (Float, Float, Float, Float)) -> Float {
        let iw = max(0, min(a.2, b.2) - max(a.0, b.0)), ih = max(0, min(a.3, b.3) - max(a.1, b.1))
        let m = min((a.2 - a.0) * (a.3 - a.1), (b.2 - b.0) * (b.3 - b.1))
        return m > 0 ? iw * ih / m : 0
    }

    private func iou(_ a: (Float, Float, Float, Float), _ b: (Float, Float, Float, Float)) -> Float {
        let iw = max(0, min(a.2, b.2) - max(a.0, b.0)), ih = max(0, min(a.3, b.3) - max(a.1, b.1))
        let i = iw * ih, u = (a.2 - a.0) * (a.3 - a.1) + (b.2 - b.0) * (b.3 - b.1) - i
        return u > 0 ? i / u : 0
    }

    /// Khớp cơ thể (toạ độ 0…1, gốc TRÊN-trái).
    private struct Joints {
        var sh: [(Float, Float)] = []; var hip: [(Float, Float)] = []; var wrists: [(Float, Float)] = []
        var shOk = 0

        init?(_ o: VNHumanBodyPoseObservation, roi: (Float, Float, Float, Float)? = nil) {
            guard let pts = try? o.recognizedPoints(.all) else { return nil }
            func get(_ n: VNHumanBodyPoseObservation.JointName, _ minC: Float) -> (Float, Float)? {
                guard let p = pts[n], p.confidence >= minC else { return nil }
                var x = Float(p.location.x), y = Float(1 - p.location.y)
                if let r = roi { x = r.0 + x * (r.2 - r.0); y = r.1 + y * (r.3 - r.1) }
                return (x, y)
            }
            sh = [get(.leftShoulder, 0.4), get(.rightShoulder, 0.4)].compactMap { $0 }
            hip = [get(.leftHip, 0.3), get(.rightHip, 0.3)].compactMap { $0 }
            wrists = [get(.leftWrist, 0.3), get(.rightWrist, 0.3)].compactMap { $0 }
            if sh.count < 2 || hip.isEmpty { return nil }
        }

        func inside(_ b: (Float, Float, Float, Float)) -> Bool {
            let x = (sh[0].0 + sh[1].0) / 2, y = (sh[0].1 + sh[1].1) / 2
            return x >= b.0 && x <= b.2 && y >= b.1 && y <= b.3
        }

        /// Như PoseDetector trên tablet: (vai − cổ tay cao nhất) / thân. > 0 = tay trên vai.
        func arm() -> (arm: Float, torso: Float)? {
            let s = (sh[0].1 + sh[1].1) / 2
            let hp = hip.map { $0.1 }.reduce(0, +) / Float(hip.count)
            let torso = hp - s
            guard torso > 0.005, let wr = wrists.map({ $0.1 }).min() else { return nil }
            return ((s - wr) / torso, torso)
        }
    }

    /// Đọc màu từ khung YUV 4:2:0 (2 mặt phẳng) của camera.
    private final class YUV {
        let pb: CVPixelBuffer; let w: Int; let h: Int
        let y: UnsafePointer<UInt8>; let ys: Int; let uv: UnsafePointer<UInt8>; let uvs: Int; let full: Bool

        init?(_ pb: CVPixelBuffer) {
            guard CVPixelBufferGetPlaneCount(pb) >= 2, CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
            guard let b0 = CVPixelBufferGetBaseAddressOfPlane(pb, 0), let b1 = CVPixelBufferGetBaseAddressOfPlane(pb, 1) else {
                CVPixelBufferUnlockBaseAddress(pb, .readOnly); return nil
            }
            self.pb = pb
            w = CVPixelBufferGetWidthOfPlane(pb, 0); h = CVPixelBufferGetHeightOfPlane(pb, 0)
            y = UnsafePointer(b0.assumingMemoryBound(to: UInt8.self)); ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            uv = UnsafePointer(b1.assumingMemoryBound(to: UInt8.self)); uvs = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
            full = CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        }
        deinit { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

        func rgb(_ x: Int, _ yy: Int) -> (Float, Float, Float) {
            var l = Float(y[yy * ys + x]); let o = (yy / 2) * uvs + (x / 2) * 2
            var cb = Float(uv[o]) - 128, cr = Float(uv[o + 1]) - 128
            if !full { l = (l - 16) * 1.164; cb *= 1.138; cr *= 1.138 }
            func c(_ v: Float) -> Float { min(255, max(0, v)) }
            return (c(l + 1.402 * cr), c(l - 0.344 * cb - 0.714 * cr), c(l + 1.772 * cb))
        }

        /// Màu trung bình vùng [fy0, fy1] chiều cao khung, bỏ [fx] mỗi bên (như PersonDetector.meanColor trên tablet).
        func mean(_ b: (Float, Float, Float, Float), fx: Float, fy0: Float, fy1: Float) -> [Float]? {
            let bw = b.2 - b.0, bh = b.3 - b.1
            let x0 = Int((b.0 + bw * fx) * Float(w)).clamped(0, w - 1), x1 = Int((b.2 - bw * fx) * Float(w)).clamped(0, w - 1)
            let y0 = Int((b.1 + bh * fy0) * Float(h)).clamped(0, h - 1), y1 = Int((b.1 + bh * fy1) * Float(h)).clamped(0, h - 1)
            if x1 - x0 < 3 || y1 - y0 < 3 { return nil }
            let st = max(1, min(x1 - x0, y1 - y0) / 24)
            var r: Float = 0, g: Float = 0, bl: Float = 0, n: Float = 0
            var yy = y0
            while yy < y1 { var x = x0; while x < x1 { let c = rgb(x, yy); r += c.0; g += c.1; bl += c.2; n += 1; x += st }; yy += st }
            return n > 0 ? [r / n, g / n, bl / n] : nil
        }

        /// Màu bóng (vàng chanh) quanh 2 cổ tay, gom thành 1 đốm cỡ quả bóng → số điểm / diện tích quả bóng.
        func ball(wrists: [(Float, Float)], torso: Float, boxH: Float) -> Float {
            let torsoPx = torso * Float(h)
            let rad = max(4, Int(torsoPx * 0.45))
            let ballD = boxH * Float(h) * 0.044
            let area = max(2, Float.pi / 4 * ballD * ballD)
            var yellow = 0
            for wr in wrists {
                let cx = Int(wr.0 * Float(w)), cy = Int(wr.1 * Float(h))
                let xa = (cx - rad).clamped(0, w - 1), xb = (cx + rad).clamped(0, w - 1)
                let ya = (cy - rad).clamped(0, h - 1), yb = (cy + rad).clamped(0, h - 1)
                if xb - xa < 2 || yb - ya < 2 { continue }
                var n = 0, mx0 = xb, mx1 = -1, my0 = yb, my1 = -1
                for yy in ya..<yb { for x in xa..<xb {
                    let c = rgb(x, yy)
                    let r = Int(c.0), g = Int(c.1), b = Int(c.2)
                    if g >= 160 && r >= 130 && b <= 130 && g - b >= 90 && r - b >= 60 && abs(r - g) <= 80 {
                        n += 1; mx0 = min(mx0, x); mx1 = max(mx1, x); my0 = min(my0, yy); my1 = max(my1, yy)
                    }
                } }
                let span = Float(max(mx1 - mx0, my1 - my0) + 1)
                if n > 0 && span <= ballD * 2.5 + 3 { yellow += n }
            }
            return Float(yellow) / area
        }
    }
    #endif
}

private extension Int {
    func clamped(_ a: Int, _ b: Int) -> Int { Swift.min(Swift.max(self, a), b) }
}
