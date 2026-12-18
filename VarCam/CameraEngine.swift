import AVFoundation
import UIKit

/// Camera sau + mic của iPhone (AVFoundation).
final class CameraEngine: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "cam.session")
    private let videoQueue = DispatchQueue(label: "cam.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "cam.audio", qos: .userInitiated)
    private let videoOut = AVCaptureVideoDataOutput()
    private let audioOut = AVCaptureAudioDataOutput()
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private var appliedMic: MicMode?
    private var outputsAdded = false
    private var orientation: AVCaptureVideoOrientation = .landscapeRight
    /// Xoay hình thêm 180° (iPhone gắn ngược / máy đang khoá xoay màn hình).
    private var flipped = false
    private(set) var device: AVCaptureDevice?

    /// Gọi trên hàng đợi hình / tiếng riêng.
    var onVideo: ((CMSampleBuffer) -> Void)?
    var onAudio: ((CMSampleBuffer) -> Void)?

    /// Độ phân giải → các mức khung/giây (30/60/120) mà ống kính này quay được.
    static func capabilities(_ lens: Lens) -> [Resolution: [Int]] {
        guard let dev = AVCaptureDevice.default(lens.deviceType, for: .video, position: .back) else { return [:] }
        var out: [Resolution: [Int]] = [:]
        for r in Resolution.allCases {
            let (w, h) = r.size
            let maxFps = dev.formats.filter {
                let d = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
                return Int(d.width) == w && Int(d.height) == h && CameraEngine.is8bit420($0)
            }.flatMap { $0.videoSupportedFrameRateRanges.map { $0.maxFrameRate } }.max() ?? 0
            let list = [30, 60, 120].filter { Double($0) <= maxFps + 0.01 }
            if !list.isEmpty { out[r] = list }
        }
        return out
    }

    /// Định dạng 8-bit 4:2:0 (420v hoặc 420f) — bộ mã hoá H.264 dùng được cả hai.
    static func is8bit420(_ f: AVCaptureDevice.Format) -> Bool {
        let t = CMFormatDescriptionGetMediaSubType(f.formatDescription)
        return t == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || t == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    }

    static func availableLenses() -> [Lens] {
        Lens.allCases.filter { l in
            if l == .ultraWide {
                if #available(iOS 13.0, *) {} else { return false }
            }
            return AVCaptureDevice.default(l.deviceType, for: .video, position: .back) != nil
        }
    }

    struct Applied {
        var error: String?
        var fps: Int
        var width: Int
        var height: Int
    }

    /// Áp cấu hình mới (đổi ống kính, độ phân giải, fps, tiếng). Kết quả trả về trên main thread.
    func apply(_ s: StreamSettings, done: @escaping (Applied) -> Void) {
        sessionQueue.async {
            let r = self.configure(s)
            if !self.session.isRunning { self.session.startRunning() }
            DispatchQueue.main.async { done(r) }
        }
    }

    func start() {
        sessionQueue.async { if !self.session.isRunning { self.session.startRunning() } }
    }

    func stop() {
        sessionQueue.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    /**
     * Toàn sân: app tự đặt phiên tiếng — chế độ đo (.measurement: iOS không lọc ồn, không tự cân âm lượng),
     * mic sau (cùng phía camera), kiểu thu đa hướng. Giọng nói: để phiên quay tự đặt như quay video thường.
     */
    private func configureAudioSession(_ mode: MicMode) {
        guard mode == .court else {
            session.automaticallyConfiguresApplicationAudioSession = true
            return
        }
        session.automaticallyConfiguresApplicationAudioSession = false
        let a = AVAudioSession.sharedInstance()
        do {
            try a.setCategory(.playAndRecord, mode: .measurement, options: [.mixWithOthers, .defaultToSpeaker])
            try a.setActive(true)
            if let mic = a.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                try? a.setPreferredInput(mic)
                let src = mic.dataSources?.first(where: { $0.orientation == .back }) ?? mic.dataSources?.first
                if let src = src {
                    if src.supportedPolarPatterns?.contains(.omnidirectional) == true {
                        try? src.setPreferredPolarPattern(.omnidirectional)
                    }
                    try? mic.setPreferredDataSource(src)
                }
            }
        } catch {
            // Không đặt được → để iOS tự đặt như cũ (vẫn có tiếng)
            session.automaticallyConfiguresApplicationAudioSession = true
        }
    }

    private func configure(_ s: StreamSettings) -> Applied {
        let (w, h) = s.resolution.size
        session.beginConfiguration()
        session.sessionPreset = .inputPriority

        // ---- Ống kính ----
        if let i = videoInput { session.removeInput(i) }
        videoInput = nil
        guard let dev = AVCaptureDevice.default(s.lens.deviceType, for: .video, position: .back)
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            session.commitConfiguration()
            return Applied(error: "Không tìm thấy camera sau", fps: 0, width: 0, height: 0)
        }
        do {
            let input = try AVCaptureDeviceInput(device: dev)
            if session.canAddInput(input) {
                session.addInput(input)
                videoInput = input
            }
        } catch {
            session.commitConfiguration()
            return Applied(error: "Không mở được camera: \(error.localizedDescription)", fps: 0, width: 0, height: 0)
        }
        device = dev

        // ---- Mic ----
        if s.audio && appliedMic != s.mic {
            // Đổi cách thu → gắn lại mic để phiên quay dùng cấu hình tiếng mới
            if let a = audioInput { session.removeInput(a); audioInput = nil }
            configureAudioSession(s.mic)
            appliedMic = s.mic
        }
        if s.audio {
            if audioInput == nil, let mic = AVCaptureDevice.default(for: .audio),
               let input = try? AVCaptureDeviceInput(device: mic), session.canAddInput(input) {
                session.addInput(input)
                audioInput = input
            }
        } else if let a = audioInput {
            session.removeInput(a)
            audioInput = nil
        }

        // ---- Đầu ra ----
        if !outputsAdded {
            videoOut.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            videoOut.alwaysDiscardsLateVideoFrames = true
            videoOut.setSampleBufferDelegate(self, queue: videoQueue)
            if session.canAddOutput(videoOut) { session.addOutput(videoOut) }
            audioOut.setSampleBufferDelegate(self, queue: audioQueue)
            if session.canAddOutput(audioOut) { session.addOutput(audioOut) }
            outputsAdded = true
        }
        applyConnection()
        session.commitConfiguration()

        // ---- Định dạng + fps (sau commit để session không đặt lại) ----
        let want = Double(s.fps)
        let sameSize = dev.formats.filter {
            let d = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
            return Int(d.width) == w && Int(d.height) == h && CameraEngine.is8bit420($0)
        }
        func maxFps(_ f: AVCaptureDevice.Format) -> Double {
            f.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 0
        }
        // Ưu tiên định dạng đủ fps, không gộp điểm ảnh (binned) để nét nhất
        let good = sameSize.filter { maxFps($0) >= want - 0.01 }
        // Ưu tiên dải màu video (420v) rồi mới tới dải đầy đủ (420f) — nhiều iPhone chỉ có 4K/120 ở 420f
        func isV(_ f: AVCaptureDevice.Format) -> Bool {
            CMFormatDescriptionGetMediaSubType(f.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        }
        let chosen = good.first { !$0.isVideoBinned && isV($0) } ?? good.first { !$0.isVideoBinned } ?? good.first
            ?? sameSize.max { maxFps($0) < maxFps($1) }
        var fps = s.fps
        var err: String?
        do {
            try dev.lockForConfiguration()
            if let f = chosen {
                dev.activeFormat = f
                fps = min(s.fps, Int(maxFps(f)))
            } else {
                err = "Ống kính này không có \(s.resolution.label) — dùng mặc định"
                fps = min(s.fps, Int(maxFps(dev.activeFormat)))
            }
            let dur = CMTime(value: 1, timescale: CMTimeScale(max(fps, 1)))
            dev.activeVideoMinFrameDuration = dur
            dev.activeVideoMaxFrameDuration = dur
            if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
            if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
            if dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { dev.whiteBalanceMode = .continuousAutoWhiteBalance }
            if dev.isSmoothAutoFocusSupported { dev.isSmoothAutoFocusEnabled = false }
            lighting = s.light
            manualShutter = s.shutterDenom
            manualISO = s.isoValue
            aeLocked = false
            applyLighting(dev)
            dev.videoZoomFactor = 1
            dev.unlockForConfiguration()
        } catch {
            err = "Không chỉnh được camera: \(error.localizedDescription)"
        }
        if fps < s.fps && err == nil { err = "Ống kính này chỉ quay tối đa \(fps) khung/giây ở \(s.resolution.label)" }
        let d = CMVideoFormatDescriptionGetDimensions(dev.activeFormat.formatDescription)
        return Applied(error: err, fps: fps, width: Int(d.width), height: Int(d.height))
    }

    // MARK: - Ánh sáng / màn trập (chống nháy đèn)

    private var lighting: Lighting = .smart
    /// Người dùng đã bấm "Khoá nét & sáng".
    private var aeLocked = false
    private var aeTimer: DispatchSourceTimer?
    /// Số chu kỳ nháy của đèn trong 1 lần phơi sáng (1 → 1/100 s; tối quá thì tăng lên 2, 3…).
    private var flickerCycles = 1
    private static let flickerPeriod = 1.0 / 100.0   // đèn điện 50 Hz nháy 100 lần/giây

    // ---- Ưu tiên màn trập ----
    /// Bậc màn trập nhanh (chỉ dùng khi KHÔNG có đèn nháy: nắng, LED không nháy).
    private static let ladder: [Double] = [1.0 / 1000, 1.0 / 500, 1.0 / 250]
    /// -1 = chế độ chống nháy (bội số 1/100 s); 0… = đang dùng bậc màn trập nhanh.
    private var fastIdx = -1
    private var brightSince: Date?
    private var probeStarted: Date?
    private var probeBlockedUntil = Date.distantPast
    private var probeBackoff: TimeInterval = 600
    private let flicker = FlickerDetector()
    // ---- Chống cháy sáng ----
    private let highlight = HighlightMeter()
    /// Quét người + tư thế cho tablet tính điểm (chỉ chạy khi tablet đang hỏi).
    let vision = VisionScanner()
    /// Bù sáng hiện tại (EV, ≤ 0): âm = đang hạ sáng để giữ chi tiết vùng sáng.
    private var evBias: Float = 0
    /// Bù sáng hiện tại để báo lên tablet.
    var highlightBias: Float { infoLock.lock(); defer { infoLock.unlock() }; return _evBiasShown }
    private var _evBiasShown: Float = 0

    /// Cập nhật bù sáng theo lượng điểm cháy (gọi mỗi 0,2 s). Chỉ hạ khi thật sự cháy, hết cháy thì trả lại.
    private func updateHighlightBias() {
        let c = highlight.clipped
        if c > 0.015 {
            evBias = max(evBias - (c > 0.05 ? 0.25 : 0.12), -1.5)
        } else if c < 0.004 {
            evBias = min(evBias + 0.06, 0)
        }
        infoLock.lock(); _evBiasShown = evBias; infoLock.unlock()
    }
    /// Màn trập đang dùng (để báo lên tablet). Ghi trên hàng đợi camera, đọc từ main → khoá.
    private let infoLock = NSLock()
    private var _shutterLabel = "—"
    private(set) var shutterLabel: String {
        get { infoLock.lock(); defer { infoLock.unlock() }; return _shutterLabel }
        set { infoLock.lock(); _shutterLabel = newValue; infoLock.unlock() }
    }
    /// ISO hiện tại (đọc nhanh, không cần chính xác tuyệt đối).
    var currentISO: Int { Int(device?.iso ?? 0) }
    /// Màn trập hiện tại dạng mẫu số 1/x s (0 = chưa có).
    var currentShutterDenom: Int {
        guard let d = device.map({ CMTimeGetSeconds($0.exposureDuration) }), d.isFinite, d > 0 else { return 0 }
        return Int((1 / d).rounded())
    }

    // ---- Chỉnh tay (M) ----
    private var manualShutter = 100
    private var manualISO = 400

    /// Giới hạn chỉnh tay của ống kính + fps hiện tại (đọc trên main, chỉ để hiển thị).
    struct ExposureRange {
        var minISO = 0, maxISO = 0
        /// Màn trập nhanh nhất / chậm nhất, dạng mẫu số 1/x s.
        var fastestDenom = 0, slowestDenom = 0
        /// Khẩu độ ống kính (iPhone cố định, chỉ đọc).
        var aperture: Double = 0
    }

    var exposureRange: ExposureRange {
        guard let dev = device else { return ExposureRange() }
        let f = dev.activeFormat
        var r = ExposureRange()
        r.minISO = Int(f.minISO.rounded(.up))
        r.maxISO = Int(f.maxISO.rounded(.down))
        let minD = CMTimeGetSeconds(f.minExposureDuration)
        var maxD = CMTimeGetSeconds(f.maxExposureDuration)
        let frame = CMTimeGetSeconds(dev.activeVideoMinFrameDuration)
        if frame.isFinite, frame > 0 { maxD = min(maxD, frame) }
        r.fastestDenom = minD > 0 ? Int((1 / minD).rounded(.down)) : 0
        r.slowestDenom = maxD > 0 ? Int((1 / maxD).rounded(.up)) : 0
        r.aperture = Double(dev.lensAperture)
        return r
    }

    /// Đặt màn trập (1/denom s) + ISO cho chế độ Chỉnh tay. Đang ở chế độ khác thì chỉ ghi nhớ.
    func setManual(shutterDenom: Int, iso: Int) {
        sessionQueue.async {
            self.manualShutter = max(1, shutterDenom)
            self.manualISO = max(1, iso)
            guard self.lighting == .manual, let dev = self.device, (try? dev.lockForConfiguration()) != nil else { return }
            self.applyLighting(dev)
            dev.unlockForConfiguration()
        }
    }

    func setLighting(_ l: Lighting) {
        sessionQueue.async {
            self.lighting = l
            self.probeBackoff = 600
            self.probeBlockedUntil = .distantPast
            guard let dev = self.device, (try? dev.lockForConfiguration()) != nil else { return }
            self.applyLighting(dev)
            dev.unlockForConfiguration()
        }
    }

    private func clampDuration(_ dev: AVCaptureDevice, _ d: CMTime) -> CMTime {
        var v = d
        if CMTimeCompare(v, dev.activeFormat.minExposureDuration) < 0 { v = dev.activeFormat.minExposureDuration }
        if CMTimeCompare(v, dev.activeFormat.maxExposureDuration) > 0 { v = dev.activeFormat.maxExposureDuration }
        // Màn trập không được dài hơn 1 khung (120 khung/giây → tối đa 1/120 s)
        if dev.activeVideoMinFrameDuration.isValid, CMTimeCompare(v, dev.activeVideoMinFrameDuration) > 0 { v = dev.activeVideoMinFrameDuration }
        return v
    }

    private func clampISO(_ dev: AVCaptureDevice, _ iso: Float) -> Float {
        guard iso.isFinite else { return dev.activeFormat.minISO }
        return min(max(iso, dev.activeFormat.minISO), dev.activeFormat.maxISO)
    }

    /// Thời gian phơi sáng không nháy: đúng bội số chu kỳ nháy của đèn và không dài hơn 1 khung hình.
    private func flickerFreeDuration(_ dev: AVCaptureDevice, cycles: Int) -> CMTime {
        let frame = CMTimeGetSeconds(dev.activeVideoMinFrameDuration)
        var k = max(1, cycles)
        if frame.isFinite, frame > 0 {
            while k > 1 && Double(k) * CameraEngine.flickerPeriod > frame { k -= 1 }
        }
        flickerCycles = k
        return clampDuration(dev, CMTime(seconds: Double(k) * CameraEngine.flickerPeriod, preferredTimescale: 1_000_000))
    }

    /// Gọi khi đã lockForConfiguration.
    private func applyLighting(_ dev: AVCaptureDevice) {
        stopAeLoop()
        // activeMaxExposureDuration chỉ đặt được ở chế độ tự động
        if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
        dev.activeMaxExposureDuration = .invalid
        // Video HDR chỉ dùng khi iPhone tự chỉnh sáng (chế độ màn trập cố định không hỗ trợ)
        if dev.activeFormat.isVideoHDRSupported {
            dev.automaticallyAdjustsVideoHDREnabled = false
            dev.isVideoHDREnabled = lighting == .auto
        }
        // Bù sáng của iPhone chỉ dùng ở chế độ tự chỉnh; chế độ màn trập cố định tự bù bằng ISO
        if lighting != .auto { dev.setExposureTargetBias(0, completionHandler: nil) }
        fastIdx = -1
        probeStarted = nil
        brightSince = nil
        flicker.setMode(.off)
        switch lighting {
        case .auto:
            shutterLabel = "Tự động"
            if !aeLocked { startAeLoop() }
        case .manual:
            // Chỉnh tay: đặt đúng màn trập + ISO, không có vòng tự chỉnh sáng
            guard dev.isExposureModeSupported(.custom) else { break }
            let d = clampDuration(dev, CMTime(value: 1, timescale: CMTimeScale(max(manualShutter, 1))))
            dev.setExposureModeCustom(duration: d, iso: clampISO(dev, Float(manualISO)), completionHandler: nil)
            shutterLabel = Self.label(CMTimeGetSeconds(d))
            return
        case .smart, .mains50, .outdoor:
            guard dev.isExposureModeSupported(.custom) else { break }
            let cur = CMTimeGetSeconds(dev.exposureDuration)
            let d: CMTime
            if lighting == .outdoor {
                fastIdx = 0
                d = clampDuration(dev, CMTime(seconds: Self.ladder[0], preferredTimescale: 1_000_000))
            } else {
                d = flickerFreeDuration(dev, cycles: 1)
                // Thông minh: ghi "ảnh chuẩn" ở 1/100 s để sau này thử màn trập nhanh có cái so sánh
                if lighting == .smart { flicker.setMode(.reference) }
            }
            let iso = clampISO(dev, dev.iso * Float(cur / max(CMTimeGetSeconds(d), 1e-4)))
            dev.setExposureModeCustom(duration: d, iso: iso, completionHandler: nil)
            shutterLabel = Self.label(CMTimeGetSeconds(d))
            if !aeLocked { startAeLoop() }
            return
        }
        if aeLocked, dev.isExposureModeSupported(.locked) { dev.exposureMode = .locked }
    }

    /// Màn trập khoá cứng → app tự chỉnh ISO (và số chu kỳ khi quá tối) để giữ độ sáng.
    private func startAeLoop() {
        stopAeLoop()
        let t = DispatchSource.makeTimerSource(queue: sessionQueue)
        t.schedule(deadline: .now() + 0.3, repeating: 0.2)
        t.setEventHandler { [weak self] in self?.aeStep() }
        t.resume()
        aeTimer = t
        highlight.enabled = true
    }

    private func stopAeLoop() {
        aeTimer?.cancel()
        aeTimer = nil
        highlight.enabled = false
    }

    /// Vòng tự chỉnh sáng ƯU TIÊN MÀN TRẬP: giữ màn trập nhanh nhất có thể, chỉnh ISO trước;
    /// ISO quá cao mới chậm màn trập lại. Ở chế độ Thông minh, chỉ dùng màn trập nhanh hơn 1/100 s khi đo thấy
    /// hình KHÔNG nháy; thấy nháy → về ngay 1/100 s (đúng nhịp đèn 50 Hz).
    private func aeStep() {
        guard !aeLocked, let dev = device else { return }
        updateHighlightBias()
        if lighting == .auto {
            // iPhone tự chỉnh: chỉ đặt bù sáng (chống cháy), phần còn lại để iPhone lo
            let b = max(min(evBias, dev.maxExposureTargetBias), dev.minExposureTargetBias)
            if abs(dev.exposureTargetBias - b) > 0.05, (try? dev.lockForConfiguration()) != nil {
                dev.setExposureTargetBias(b, completionHandler: nil)
                dev.unlockForConfiguration()
            }
            return
        }
        guard dev.exposureMode == .custom else { return }
        let now = Date()
        let off = dev.exposureTargetOffset   // EV: dương = sáng quá, âm = tối quá
        let minISO = dev.activeFormat.minISO, maxISO = dev.activeFormat.maxISO
        // Trần ISO trước khi phải chậm màn trập (iPhone vẫn đẹp tới khoảng ISO 1600)
        let isoCeil = min(maxISO * 0.6, 1600)
        var iso = dev.iso
        // Nhắm tới mức sáng chuẩn + bù chống cháy (evBias ≤ 0): chỉ đổi ISO, màn trập giữ nguyên
        let err = off - evBias
        let adjust = off.isFinite && abs(err) > 0.12
        if adjust { iso *= powf(2, -err * 0.7) }
        let oldD = CMTimeGetSeconds(dev.exposureDuration)
        var d = oldD

        if fastIdx >= 0 {
            if lighting == .smart && flicker.flickering {
                // Đèn nháy → về chế độ chống nháy, chờ lâu hơn mới thử lại
                fastIdx = -1
                probeStarted = nil
                probeBlockedUntil = now.addingTimeInterval(probeBackoff)
                probeBackoff = min(probeBackoff * 2, 7200)
                flicker.setMode(.reference)
                d = CMTimeGetSeconds(flickerFreeDuration(dev, cycles: 1))
            } else {
                if let ps = probeStarted, now.timeIntervalSince(ps) > 3 {
                    probeStarted = nil        // thử thành công: không nháy
                    probeBackoff = 600
                }
                if iso > isoCeil {
                    if fastIdx < Self.ladder.count - 1 {
                        fastIdx += 1
                    } else if lighting == .smart {
                        // Tối quá cho màn trập nhanh → về 1/100 s (không nháy)
                        fastIdx = -1
                        flicker.setMode(.reference)
                    }
                } else if fastIdx > 0 && iso * Float(Self.ladder[fastIdx] / Self.ladder[fastIdx - 1]) < isoCeil * 0.6 {
                    fastIdx -= 1             // đủ sáng → màn trập nhanh hơn
                }
                d = fastIdx >= 0 ? Self.ladder[fastIdx] : CMTimeGetSeconds(flickerFreeDuration(dev, cycles: 1))
            }
        } else {
            var cycles = flickerCycles
            if iso > maxISO {
                cycles += 1           // tối quá: phơi lâu hơn 1 chu kỳ (vẫn không nháy)
            } else if iso < minISO * 1.5 && cycles > 1 {
                cycles -= 1           // sáng lại: quay về phơi ngắn cho bóng đỡ nhoè
            }
            d = CMTimeGetSeconds(flickerFreeDuration(dev, cycles: cycles))
            // Thông minh: đủ sáng cho 1/500 s mà ISO vẫn thấp → thử màn trập nhanh (nắng / LED không nháy)
            if lighting == .smart && cycles == 1 && now >= probeBlockedUntil && flicker.hasReference {
                let base = d
                let isoAt = { (sh: Double) -> Float in iso * Float(base / sh) }
                if isoAt(Self.ladder[1]) <= isoCeil * 0.7 {
                    if brightSince == nil { brightSince = now }
                    if let b = brightSince, now.timeIntervalSince(b) > 3 {
                        brightSince = nil
                        fastIdx = Self.ladder.firstIndex { isoAt($0) <= isoCeil * 0.7 } ?? (Self.ladder.count - 1)
                        probeStarted = now
                        flicker.setMode(.watch, probeSeconds: 3)
                        d = Self.ladder[fastIdx]
                    }
                } else {
                    brightSince = nil
                }
            }
        }

        let changed = abs(d - oldD) > 1e-5
        guard adjust || changed else { return }
        iso *= Float(oldD / max(d, 1e-5))
        iso = clampISO(dev, iso)
        guard (try? dev.lockForConfiguration()) != nil else { return }
        dev.setExposureModeCustom(duration: clampDuration(dev, CMTime(seconds: d, preferredTimescale: 1_000_000)),
                                  iso: iso, completionHandler: nil)
        dev.unlockForConfiguration()
        if changed {
            flicker.exposureChanged()
            shutterLabel = Self.label(d)
        }
    }

    private static func label(_ d: Double) -> String {
        guard d > 0 else { return "—" }
        return "1/" + String(Int((1 / d).rounded())) + " s"
    }

    /// Hướng hình theo hướng cầm máy (ngang trái / ngang phải).
    func setOrientation(_ o: AVCaptureVideoOrientation) {
        sessionQueue.async {
            guard o != self.orientation else { return }
            self.orientation = o
            self.applyConnection()
        }
    }

    func setFlipped(_ f: Bool) {
        sessionQueue.async {
            guard f != self.flipped else { return }
            self.flipped = f
            self.applyConnection()
        }
    }

    private func applyConnection() {
        guard let c = videoOut.connection(with: .video) else { return }
        var o = orientation
        if flipped {
            switch o {
            case .landscapeLeft: o = .landscapeRight
            case .landscapeRight: o = .landscapeLeft
            case .portrait: o = .portraitUpsideDown
            case .portraitUpsideDown: o = .portrait
            @unknown default: break
            }
        }
        if c.isVideoOrientationSupported { c.videoOrientation = o }
        if c.isVideoStabilizationSupported { c.preferredVideoStabilizationMode = .off }
    }

    // MARK: - Nét / sáng / zoom

    /// Khoá nét, sáng và cân bằng trắng (khi đã ngắm đúng vạch sân).
    func setLocked(_ locked: Bool) {
        sessionQueue.async {
            guard let dev = self.device, (try? dev.lockForConfiguration()) != nil else { return }
            self.aeLocked = locked
            if locked {
                if dev.isFocusModeSupported(.locked) { dev.focusMode = .locked }
                if dev.isWhiteBalanceModeSupported(.locked) { dev.whiteBalanceMode = .locked }
                if self.lighting != .auto && dev.exposureMode == .custom {
                    self.stopAeLoop()   // giữ nguyên màn trập + ISO hiện tại
                } else if dev.isExposureModeSupported(.locked) {
                    dev.exposureMode = .locked
                }
            } else {
                if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
                if dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { dev.whiteBalanceMode = .continuousAutoWhiteBalance }
                self.applyLighting(dev)
            }
            dev.unlockForConfiguration()
        }
    }

    /// Lấy nét theo điểm chạm trên HÌNH ĐÃ GỬI ĐI (0…1, góc trên trái) — dùng khi tablet chạm vào hình.
    func focus(atFrameX u: CGFloat, y v: CGFloat) {
        sessionQueue.async {
            let left = (self.orientation == .landscapeLeft) != self.flipped
            let p = left ? CGPoint(x: 1 - u, y: 1 - v) : CGPoint(x: u, y: v)
            self.applyFocus(p, oneShot: true)
        }
    }

    /// Lấy nét + đo sáng tại điểm chạm (toạ độ camera 0…1) — giống camera iPhone:
    /// lấy nét 1 lần đúng chỗ chạm và giữ nguyên; khi khung cảnh đổi nhiều thì tự quay về lấy nét liên tục.
    func focus(at p: CGPoint) {
        sessionQueue.async { self.applyFocus(p, oneShot: true) }
    }

    /// Chạm và giữ: lấy nét + đo sáng tại điểm đó rồi KHOÁ (AE/AF lock). [done] chạy trên main khi đã khoá.
    func focusAndLock(at p: CGPoint, done: @escaping () -> Void) {
        sessionQueue.async {
            self.applyFocus(p, oneShot: true)
            self.waitFocusThenLock(tries: 0, done: done)
        }
    }

    /// Như focusAndLock nhưng toạ độ theo HÌNH ĐÃ GỬI ĐI (tablet chạm và giữ).
    func focusAndLock(atFrameX u: CGFloat, y v: CGFloat, done: @escaping () -> Void) {
        sessionQueue.async {
            let left = (self.orientation == .landscapeLeft) != self.flipped
            let p = left ? CGPoint(x: 1 - u, y: 1 - v) : CGPoint(x: u, y: v)
            self.applyFocus(p, oneShot: true)
            self.waitFocusThenLock(tries: 0, done: done)
        }
    }

    private func waitFocusThenLock(tries: Int, done: @escaping () -> Void) {
        if let dev = device, dev.isAdjustingFocus || dev.isAdjustingExposure, tries < 15 {
            sessionQueue.asyncAfter(deadline: .now() + 0.1) { self.waitFocusThenLock(tries: tries + 1, done: done) }
            return
        }
        setLocked(true)
        DispatchQueue.main.async(execute: done)
    }

    private var subjectObserver: NSObjectProtocol?

    /// Khung cảnh đổi nhiều (máy bị xê dịch) → bỏ điểm chạm, quay lại lấy nét liên tục ở giữa.
    private func watchSubjectArea(_ dev: AVCaptureDevice) {
        guard subjectObserver == nil else { return }
        subjectObserver = NotificationCenter.default.addObserver(
            forName: .AVCaptureDeviceSubjectAreaDidChange, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.sessionQueue.async {
                guard !self.aeLocked, let d = self.device, (try? d.lockForConfiguration()) != nil else { return }
                let c = CGPoint(x: 0.5, y: 0.5)
                if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = c }
                if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
                if d.isExposurePointOfInterestSupported { d.exposurePointOfInterest = c }
                d.isSubjectAreaChangeMonitoringEnabled = false
                d.unlockForConfiguration()
            }
        }
    }

    private func applyFocus(_ p: CGPoint, oneShot: Bool = false) {
        do {
            guard let dev = self.device, (try? dev.lockForConfiguration()) != nil else { return }
            if dev.isFocusPointOfInterestSupported {
                dev.focusPointOfInterest = p
                if oneShot, dev.isFocusModeSupported(.autoFocus) {
                    dev.focusMode = .autoFocus
                    watchSubjectArea(dev)
                    dev.isSubjectAreaChangeMonitoringEnabled = true
                } else if dev.isFocusModeSupported(.continuousAutoFocus) {
                    dev.focusMode = .continuousAutoFocus
                }
            }
            if dev.isExposurePointOfInterestSupported {
                dev.exposurePointOfInterest = p
                // Ưu tiên màn trập: giữ nguyên màn trập, chỉ đổi điểm đo sáng (vòng ISO tự theo điểm mới)
                if self.lighting == .auto, dev.isExposureModeSupported(.continuousAutoExposure) {
                    dev.exposureMode = .continuousAutoExposure
                }
            }
            dev.unlockForConfiguration()
        }
    }

    /// Mức zoom số tối đa của ống kính hiện tại (giới hạn 6×).
    var maxZoom: CGFloat {
        guard let dev = device else { return 1 }
        return min(dev.activeFormat.videoMaxZoomFactor, 6)
    }

    /// Zoom số (phóng khung hình gửi đi). Trả về mức zoom thực tế qua [done].
    func zoom(to factor: CGFloat, done: ((CGFloat) -> Void)? = nil) {
        sessionQueue.async {
            guard let dev = self.device, (try? dev.lockForConfiguration()) != nil else { return }
            let maxZ = min(dev.activeFormat.videoMaxZoomFactor, 6)
            let z = max(1, min(factor, maxZ))
            dev.videoZoomFactor = z
            dev.unlockForConfiguration()
            DispatchQueue.main.async { done?(z) }
        }
    }

    // MARK: - Dữ liệu

    /// Đổi giờ của khung hình / tiếng sang đồng hồ chính của iPhone (CACurrentMediaTime — giờ trả cho tablet ở /vision).
    /// Khi có mic, phiên quay đóng giờ theo đồng hồ của mạch tiếng, trôi vài ms mỗi phút so với đồng hồ chính
    /// (đo 15/12: ~3 ms/phút) → tablet canh các camera lệch dần. Hình và tiếng cùng đổi nên vẫn khớp nhau.
    func hostTime(_ t: CMTime) -> CMTime {
        let clock: CMClock?
        if #available(iOS 15.4, *) { clock = session.synchronizationClock } else { clock = session.masterClock }
        guard let clock, t.isValid else { return t }
        let h = CMSyncConvertTime(t, from: clock, to: CMClockGetHostTimeClock())
        return h.isNumeric ? h : t
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === videoOut {
            // Đo nháy trước khi chèn giờ vào hình
            if let pb = CMSampleBufferGetImageBuffer(sampleBuffer) {
                if flicker.active { flicker.feed(pb) }
                highlight.feed(pb)
                vision.feed(pb)
            }
            onVideo?(sampleBuffer)
        } else {
            onAudio?(sampleBuffer)
        }
    }
}
