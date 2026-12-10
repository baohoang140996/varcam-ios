import AVFoundation
#if !VARCAM_LITE
import Combine
#endif
import UIKit

/// Nối camera → bộ mã hoá → máy chủ RTSP, và giữ trạng thái cho giao diện.
final class AppModel: ObservableObject {
    @Published private(set) var settings: StreamSettings
    @Published var watchers: [String] = []
    @Published var listening = false
    @Published var serverError: String?
    @Published var cameraError: String?
    @Published var permissionDenied = false
    @Published var fps = 0
    @Published var mbps: Double = 0
    @Published var ips: [String] = []
    @Published var thermal = ProcessInfo.processInfo.thermalState
    @Published var battery: Float = -1
    @Published var charging = false
    @Published var locked = false
    /// Màn hình tối (đỡ nóng, đỡ tốn pin): ngừng vẽ hình xem trước + hạ độ sáng. Hình gửi tablet không đổi.
    @Published var dimmed = false {
        didSet {
            guard dimmed != oldValue else { return }
            frames.previewOff = dimmed
            if dimmed {
                savedBrightness = UIScreen.main.brightness
                UIScreen.main.brightness = 0.02
            } else {
                if let b = savedBrightness { UIScreen.main.brightness = b }
                savedBrightness = nil
                poke()
            }
        }
    }
    private var savedBrightness: CGFloat?
    /// Lần cuối người dùng chạm màn hình iPhone (để tự tắt màn hình khi để yên).
    private var lastTouch = Date()
    /// Tự tắt màn hình sau chừng này giây không chạm, khi đang phát cho tablet.
    static let autoDimSeconds: TimeInterval = 90

    /// Có chạm màn hình → tính lại giờ tự tắt màn hình.
    func poke() { lastTouch = Date() }
    /// AppModel đang chạy (để cửa sổ bản Lite báo có chạm).
    static weak var current: AppModel?

    /// Giảm tải tạm thời vì máy nóng: trần khung/giây (nil = không giới hạn). Không lưu vào cài đặt.
    private(set) var thermalCap: Int?
    private var coolSince: Date?
    @Published var zoom: CGFloat = 1
    @Published var activeFps = 0
    @Published var activeSize = ""
    @Published var hasAudio = false
    let lenses: [Lens]

    let camera = CameraEngine()
    private let encoder = H264Encoder()
    private let aac = AACEncoder()
    private let frames = FrameProcessor()
    let server = RTSPServer()
    private let control = ControlServer()
    private var timer: Timer?
    private var started = false

    init() {
        settings = StreamSettings.load()
        lenses = CameraEngine.availableLenses()
        if !lenses.contains(settings.lens) { settings.lens = .wide }
        settings = Self.fitCaps(settings)
        // Tên mặc định riêng cho từng máy, để 2 iPhone cùng mở VAR Cam không trùng tên trên tablet
        if settings.name == "VAR Cam iPhone", let id = UIDevice.current.identifierForVendor?.uuidString {
            settings.name = "VAR Cam " + String(id.prefix(4))
        }

        let enc = encoder
        let aac = aac
        aac.gain = settings.mic == .court ? 2 : 1
        let srv = server
        camera.setFlipped(settings.rotated)
        let proc = frames
        proc.showClock = settings.showClock
        // Chèn giờ → hiện lên màn hình iPhone → mã hoá gửi tablet (cùng 1 khung)
        camera.onVideo = { sb in
            proc.process(sb)
            enc.encode(sb)
        }
        // Tắt tiếng = gỡ mic khỏi phiên quay, nên ở đây không cần kiểm tra lại
        camera.onAudio = { sb in aac.append(sb) }
        encoder.onFormat = { v in srv.setVideo(v) }
        encoder.onFrame = { f in srv.pushVideo(nals: f.nals, ts90k: f.ts90k, key: f.key) }
        server.onNeedKeyframe = { enc.requestKeyframe() }
        aac.onFormat = { [weak self] a in
            srv.setAudio(a)
            DispatchQueue.main.async { self?.hasAudio = true }
        }
        aac.onPacket = { bytes, ts in srv.pushAudio(bytes, ts: ts) }
        // Không dùng mã PIN: tablet trong cùng mạng Wi-Fi điều khiển thẳng (theo yêu cầu người dùng)
        control.pinProvider = { "" }
        control.handler = { [weak self] m, p, body in
            self?.handleControl(method: m, path: p, body: body) ?? (503, [:])
        }
        server.onStatus = { [weak self] st in
            guard let self else { return }
            self.watchers = st.watchers
            self.listening = st.listening
            self.serverError = st.error
        }
        AppModel.current = self
    }

