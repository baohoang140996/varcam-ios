import Foundation
import Network

/// Chuyển hình/tiếng đã mã hoá (luồng nào cũng được) sang buổi live trực tiếp đang chạy, nếu có.
/// Nhớ sẵn định dạng tiếng: bộ mã hoá AAC chỉ báo định dạng 1 lần, buổi live mở sau vẫn có tiếng.
final class LiveTap {
    private let lock = NSLock()
    private var session: DirectLiveSession?
    private var audioFormat: (rate: Int, config: [UInt8])?

    func attach(_ s: DirectLiveSession?) {
        lock.lock()
        session = s
        let a = audioFormat
        lock.unlock()
        if let s, let a { s.setAudio(rate: a.rate, config: a.config) }
    }

    func video(nals: [[UInt8]], ts90k: Int64, key: Bool) {
        lock.lock()
        let s = session
        lock.unlock()
        s?.video(nals: nals, ts90k: ts90k, key: key)
    }

    /// nil = tắt tiếng.
    func setAudio(rate: Int, config: [UInt8]?) {
        lock.lock()
        audioFormat = config.map { (rate, $0) }
        let s = session
        lock.unlock()
        if let config { s?.setAudio(rate: rate, config: config) }
    }

    func audio(_ au: [UInt8], ts: Int64) {
        lock.lock()
        let s = session
        lock.unlock()
        s?.audio(au, ts: ts)
    }
}

/// 1 buổi live trực tiếp từ iPhone: nhận khung H.264 + gói AAC đã mã hoá sẵn (cùng bộ mã hoá gửi tablet),
/// đóng gói FLV, gửi RTMP/RTMPS, tự nối lại khi mạng hỏng (port từ LiveSession của bản Mac).
///
/// Mốc giờ: hình [ts90k] (1/90000 s) và tiếng [ts] (đơn vị mẫu) đều theo đồng hồ chính của iPhone (CameraEngine.hostTime),
/// nên đổi cả hai ra mili giây rồi trừ cùng 1 mốc = khung khoá đầu tiên sau khi lên sóng.
final class DirectLiveSession {
    struct Stats: Equatable {
        var state = "Đang nối…"
        var onAir = false
        var sentFps = 0
        var mbps = 0.0
        var reconnects = 0
        var drops = 0
        var seconds = 0
    }

    /// Xin bộ mã hoá làm ngay 1 khung khoá (gọi từ hàng đợi riêng).
    var onNeedKeyframe: (() -> Void)?

    private let target: RTMPTarget
    private let width: Int
    private let height: Int
    private let fps: Int
    private let bitrate: Int
    private let q = DispatchQueue(label: "varcam.live", qos: .userInitiated)
    private let statsLock = NSLock()
    private var shared = Stats()

    // Chỉ dùng trên [q]
    private var conn: NWConnection?
    private var rtmp: RTMPPublisher?
    private var gen = 0
    private var publishing = false
    private var stopped = false
    private var queue = RTMPSendQueue(maxMs: 3_000)
    private var sps: [UInt8] = []
    private var pps: [UInt8] = []
    private var audioRate = 0
    private var audioConfig: [UInt8] = []
    /// Mốc 0 của buổi phát (mili giây theo đồng hồ chính); nil = chờ khung khoá đầu tiên.
    private var baseMs: Int64?
    private var headerSent = false
    private var audioHeaderSent = false
    private var lastVideoTs: UInt32 = 0
    private var inflight = 0
    private var lastSent: Int64 = 0
    private var startedAt: Int64 = 0
    private var fails = 0
    private var sentFrames = 0
    private var sentBytes = 0
    private var ticks = 0
    private var timer: DispatchSourceTimer?

    private static let stallUs: Int64 = 8_000_000

    init(target: RTMPTarget, width: Int, height: Int, fps: Int, bitrateMbps: Int) {
        self.target = target
        self.width = width
        self.height = height
        self.fps = fps
        bitrate = bitrateMbps * 1_000_000
    }

    private static func nowUs() -> Int64 { Int64(DispatchTime.now().uptimeNanoseconds / 1000) }

    var stats: Stats {
        statsLock.lock()
        defer { statsLock.unlock() }
        return shared
    }
    private func setStats(_ f: (inout Stats) -> Void) {
        statsLock.lock()
        f(&shared)
        statsLock.unlock()
    }

