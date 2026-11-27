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
    private var outputsAdded = false
    private var orientation: AVCaptureVideoOrientation = .landscapeRight
    /// Xoay hình thêm 180° (iPhone gắn ngược / máy đang khoá xoay màn hình).
    private var flipped = false
    private(set) var device: AVCaptureDevice?

    /// Gọi trên hàng đợi hình / tiếng riêng.
    var onVideo: ((CMSampleBuffer) -> Void)?
    var onAudio: ((CMSampleBuffer) -> Void)?

    static func availableLenses() -> [Lens] {
        Lens.allCases.filter { AVCaptureDevice.default($0.deviceType, for: .video, position: .back) != nil }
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
            return Int(d.width) == w && Int(d.height) == h &&
                CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        }
        func maxFps(_ f: AVCaptureDevice.Format) -> Double {
            f.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 0
        }
        // Ưu tiên định dạng đủ fps, không gộp điểm ảnh (binned) để nét nhất
        let good = sameSize.filter { maxFps($0) >= want - 0.01 }
        let chosen = good.first { !$0.isVideoBinned } ?? good.first ?? sameSize.max { maxFps($0) < maxFps($1) }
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

    private var lighting: Lighting = .mains50
    /// Người dùng đã bấm "Khoá nét & sáng".
    private var aeLocked = false
    private var aeTimer: DispatchSourceTimer?
    /// Số chu kỳ nháy của đèn trong 1 lần phơi sáng (1 → 1/100 s; tối quá thì tăng lên 2, 3…).
    private var flickerCycles = 1
    private static let flickerPeriod = 1.0 / 100.0   // đèn điện 50 Hz nháy 100 lần/giây

    func setLighting(_ l: Lighting) {
        sessionQueue.async {
            self.lighting = l
            guard let dev = self.device, (try? dev.lockForConfiguration()) != nil else { return }
            self.applyLighting(dev)
            dev.unlockForConfiguration()
        }
    }

    private func clampDuration(_ dev: AVCaptureDevice, _ d: CMTime) -> CMTime {
        var v = d
        if CMTimeCompare(v, dev.activeFormat.minExposureDuration) < 0 { v = dev.activeFormat.minExposureDuration }
        if CMTimeCompare(v, dev.activeFormat.maxExposureDuration) > 0 { v = dev.activeFormat.maxExposureDuration }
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
        switch lighting {
        case .auto:
            dev.activeMaxExposureDuration = .invalid
        case .outdoor:
            dev.activeMaxExposureDuration = clampDuration(dev, CMTime(value: 1, timescale: 500))
        case .mains50:
            dev.activeMaxExposureDuration = .invalid
            guard dev.isExposureModeSupported(.custom) else { break }
            let cur = CMTimeGetSeconds(dev.exposureDuration)
            let d = flickerFreeDuration(dev, cycles: 1)
            let iso = clampISO(dev, dev.iso * Float(cur / max(CMTimeGetSeconds(d), 1e-4)))
            dev.setExposureModeCustom(duration: d, iso: iso, completionHandler: nil)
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
    }

    private func stopAeLoop() {
        aeTimer?.cancel()
        aeTimer = nil
    }

    private func aeStep() {
        guard lighting == .mains50, !aeLocked, let dev = device, dev.exposureMode == .custom else { return }
        let off = dev.exposureTargetOffset   // EV: dương = sáng quá, âm = tối quá
        guard off.isFinite, abs(off) > 0.12 else { return }
        let minISO = dev.activeFormat.minISO, maxISO = dev.activeFormat.maxISO
        var iso = dev.iso * powf(2, -off * 0.7)
        var cycles = flickerCycles
        if iso > maxISO {
            cycles += 1           // tối quá: phơi lâu hơn 1 chu kỳ (vẫn không nháy)
        } else if iso < minISO * 1.5 && cycles > 1 {
            cycles -= 1           // sáng lại: quay về phơi ngắn cho bóng đỡ nhoè
        }
        let oldD = CMTimeGetSeconds(dev.exposureDuration)
        let d = flickerFreeDuration(dev, cycles: cycles)
        iso *= Float(oldD / max(CMTimeGetSeconds(d), 1e-4))
        iso = clampISO(dev, iso)
        guard (try? dev.lockForConfiguration()) != nil else { return }
        dev.setExposureModeCustom(duration: d, iso: iso, completionHandler: nil)
        dev.unlockForConfiguration()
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
                if self.lighting == .mains50 && dev.exposureMode == .custom {
                    self.stopAeLoop()   // giữ nguyên màn trập 1/100 s + ISO hiện tại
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
            self.applyFocus(p)
        }
    }

    /// Lấy nét + đo sáng tại điểm chạm (toạ độ camera 0…1).
    func focus(at p: CGPoint) {
        sessionQueue.async { self.applyFocus(p) }
    }

    private func applyFocus(_ p: CGPoint) {
        do {
            guard let dev = self.device, (try? dev.lockForConfiguration()) != nil else { return }
            if dev.isFocusPointOfInterestSupported {
                dev.focusPointOfInterest = p
                if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
            }
            if dev.isExposurePointOfInterestSupported {
                dev.exposurePointOfInterest = p
                // Chế độ đèn sân: giữ màn trập chống nháy, chỉ đổi điểm đo sáng
                if self.lighting != .mains50, dev.isExposureModeSupported(.continuousAutoExposure) {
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

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === videoOut {
            onVideo?(sampleBuffer)
        } else {
            onAudio?(sampleBuffer)
        }
    }
}