    // MARK: - Vòng đời

    func start() {
        guard !started else {
            // Quay lại từ nền: dựng lại bộ mã hoá và máy chủ cho chắc (iOS đã ngắt cả hai khi app chạy nền)
            if !permissionDenied {
                encoder.invalidate()
                camera.start()
                server.start(name: settings.name)
                control.start()
            }
            return
        }
        started = true
        UIApplication.shared.isIdleTimerDisabled = true
        UIDevice.current.isBatteryMonitoringEnabled = true
        NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.thermal = ProcessInfo.processInfo.thermalState
        }
        // Camera bị ngắt (cuộc gọi, lỗi phần cứng…) → tự chạy lại
        for name in [Notification.Name.AVCaptureSessionRuntimeError, .AVCaptureSessionInterruptionEnded] {
            NotificationCenter.default.addObserver(forName: name, object: camera.session, queue: .main) { [weak self] _ in
                self?.camera.start()
            }
        }
        requestAccess { [weak self] ok in
            guard let self else { return }
            guard ok else {
                self.permissionDenied = true
                return
            }
            self.applyAll()
            self.server.start(name: self.settings.name)
            self.control.start()
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        tick()
    }

    /// App chạy nền: dừng camera, bộ mã hoá và máy chủ (tablet sẽ tự kết nối lại khi app mở lại).
    func pause() {
        if dimmed { dimmed = false }   // trả lại độ sáng màn hình khi rời app
        camera.stop()
        encoder.invalidate()
        server.stop()
        control.stop()
    }

