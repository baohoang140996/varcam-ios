import CoreMedia
import Foundation
import VideoToolbox

/// Mã hoá H.264 bằng chip phần cứng của iPhone (VideoToolbox).
///  - Không có B-frame (độ trễ thấp, tablet tua từng khung chính xác).
///  - Khung khoá mỗi 1 giây (tablet cắt đoạn ghi 2 giây bắt đầu từ khung khoá).
///  - SPS/PPS gửi kèm mỗi khung khoá để tablet bắt hình lại ngay khi Wi-Fi chập chờn.
final class H264Encoder {
    struct Frame {
        let nals: [[UInt8]]
        let ts90k: Int64
        let key: Bool
    }

    var onFrame: ((Frame) -> Void)?
    /// Đổi giờ khung sang đồng hồ chính của iPhone (CameraEngine.hostTime).
    var toHost: ((CMTime) -> CMTime)?
    /// SPS, PPS, rộng, cao — gọi mỗi khi bộ tham số đổi.
    var onFormat: ((RTSPServer.Video) -> Void)?

    /// Khoảng cách khung khoá (giây).
    static let keyInterval: Double = 0.5

    private let lock = NSLock()
    private var session: VTCompressionSession?
    private var width = 0
    private var height = 0
    private var fps = 60
    private var bitrate = 10_000_000
    private var needsRebuild = true
    private var lastSps: [UInt8] = []
    private var lastPps: [UInt8] = []
    private var frameCount = 0
    /// Thời điểm khung khoá gần nhất đã yêu cầu. VideoToolbox trên iPhone không chắc tôn trọng
    /// MaxKeyFrameIntervalDuration nên app tự ép khung khoá mỗi 0,5 giây
    /// (ngắn → tablet tua từng khung khi check VAR nhanh gấp đôi: ít khung phải giải mã lại).
    private var lastKeyPts: CMTime = .invalid
    private var forceKey = false
    /// Tăng mỗi lần dựng lại bộ mã hoá: khung còn dở của bộ cũ không được đụng tới bộ đếm của bộ mới.
    private var generation = 0

    /// Ép khung kế tiếp là khung khoá (khi có tablet mới kết nối hoặc vừa mất gói).
    func requestKeyframe() {
        lock.lock()
        forceKey = true
        lock.unlock()
    }

    // ---- Nghỉ khi không ai xem ----
    private var hasClients = false
    private var liveOn = false
    /// Đã báo bộ tham số (SPS/PPS) của phiên mã hoá hiện tại → tablet hỏi là có ngay.
    private var formatReady = false
    /// Có máy đang nối vào (kể cả chưa xem) / đang live trực tiếp. Không có gì → ngừng mã hoá cho mát máy.
    func setClients(_ on: Bool) { lock.lock(); if on && !hasClients { forceKey = true }; hasClients = on; lock.unlock() }
    func setLive(_ on: Bool) { lock.lock(); if on && !liveOn { forceKey = true }; liveOn = on; lock.unlock() }

    /// Máy nóng: bộ mã hoá ưu tiên tiết kiệm điện (iOS 14+). Đổi thì dựng lại phiên mã hoá.
    var powerSave: Bool {
        get { lock.lock(); defer { lock.unlock() }; return save }
        set { lock.lock(); if newValue != save { save = newValue; needsRebuild = true }; lock.unlock() }
    }
    private var save = false

    // ---- Tự làm mới bộ mã hoá khi bitrate tụt ----
    // Đo 19/12 trên iPhone 8 (1080p60, đặt 14 Mbps): sau ~10 phút chạy liền, bộ mã hoá tự giảm dần còn 3,5 Mbps dù vẫn đủ
    // 60 khung/giây; đổi cảnh không tăng lại, dựng lại bộ mã hoá là về đủ ngay (máy vẫn nóng như cũ).
    // → cứ 20 giây đo một lần; dưới 65% mức đặt thì dựng phiên mã hoá mới, chuyển ở ngay một khung khoá.
    private static let rateWindow: Double = 20
    private static let rateFloor: Double = 0.65
    private var windowStart: CMTime = .invalid
    private var windowLast: CMTime = .invalid
    private var windowBytes = 0
    /// Chưa tới giờ này (giây, giờ của khung hình) thì không làm mới nữa.
    private var refreshAfter: Double = 0
    private var checkRefresh = false
    private var wantRefresh = false