    func start() {
        q.async {
            guard !self.stopped, self.timer == nil else { return }
            self.startedAt = Self.nowUs()
            AppLog.log("live", "bắt đầu: \(self.width)×\(self.height) \(self.fps) khung/giây \(self.bitrate / 1_000_000) Mbps")
            self.connect()
            let t = DispatchSource.makeTimerSource(queue: self.q)
            t.schedule(deadline: .now() + 1, repeating: 1)
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            self.timer = t
        }
    }

    func stop() {
        q.async {
            guard !self.stopped else { return }
            self.stopped = true
            self.timer?.cancel()
            self.timer = nil
            self.close()
            self.setStats { $0.state = "Đã dừng"; $0.onAir = false }
            AppLog.log("live", "dừng phát")
        }
    }

    // MARK: - Hình, tiếng

    /// 1 khung H.264: các NAL không có mã bắt đầu (khung khoá có kèm SPS/PPS ở đầu).
    func video(nals: [[UInt8]], ts90k: Int64, key: Bool) {
        q.async { self.encoded(nals, ts90k, key) }
    }

    func setAudio(rate: Int, config: [UInt8]) {
        q.async {
            guard rate > 0, !config.isEmpty else { return }
            let changed = rate != self.audioRate || config != self.audioConfig
            self.audioRate = rate
            self.audioConfig = config
            // Tiếng tới sau khi đã gửi phần đầu → gửi phần đầu của tiếng ngay
            if changed, self.publishing, self.headerSent, let r = self.rtmp {
                self.write(r.audioHeader(config))
                self.audioHeaderSent = true
            }
        }
    }

    /// 1 gói AAC thô, [ts] = thời điểm chụp (đơn vị mẫu, đồng hồ chính).
    func audio(_ au: [UInt8], ts: Int64) {
        q.async {
            guard self.publishing, self.audioHeaderSent, self.audioRate > 0, let r = self.rtmp, let b = self.baseMs else { return }
            let ms = ts * 1000 / Int64(self.audioRate)
            guard ms >= b else { return }
            let t = UInt32(truncatingIfNeeded: ms - b)
            self.push(RTMPSendQueue.Item(bytes: r.audio(au, ts: t), tsMs: t, video: false, key: false))
        }
    }

    private func encoded(_ nals: [[UInt8]], _ ts90k: Int64, _ key: Bool) {
        var avcc = [UInt8]()
        var newSps: [UInt8]?, newPps: [UInt8]?
        for n in nals where !n.isEmpty {
            switch n[0] & 0x1F {
            case 7: newSps = n
            case 8: newPps = n
            case 6, 9: break // SEI / AUD
            default:
                avcc += rtmpBE(n.count, 4)
                avcc += n
            }
        }
        if let s = newSps, let p = newPps, s.count > 3, s != sps || p != pps {
            let had = !sps.isEmpty
            sps = s
            pps = p
            // Bộ tham số đổi giữa buổi (đổi cấu hình camera) → gửi lại phần đầu hình
            if had, publishing, headerSent, let r = rtmp { write(r.videoHeader(sps: s, pps: p)) }
        }
        guard !avcc.isEmpty, publishing, let r = rtmp, !sps.isEmpty else { return }
        let ms = ts90k / 90
        if baseMs == nil {
            guard key else { return }
            baseMs = ms
            lastVideoTs = 0
            write(r.meta(width: width, height: height, fps: fps, bitrate: bitrate, audioRate: audioConfig.isEmpty ? 0 : audioRate))
            write(r.videoHeader(sps: sps, pps: pps))
            if !audioConfig.isEmpty {
                write(r.audioHeader(audioConfig))
                audioHeaderSent = true
            }
            headerSent = true
        }
        guard let b = baseMs else { return }
        // Giờ không được lùi (camera dựng lại có thể làm lệch vài mili giây)
        var t = UInt32(truncatingIfNeeded: max(0, ms - b))
        if t < lastVideoTs { t = lastVideoTs }
        lastVideoTs = t
        push(RTMPSendQueue.Item(bytes: r.video(avcc, key: key, ts: t), tsMs: t, video: true, key: key))
    }

    private func push(_ i: RTMPSendQueue.Item) {
        if queue.push(i) {
            AppLog.log("live", "mạng chậm → bỏ đoạn tồn, phát tiếp từ khung khoá mới")
            setStats { $0.drops += 1 }
            onNeedKeyframe?()
        }
        pump()
    }

    /// Chỉ đưa cho mạng một ít một, phần còn lại nằm trong hàng đợi của mình để còn bỏ được khi nghẽn.
    private func pump() {
        while inflight < 400_000, let i = queue.pop() {
            write(i.bytes)
            if i.video { sentFrames += 1 }
        }
    }

