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
            applyShutter(dev, fast: s.fastShutter)
            dev.videoZoomFactor = 1
            dev.unlockForConfiguration()
        } catch {
            err = "Không chỉnh được camera: \(error.localizedDescription)"
        }
        if fps < s.fps && err == nil { err = "Ống kính này chỉ quay tối đa \(fps) khung/giây ở \(s.resolution.label)" }
        let d = CMVideoFormatDescriptionGetDimensions(dev.activeFormat.formatDescription)
        return Applied(error: err, fps: fps, width: Int(d.width), height: Int(d.height))
    }

    /// Màn trập nhanh: giới hạn thời gian phơi sáng 1/500 s, ISO tự bù — bóng bay nhanh không bị nhoè.
    private func applyShutter(_ dev: AVCaptureDevice, fast: Bool) {
        if fast {
            let want = CMTime(value: 1, timescale: 500)
            let minD = dev.activeFormat.minExposureDuration
            let maxD = dev.activeFormat.maxExposureDuration
            var v = want
            if CMTimeCompare(v, minD) < 0 { v = minD }
            if CMTimeCompare(v, maxD) > 0 { v = maxD }
            dev.activeMaxExposureDuration = v
        } else {
            dev.activeMaxExposureDuration = .invalid
        }
    }

    func setFastShutter(_ fast: Bool) {
        sessionQueue.async {
            guard let dev = self.device, (try? dev.lockForConfiguration()) != nil else { return }
            if dev.exposureMode != .locked { dev.exposureMode = .continuousAutoExposure }
            self.applyShutter(dev, fast: fast)
            dev.unlockForConfiguration()
        }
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
            if locked {
                if dev.isFocusModeSupported(.locked) { dev.focusMode = .locked }
                if dev.isExposureModeSupported(.locked) { dev.exposureMode = .locked }
                if dev.isWhiteBalanceModeSupported(.locked) { dev.whiteBalanceMode = .locked }
            } else {
                if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
                if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
                if dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { dev.whiteBalanceMode = .continuousAutoWhiteBalance }
            }
            dev.unlockForConfiguration()
        }
    }

    /// Lấy nét + đo sáng tại điểm chạm (toạ độ camera 0…1).
    func focus(at p: CGPoint) {
        sessionQueue.async {
            guard let dev = self.device, (try? dev.lockForConfiguration()) != nil else { return }
            if dev.isFocusPointOfInterestSupported {
                dev.focusPointOfInterest = p
                if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
            }
            if dev.isExposurePointOfInterestSupported {
                dev.exposurePointOfInterest = p
                if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
            }
            dev.unlockForConfiguration()
        }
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