    private func requestAccess(_ done: @escaping (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .video) { video in
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                DispatchQueue.main.async { done(video) }
            }
        }
    }

    /// Lúc áp dụng cấu hình gần nhất / số giây liên tiếp chạy không nổi.
    private var appliedAt = Date()
    private var weakTicks = 0
    private var notice: String?

    private func tick() {
        fps = encoder.takeFrameCount()
        // Máy không chạy nổi 4K / 120 khung (hình gần như đứng) → tự hạ về 1080p 60 để không treo
        let heavy = settings.resolution == .p2160 || settings.fps >= 120
        if heavy && started && !permissionDenied && Date().timeIntervalSince(appliedAt) > 5 {
            let target = activeFps > 0 ? activeFps : settings.fps
            weakTicks = fps < max(8, target / 2) ? weakTicks + 1 : 0
            if weakTicks >= 4 {
                weakTicks = 0
                let from = "\(settings.resolution.label) \(settings.fps) khung/giây"
                notice = "iPhone này không chạy ổn định \(from) — đã tự hạ về 1080p 60"
                update { s in
                    if s.resolution == .p2160 { s.resolution = .p1080 }
                    s.fps = min(s.fps, 60)
                }
            }
        } else { weakTicks = 0 }
        server.takeSentBytes { [weak self] b in self?.mbps = Double(b) * 8 / 1_000_000 }
        ips = NetInfo.localIPv4()
        let dev = UIDevice.current
        battery = dev.batteryLevel
        charging = dev.batteryState == .charging || dev.batteryState == .full
        thermal = ProcessInfo.processInfo.thermalState
        thermalStep()
        // Đang phát cho tablet mà để yên → tự tắt màn hình (hình xem trước + đèn màn hình là nguồn nóng lớn)
        if !dimmed && !watchers.isEmpty && Date().timeIntervalSince(lastTouch) > Self.autoDimSeconds {
            dimmed = true
        }
    }

    /**
     Máy nóng → hạ khung/giây tạm thời (iOS sẽ tự giảm hình / tắt camera nếu để quá nóng):
      - nóng (serious): 120 → 60 khung/giây;
      - quá nóng (critical): → 30 khung/giây.
     Mát lại (bình thường / hơi ấm) liên tục 2 phút → trả về đúng cài đặt. Giữ zoom và khoá sáng.
     */
    private func thermalStep() {
        guard started, !permissionDenied else { return }
        // Nóng mà màn hình đang sáng → tắt màn hình trước (đỡ nóng nhiều mà hình gửi đi không đổi)
        // (chỉ khi để yên ≥ 15 giây, để người dùng vẫn mở màn hình ra chỉnh được)
        if (thermal == .serious || thermal == .critical) && !dimmed && !watchers.isEmpty
            && Date().timeIntervalSince(lastTouch) > 15 { dimmed = true }
        var want = thermalCap
        switch thermal {
        case .critical:
            want = min(thermalCap ?? Int.max, 30)
            coolSince = nil
        case .serious:
            if settings.fps > 60 { want = min(thermalCap ?? Int.max, 60) }
            coolSince = nil
        default:
            if thermalCap != nil {
                if coolSince == nil { coolSince = Date() }
                if let c = coolSince, Date().timeIntervalSince(c) >= 120 { want = nil; coolSince = nil }
            }
        }
        if want != nil && want! >= settings.fps { want = nil }
        guard want != thermalCap else { return }
        thermalCap = want
        notice = want.map { "iPhone nóng — tạm hạ còn \($0) khung/giây, mát lại sẽ tự trả về \(settings.fps)" }
            ?? "iPhone đã mát — trả lại \(settings.fps) khung/giây"
        let z = zoom, l = locked
        applyAll()
        // Giữ khung hình người dùng đã chỉnh
        if z > 1.01 { setZoom(z) }
        if l { toggleLock() }
    }

    // MARK: - Cấu hình

    func update(_ change: (inout StreamSettings) -> Void) {
        poke()
        let old = settings
        var s = settings
        change(&s)
        s = Self.fitCaps(s)
        // Mới chuyển sang Chỉnh tay → bắt đầu từ màn trập + ISO máy đang dùng để hình không bị nhảy sáng
        if s.light == .manual && old.light != .manual && s.manualShutter == old.manualShutter && s.manualISO == old.manualISO {
            let cur = camera.currentShutterDenom
            if cur > 0 { s.manualShutter = nearest(shutterSteps, cur) }
            if camera.currentISO > 0 { s.manualISO = nearest(isoSteps, camera.currentISO) }
        }
        guard s != old else { return }
        settings = s
        s.save()
        if s.name != old.name { server.rename(s.name) }
        frames.showClock = s.showClock
        if s.rotated != old.rotated { camera.setFlipped(s.rotated) }
        aac.gain = s.mic == .court ? 2 : 1
        if s.resolution != old.resolution || s.fps != old.fps || s.lens != old.lens || s.audio != old.audio || s.mic != old.mic {
            applyAll()
        } else {
            if s.bitrateMbps != old.bitrateMbps { encoder.configure(fps: activeFps > 0 ? activeFps : s.fps, bitrateMbps: s.bitrateMbps) }
            if s.shutterDenom != old.shutterDenom || s.isoValue != old.isoValue {
                camera.setManual(shutterDenom: s.shutterDenom, iso: s.isoValue)
            }
            if s.light != old.light { camera.setLighting(s.light) }
        }
    }

    private func applyAll() {
        var s = settings
        if let c = thermalCap { s.fps = min(s.fps, c) }
        locked = false
        zoom = 1
        if !s.audio {
            server.setAudio(nil)
            hasAudio = false
        }
        aac.reset()
        appliedAt = Date()
        weakTicks = 0
        frames.highFps = s.fps > 60
        camera.apply(s) { [weak self] r in
            guard let self else { return }
            self.appliedAt = Date()
            self.cameraError = r.error ?? self.notice
            self.notice = nil
            self.activeFps = r.fps
            self.activeSize = r.width > 0 ? "\(r.width)×\(r.height)" : ""
            self.encoder.configure(fps: r.fps > 0 ? r.fps : s.fps, bitrateMbps: s.bitrateMbps)
            self.frames.captureFps = r.fps > 0 ? r.fps : s.fps
        }
    }

    func attachPreview(_ layer: AVSampleBufferDisplayLayer) {
        frames.setPreview(layer)
    }

    func toggleRotate() {
        update { $0.rotate180 = !$0.rotated }
    }

    func toggleLock() {
        locked.toggle()
        camera.setLocked(locked)
    }

    func focus(at p: CGPoint) {
        if locked {
            locked = false
            camera.setLocked(false)
        }
        camera.focus(at: p)
    }

    /// Chạm và giữ trên màn hình: lấy nét + sáng tại điểm đó rồi khoá (như "KHOÁ AE/AF" của camera iPhone).
    func focusAndLock(at p: CGPoint) {
        camera.focusAndLock(at: p) { [weak self] in self?.locked = true }
    }

    var pin: String { settings.controlPin ?? "" }

    // MARK: - Chỉnh tay (màn trập / ISO)

    /// Các mức màn trập (mẫu số 1/x s) ống kính + fps hiện tại dùng được.
    var shutterSteps: [Int] {
        let r = camera.exposureRange
        guard r.fastestDenom > 0 else { return StreamSettings.shutterSteps }
        let v = StreamSettings.shutterSteps.filter { $0 >= r.slowestDenom && $0 <= r.fastestDenom }
        return v.isEmpty ? StreamSettings.shutterSteps : v
    }

    /// Các mức ISO máy này dùng được.
    var isoSteps: [Int] {
        let r = camera.exposureRange
        guard r.maxISO > 0 else { return StreamSettings.isoSteps }
        var v = StreamSettings.isoSteps.filter { $0 >= r.minISO && $0 <= r.maxISO }
        if v.first.map({ $0 > r.minISO }) ?? true { v.insert(r.minISO, at: 0) }
        if v.last.map({ $0 < r.maxISO }) ?? true { v.append(r.maxISO) }
        return v
    }

    private func nearest(_ list: [Int], _ x: Int) -> Int {
        list.min { abs(log(Double($0) / Double(x))) < abs(log(Double($1) / Double(x))) } ?? x
    }

    /// Bước màn trập / ISO lên (+1) hoặc xuống (-1) một nấc.
    func stepShutter(_ dir: Int) {
        let l = shutterSteps
        let i = l.firstIndex(of: nearest(l, settings.shutterDenom)) ?? 0
        let n = l[min(max(i + dir, 0), l.count - 1)]
        update { $0.manualShutter = n; $0.lighting = .manual }
    }

    func stepISO(_ dir: Int) {
        let l = isoSteps
        let i = l.firstIndex(of: nearest(l, settings.isoValue)) ?? 0
        let n = l[min(max(i + dir, 0), l.count - 1)]
        update { $0.manualISO = n; $0.lighting = .manual }
    }

    // MARK: - Điều khiển từ tablet

    func handleControl(method: String, path: String, body: [String: Any]) -> (Int, [String: Any]) {
        switch (method, path) {
        case ("GET", "/status"):
            return (200, statusJSON())
        case ("POST", "/settings"):
            applyRemote(body)
            return (200, statusJSON())
        case ("POST", "/action"):
            runAction(body)
            return (200, statusJSON())
        default:
            return (404, ["error": "not found"])
        }
    }

    /// Khả năng của ống kính đang chọn (để chỉ hiện lựa chọn máy quay được).
    var caps: [Resolution: [Int]] { Self.capsCache(settings.lens) }
    private static var capsStore: [Lens: [Resolution: [Int]]] = [:]
    static func capsCache(_ l: Lens) -> [Resolution: [Int]] {
        if let c = capsStore[l] { return c }
        let c = CameraEngine.capabilities(l)
        capsStore[l] = c
        return c
    }

    /// Đưa độ phân giải / khung giây về mức máy quay được (gần nhất, không vượt quá mức đã chọn nếu có thể).
    static func fitCaps(_ s: StreamSettings) -> StreamSettings {
        var s = s
        let c = capsCache(s.lens)
        guard !c.isEmpty else { return s }
        if c[s.resolution] == nil {
            let order = Resolution.allCases
            let i = order.firstIndex(of: s.resolution) ?? 0
            s.resolution = order[..<i].reversed().first { c[$0] != nil } ?? order.first { c[$0] != nil } ?? s.resolution
        }
        let fpsList = c[s.resolution] ?? [30]
        if !fpsList.contains(s.fps) { s.fps = fpsList.filter { $0 <= s.fps }.max() ?? fpsList.min() ?? 30 }
        return s
    }

    /// Ngày bản app (hiện trên màn hình + gửi tablet để biết iPhone có đang chạy bản mới).
    #if VARCAM_LITE
    static let build = "2026-12-10 Lite"
    #else
    static let build = "2026-12-10"
    #endif

    private func num(_ v: Any?) -> Double? {
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s) }
        return nil
    }

    private func applyRemote(_ b: [String: Any]) {
        update { s in
            if let r = b["resolution"] as? String, let v = Resolution(rawValue: r) { s.resolution = v }
            if let f = num(b["fps"]).map({ Int($0) }), [30, 60, 120].contains(f) { s.fps = f }
            if let m = num(b["bitrateMbps"]).map({ Int($0) }), (2...50).contains(m) { s.bitrateMbps = m }
            if let l = b["lens"] as? String, let v = Lens(rawValue: l), lenses.contains(v) { s.lens = v }
            if let a = b["audio"] as? Bool { s.audio = a }
            if let m = b["micMode"] as? String, let v = MicMode(rawValue: m) { s.micMode = v }
            if let l = b["lighting"] as? String, let v = Lighting(rawValue: l) { s.lighting = v }
            if let x = num(b["manualShutter"]).map({ Int($0) }), (1...16000).contains(x) { s.manualShutter = x }
            if let x = num(b["manualISO"]).map({ Int($0) }), (1...25600).contains(x) { s.manualISO = x }
            if let c = b["clock"] as? Bool { s.clock = c }
            if let r = b["rotate180"] as? Bool { s.rotate180 = r }
            if let g = b["grid"] as? Bool { s.grid = g }
        }
    }

    private func runAction(_ b: [String: Any]) {
        switch b["action"] as? String {
        case "focus":
            guard let x = num(b["x"]), let y = num(b["y"]) else { return }
            if locked {
                locked = false
                camera.setLocked(false)
            }
            camera.focus(atFrameX: CGFloat(min(max(x, 0), 1)), y: CGFloat(min(max(y, 0), 1)))
        case "focusLock":
            // Tablet chạm và giữ vào hình: lấy nét + sáng tại điểm đó rồi khoá AE/AF
            guard let x = num(b["x"]), let y = num(b["y"]) else { return }
            if locked {
                locked = false
                camera.setLocked(false)
            }
            camera.focusAndLock(atFrameX: CGFloat(min(max(x, 0), 1)), y: CGFloat(min(max(y, 0), 1))) { [weak self] in
                self?.locked = true
            }
        case "lock":
            let v = (b["value"] as? Bool) ?? !locked
            if v != locked { toggleLock() }
        case "zoom":
            if let z = num(b["value"]) { setZoom(CGFloat(z)) }
        case "dim":
            dimmed = (b["value"] as? Bool) ?? !dimmed
        default:
            break
        }
    }

    private func statusJSON() -> [String: Any] {
        let s = settings
        let thermalText: String
        switch thermal {
        case .serious: thermalText = "serious"
        case .critical: thermalText = "critical"
        case .fair: thermalText = "fair"
        default: thermalText = "nominal"
        }
        return [
            "name": s.name,
            "resolution": s.resolution.rawValue,
            "fps": s.fps,
            "bitrateMbps": s.bitrateMbps,
            "lens": s.lens.rawValue,
            "lenses": lenses.map { $0.rawValue },
            "appBuild": AppModel.build,
            "caps": Dictionary(uniqueKeysWithValues: caps.map { ($0.key.rawValue, $0.value) }),
            "lensLabels": lenses.map { $0.label },
            "audio": s.audio,
            "micMode": s.mic.rawValue,
            "lighting": s.light.rawValue,
            "shutter": camera.shutterLabel,
            "iso": camera.currentISO,
            "evBias": Double(camera.highlightBias),
            "manualShutter": s.shutterDenom,
            "manualISO": s.isoValue,
            "shutterSteps": shutterSteps,
            "isoSteps": isoSteps,
            "aperture": camera.exposureRange.aperture,
            "clock": s.showClock,
            "rotate180": s.rotated,
            "grid": s.grid,
            "zoom": Double(zoom),
            "maxZoom": Double(camera.maxZoom),
            "locked": locked,
            "dimmed": dimmed,
            "battery": Double(battery),
            "charging": charging,
            "thermal": thermalText,
            "thermalCapFps": thermalCap ?? 0,
            "fpsNow": fps,
            "mbpsNow": mbps,
            "activeSize": activeSize,
            "activeFps": activeFps,
            "watchers": watchers.count,
            "cameraError": cameraError ?? "",
        ]
    }

    func setZoom(_ z: CGFloat) {
        camera.zoom(to: z) { [weak self] real in self?.zoom = real }
    }

    var streamURLs: [String] {
        ips.map { "rtsp://\($0):\(RTSPServer.port)\(RTSPServer.path)" }
    }
}