    private func resetWindow() { windowStart = .invalid; windowLast = .invalid; windowBytes = 0 }

    /// Cộng dung lượng một khung vừa mã hoá xong. Gọi khi đang giữ khoá.
    private func measure(pts: CMTime, bytes: Int) {
        let gap = windowLast.isValid ? CMTimeGetSeconds(CMTimeSubtract(pts, windowLast)) : 0
        // Vừa ngừng mã hoá (không ai xem) hoặc giờ nhảy: đo lại từ đầu
        if !windowStart.isValid || gap < 0 || gap > 1 {
            windowStart = pts
            windowBytes = 0
        }
        windowLast = pts
        windowBytes += bytes
        let dur = CMTimeGetSeconds(CMTimeSubtract(pts, windowStart))
        guard dur >= H264Encoder.rateWindow else { return }
        let rate = Double(windowBytes) * 8 / dur
        let low = rate < Double(bitrate) * H264Encoder.rateFloor
        let now = CMTimeGetSeconds(pts)
        windowStart = pts
        windowBytes = 0
        if checkRefresh {
            // Vừa làm mới mà vẫn thấp: do cảnh đơn giản, không phải lỗi → 10 phút sau mới thử lại
            checkRefresh = false
            if low { refreshAfter = now + 600; return }
        }
        if low && now >= refreshAfter { wantRefresh = true }
    }

    /// Dựng phiên mã hoá mới thay phiên đang chạy, không mất khung. Gọi trên hàng đợi hình, KHÔNG giữ khoá.
    private func refreshSession() {
        lock.lock()
        wantRefresh = false
        let old = session, gen = generation, w = width, h = height
        let ok = old != nil && !needsRebuild
        lock.unlock()
        guard ok, let old, let fresh = makeSession(width: w, height: h) else { return }
        // Chờ phiên cũ trả hết khung đang dở (chúng cần khoá nên không được giữ khoá ở đây)
        VTCompressionSessionCompleteFrames(old, untilPresentationTimeStamp: .invalid)
        lock.lock()
        // Trong lúc chờ, phiên đã bị huỷ / đổi cấu hình → bỏ phiên mới
        guard gen == generation, session != nil, !needsRebuild else {
            lock.unlock()
            VTCompressionSessionInvalidate(fresh)
            return
        }
        session = fresh
        forceKey = true
        checkRefresh = true
        resetWindow()
        applyRate(fresh)
        lock.unlock()
        VTCompressionSessionInvalidate(old)
        AppLog.log("mã hoá", "bitrate tụt dưới mức đặt → đã làm mới bộ mã hoá")
    }

    /// Đổi số khung/giây hoặc bitrate (áp dụng từ khung kế tiếp).
    func configure(fps: Int, bitrateMbps: Int) {
        lock.lock()
        if fps != self.fps { needsRebuild = true }
        self.fps = fps
        self.bitrate = bitrateMbps * 1_000_000
        resetWindow()
        refreshAfter = 0
        checkRefresh = false
        wantRefresh = false
        if let s = session, !needsRebuild { applyRate(s) }
        lock.unlock()
    }

    /// Số khung đã mã hoá xong từ lần gọi trước.
    /// Khung đang chờ mã hoá / khung đã bỏ vì không kịp.
    private var inFlight = 0
    private(set) var dropped = 0