    private func write(_ b: [UInt8]) {
        guard let c = conn else { return }
        let n = b.count
        let g = gen
        if inflight == 0 { lastSent = Self.nowUs() }
        inflight += n
        c.send(content: Data(b), completion: .contentProcessed { [weak self] err in
            guard let self, self.gen == g else { return }
            self.inflight -= n
            if err != nil { self.fail("Mất mạng"); return }
            self.lastSent = Self.nowUs()
            self.sentBytes += n
            self.pump()
        })
    }

    // MARK: - Kết nối

    private func connect() {
        guard !stopped, conn == nil else { return }
        gen += 1
        let g = gen
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 8
        let params = NWParameters(tls: target.tls ? NWProtocolTLS.Options() : nil, tcp: tcp)
        let c = NWConnection(host: NWEndpoint.Host(target.host), port: NWEndpoint.Port(rawValue: target.port) ?? 1935, using: params)
        let r = RTMPPublisher(target)
        conn = c
        rtmp = r
        inflight = 0
        lastSent = Self.nowUs()
        // [target] in ra chỉ có máy chủ + cổng, không có khoá
        AppLog.log("live", "nối tới \(target)")
        setStats { $0.state = "Đang nối máy chủ…" }
        c.stateUpdateHandler = { [weak self] st in
            guard let self, self.gen == g else { return }
            switch st {
            case .ready:
                self.write(r.start())
                self.read(c, g)
            case .failed(let e), .waiting(let e):
                self.fail("Không nối được máy chủ (\(e.localizedDescription))")
            default: break
            }
        }
        c.start(queue: q)
        q.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, self.gen == g, !self.publishing, !self.stopped else { return }
            self.fail("Máy chủ không trả lời")
        }
    }

    private func read(_ c: NWConnection, _ g: Int) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, error in
            guard let self, self.gen == g else { return }
            if let data, !data.isEmpty, let r = self.rtmp {
                do {
                    for a in try r.receive([UInt8](data)) {
                        guard self.gen == g else { return }
                        switch a {
                        case .send(let b): self.write(b)
                        case .publishing:
                            AppLog.log("live", "đã lên sóng")
                            self.publishing = true
                            self.baseMs = nil
                            self.headerSent = false
                            self.audioHeaderSent = false
                            self.queue.reset()
                            self.fails = 0
                            self.onNeedKeyframe?()
                            self.setStats { $0.state = "ĐANG LIVE"; $0.onAir = true }
                        case .failed(let why): self.fail(why)
                        }
                    }
                } catch {
                    self.fail("\(error)")
                }
            }
            guard self.gen == g else { return }
            if done || error != nil { self.fail("Máy chủ ngắt kết nối") } else { self.read(c, g) }
        }
    }

    private func close() {
        gen += 1
        conn?.stateUpdateHandler = nil
        conn?.cancel()
        conn = nil
        rtmp = nil
        publishing = false
        baseMs = nil
        headerSent = false
        audioHeaderSent = false
        queue.reset()
        inflight = 0
    }

    private func fail(_ why: String) {
        guard !stopped else { return }
        let was = publishing
        close()
        fails += 1
        let wait = was ? 0.2 : min(5, Double(fails))
        AppLog.log("live", "⚠ \(why) → nối lại sau \(wait) s")
        setStats {
            $0.state = why + " – đang nối lại…"
            $0.onAir = false
            $0.reconnects += 1
        }
        let g = gen
        q.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, self.gen == g else { return }
            self.connect()
        }
    }

    private func tick() {
        let (f, b) = (sentFrames, sentBytes)
        sentFrames = 0
        sentBytes = 0
        let now = Self.nowUs()
        setStats {
            $0.sentFps = f
            $0.mbps = Double(b) * 8 / 1_000_000
            $0.seconds = Int((now - startedAt) / 1_000_000)
        }
        ticks += 1
        if ticks % 30 == 0 {
            let s = stats
            AppLog.log("live", "\(s.onAir ? "LIVE" : "chưa nối") \(f) khung/giây \(String(format: "%.1f", s.mbps)) Mbps, chờ gửi \(queue.count), "
                + "nối lại \(s.reconnects), bỏ đoạn \(s.drops)")
        }
        // Đã đưa dữ liệu mà 8 giây không đi được byte nào → đường truyền chết dù chưa báo lỗi
        if publishing, inflight > 0, now - lastSent > Self.stallUs { fail("8 giây không gửi được hình") }
    }
}