enum NetInfo {
    /// Địa chỉ IPv4 của iPhone trên Wi-Fi (en0) và Điểm truy cập cá nhân (bridge…).
    static func localIPv4() -> [String] {
        var result: [(String, String)] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            let ifa = cur.pointee
            p = ifa.ifa_next
            guard let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: ifa.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            if ip.hasPrefix("169.254.") { continue }
            result.append((name, ip))
        }
        // Wi-Fi trước, rồi điểm truy cập
        return result.sorted { a, b in
            (a.0 == "en0" ? 0 : a.0.hasPrefix("bridge") ? 1 : 2) < (b.0 == "en0" ? 0 : b.0.hasPrefix("bridge") ? 1 : 2)
        }.map { $0.1 }
    }
}

/// Xử lý từng khung trên hàng đợi hình: chèn giờ rồi đưa lên khung xem trước.
final class FrameProcessor {
    private let overlay = TimestampOverlay()
    private let lock = NSLock()
    private weak var preview: AVSampleBufferDisplayLayer?
    private var clockOn = true
    private var previewTick = 0
    /// Đang quay > 60 khung/giây.
    var highFps = false
    /// Số khung/giây đang quay (để hình xem trước chỉ vẽ ~30 khung/giây).
    var captureFps = 30
    /// Màn hình đang tắt: không vẽ hình xem trước (hình gửi đi vẫn đủ).
    var previewOff = false