    func takeFrameCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let n = frameCount
        frameCount = 0
        return n
    }

    func invalidate() {
        lock.lock()
        let s = session
        session = nil
        needsRebuild = true
        generation &+= 1
        inFlight = 0
        lock.unlock()
        // Ngoài khoá: các khung đang mã hoá dở sẽ gọi handle() (cũng cần khoá)
        if let s { VTCompressionSessionInvalidate(s) }
    }

    /// Gọi trên hàng đợi hình của camera.
    func encode(_ sb: CMSampleBuffer) {
        guard let img = CMSampleBufferGetImageBuffer(sb) else { return }
        let w = CVPixelBufferGetWidth(img)
        let h = CVPixelBufferGetHeight(img)
        lock.lock()
        let refresh = wantRefresh && session != nil && !needsRebuild && w == width && h == height
        lock.unlock()
        if refresh { refreshSession() }
        lock.lock()
        // Không ai xem và không live: chỉ đếm khung, không mã hoá (có người nối vào là chạy lại từ khung khoá)
        if !hasClients && !liveOn && formatReady && session != nil && !needsRebuild && w == width && h == height {
            frameCount += 1
            lock.unlock()
            return
        }
        // Bộ mã hoá không theo kịp (4K / 120 khung trên máy yếu) → bỏ khung này thay vì dồn ứ
        // (dồn ứ giữ hết bộ đệm của camera → hình đứng, máy nóng, app treo)
        if inFlight >= 3 && !forceKey {
            dropped += 1
            lock.unlock()
            return
        }
        if session == nil || needsRebuild || w != width || h != height {
            // Đổi fps / độ phân giải: dựng lại bộ mã hoá. Phải huỷ bộ cũ NGOÀI khoá: lúc huỷ, VideoToolbox gọi
            // lại các khung đang mã hoá dở, mà lời gọi đó cũng cần khoá → nếu đang giữ khoá thì treo cả app
            // (hàng đợi hình đứng, màn hình đứng vì luồng chính chờ khoá; phải thoát app mở lại mới chạy).
            let old = session
            session = nil
            generation &+= 1
            inFlight = 0
            width = w
            height = h
            needsRebuild = false
            formatReady = false
            lastKeyPts = .invalid
            resetWindow()
            wantRefresh = false
            checkRefresh = false
            lock.unlock()
            if let old { VTCompressionSessionInvalidate(old) }
            let fresh = makeSession(width: w, height: h)
            lock.lock()
            session = fresh
        }
        let s = session
        let gen = generation
        let raw = CMSampleBufferGetPresentationTimeStamp(sb)
        let pts = toHost?(raw) ?? raw
        var key = forceKey || !lastKeyPts.isValid || CMTimeGetSeconds(CMTimeSubtract(pts, lastKeyPts)) >= H264Encoder.keyInterval - 0.004
        if CMTimeCompare(pts, lastKeyPts) < 0 { key = true }
        if key {
            lastKeyPts = pts
            forceKey = false
        }
        lock.unlock()
        guard let s else { return }
        lock.lock(); inFlight += 1; lock.unlock()
        let props: CFDictionary? = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil
        let st = VTCompressionSessionEncodeFrame(s, imageBuffer: img, presentationTimeStamp: pts, duration: .invalid,
                                                 frameProperties: props, infoFlagsOut: nil) { [weak self] status, _, buffer in
            guard let self else { return }
            self.lock.lock()
            // Khung của bộ mã hoá đã bị thay (đổi fps/độ phân giải) → bỏ, không đếm vào bộ mới
            let current = gen == self.generation
            if current { self.inFlight = max(0, self.inFlight - 1) }
            self.lock.unlock()
            guard current else { return }
            if status == kVTInvalidSessionErr { self.markBroken() }
            guard status == noErr, let buffer else { return }
            self.handle(buffer)
        }
        // iOS huỷ bộ mã hoá khi app chạy nền → dựng lại ở khung kế tiếp
        if st != noErr {
            lock.lock()
            if gen == generation { inFlight = max(0, inFlight - 1) }
            lock.unlock()
            markBroken()
        }
    }

    private func markBroken() {
        lock.lock()
        needsRebuild = true
        lock.unlock()
    }

    private func makeSession(width: Int, height: Int) -> VTCompressionSession? {
        var out: VTCompressionSession?
        let st = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                            codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                                            imageBufferAttributes: nil, compressedDataAllocator: nil,
                                            outputCallback: nil, refcon: nil, compressionSessionOut: &out)
        guard st == noErr, let s = out else { return nil }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: max(1, Int(Double(fps) * H264Encoder.keyInterval))))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: H264Encoder.keyInterval))
        if save, #available(iOS 14.0, *) {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaximizePowerEfficiency, value: kCFBooleanTrue)
        }
        applyRate(s)
        VTCompressionSessionPrepareToEncodeFrames(s)
        return s
    }

    private func applyRate(_ s: VTCompressionSession) {
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
        // Trần tức thời 1.5× trong 1 giây để khung khoá không làm nghẽn Wi-Fi
        let limits = [NSNumber(value: bitrate * 3 / 2 / 8), NSNumber(value: 1)] as CFArray
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits, value: limits)
    }

    private func handle(_ sb: CMSampleBuffer) {
        var key = true
        if let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
           let first = att.first, let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            key = !notSync
        }

        var nals: [[UInt8]] = []
        if key, let fmt = CMSampleBufferGetFormatDescription(sb) {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                               parameterSetSizeOut: nil, parameterSetCountOut: &count,
                                                               nalUnitHeaderLengthOut: nil)
            var sets: [[UInt8]] = []
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                                                                      parameterSetSizeOut: &size, parameterSetCountOut: nil,
                                                                      nalUnitHeaderLengthOut: nil) == noErr, let ptr {
                    sets.append(Array(UnsafeBufferPointer(start: ptr, count: size)))
                }
            }
            if sets.count >= 2 {
                nals.append(sets[0])
                nals.append(sets[1])
                lock.lock()
                let changed = sets[0] != lastSps || sets[1] != lastPps
                lastSps = sets[0]
                lastPps = sets[1]
                let info = RTSPServer.Video(sps: sets[0], pps: sets[1], fps: fps, width: width, height: height)
                lock.unlock()
                if changed { onFormat?(info) }
                lock.lock(); formatReady = true; lock.unlock()
            }
        }

        guard let block = CMSampleBufferGetDataBuffer(sb) else { return }
        let total = CMBlockBufferGetDataLength(block)
        guard total > 4 else { return }
        var bytes = [UInt8](repeating: 0, count: total)
        let st = bytes.withUnsafeMutableBytes { raw -> OSStatus in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: total, destination: raw.baseAddress!)
        }
        guard st == kCMBlockBufferNoErr else { return }
        // Dữ liệu dạng AVCC: [độ dài 4 byte][NAL]...
        var i = 0
        while i + 4 <= total {
            let len = Int(bytes[i]) << 24 | Int(bytes[i + 1]) << 16 | Int(bytes[i + 2]) << 8 | Int(bytes[i + 3])
            i += 4
            guard len > 0, i + len <= total else { break }
            let type = bytes[i] & 0x1F
            // Bỏ SEI/AUD; SPS/PPS đã thêm ở trên
            if type != 6 && type != 9 && type != 7 && type != 8 {
                nals.append(Array(bytes[i..<(i + len)]))
            }
            i += len
        }
        guard !nals.isEmpty else { return }
        // Xác định khung khoá chắc chắn nhất: có NAL IDR (loại 5)
        let hasIdr = nals.contains { !$0.isEmpty && ($0[0] & 0x1F) == 5 }
        if hasIdr && !key, let fmt = CMSampleBufferGetFormatDescription(sb) {
            // Khung khoá nhưng thẻ đính kèm không báo → vẫn chèn SPS/PPS
            var p0: UnsafePointer<UInt8>?, p1: UnsafePointer<UInt8>?
            var n0 = 0, n1 = 0
            if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: &p0, parameterSetSizeOut: &n0, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
               CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 1, parameterSetPointerOut: &p1, parameterSetSizeOut: &n1, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
               let p0, let p1 {
                nals.insert(Array(UnsafeBufferPointer(start: p1, count: n1)), at: 0)
                nals.insert(Array(UnsafeBufferPointer(start: p0, count: n0)), at: 0)
            }
        }
        key = key || hasIdr

        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        let ts90k = CMTimeConvertScale(pts, timescale: 90_000, method: .default).value
        lock.lock()
        frameCount += 1
        measure(pts: pts, bytes: total)
        lock.unlock()
        onFrame?(Frame(nals: nals, ts90k: ts90k, key: key))
    }
}