    var showClock: Bool {
        get { lock.lock(); defer { lock.unlock() }; return clockOn }
        set { lock.lock(); clockOn = newValue; lock.unlock() }
    }

    func setPreview(_ layer: AVSampleBufferDisplayLayer) {
        lock.lock()
        preview = layer
        lock.unlock()
    }

    func process(_ sb: CMSampleBuffer) {
        if showClock, let pb = CMSampleBufferGetImageBuffer(sb) {
            overlay.apply(to: pb)
        }
        lock.lock()
        let layer = preview
        lock.unlock()
        guard let layer else { return }
        // Màn hình iPhone tối đa 60 khung/giây: quay 120 thì chỉ hiện 1/2 khung (đỡ tải, hình gửi đi vẫn đủ 120)
        let fpsNow = CMTimeGetSeconds(CMSampleBufferGetDuration(sb))
        previewTick &+= 1
        if previewOff { return }
        // Hình xem trên iPhone chỉ để căn khung: ~30 khung/giây là đủ (60 → 1/2, 120 → 1/4) — đỡ GPU, đỡ nóng.
        // Hình gửi tablet vẫn đủ mọi khung.
        let rate = fpsNow > 0 ? Int((1 / fpsNow).rounded()) : (highFps ? 120 : captureFps)
        let every = max(1, Int((Double(rate) / 30).rounded()))
        if every > 1 && previewTick % every != 0 { return }
        // Hiện ngay, không theo đồng hồ phát
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true), CFArrayGetCount(arr) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        if layer.status == .failed { layer.flush() }
        layer.enqueue(sb)
    }
}
