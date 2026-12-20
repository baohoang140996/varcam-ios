import Foundation
import Network

#if VARCAM_LITE
// iOS 12: socket BSD thay Network.framework (xem VarCamLite/SocketNet.swift)
typealias PeerListener = SocketListener
typealias PeerConnection = SocketConnection
#else
typealias PeerListener = NWListener
typealias PeerConnection = NWConnection
#endif

/// Máy chủ RTSP nhỏ chạy ngay trên iPhone: tablet (app VAR Pickleball) kết nối vào
/// rtsp://<IP iPhone>:8554/live và nhận hình H.264 + tiếng AAC qua RTP/TCP xen kẽ —
/// giống hệt cách nó đọc camera Imou. Đồng thời quảng bá Bonjour "_varcam._tcp"
/// để tablet tự tìm thấy iPhone.
///
/// Mọi trạng thái chỉ được đụng tới trên [queue].
final class RTSPServer {
    struct Video: Equatable {
        var sps: [UInt8]
        var pps: [UInt8]
        var fps: Int
        var width: Int
        var height: Int
    }

    struct Audio: Equatable {
        var rate: Int
        var config: [UInt8]
    }

    struct Status {
        var listening = false
        var watchers: [String] = []
        var error: String?
    }

    static let port: UInt16 = 8554
    static let path = "/live"
    static let serviceType = "_varcam._tcp"

    /// Hàng đợi gửi tối đa cho 1 tablet. Quá mức này (Wi-Fi nghẽn) thì bỏ khung tới khung khoá kế tiếp
    /// để hình luôn theo thời gian thực thay vì trễ dần.
    private static let maxBacklog = 2_000_000
    /// Kẹt quá lâu → ngắt, tablet sẽ tự kết nối lại.
    private static let dropBacklog = 12_000_000

    let queue = DispatchQueue(label: "rtsp.server", qos: .userInteractive)
    /// Gọi trên main thread.
    var onStatus: ((Status) -> Void)?
    /// Cần khung khoá ngay (tablet mới vào / vừa bỏ khung vì nghẽn). Gọi trên [queue].
    var onNeedKeyframe: (() -> Void)?
    /// Có máy nào đang nối vào không (kể cả chưa bắt đầu xem). Gọi trên [queue].
    var onClients: ((Bool) -> Void)?

    private var listener: PeerListener?
    private var serviceName = ""
    private var clients: [Int: Client] = [:]
    private var nextClientId = 1
    private var video: Video?
    private var audio: Audio?
    /// Mốc thời gian (đơn vị mẫu tiếng) của khung tiếng kế tiếp.
    private var nextAudioTs: Int64?
    private var bytesSent = 0
    private var listening = false
    private var lastError: String?
    private var stopped = true

    // MARK: - Điều khiển

    func start(name: String) {
        queue.async {
            self.stopped = false
            self.serviceName = name
            self.startListener()
        }
    }

    func stop() {
        queue.async {
            self.stopped = true
            self.listener?.cancel()
            self.listener = nil
            self.listening = false
            for c in Array(self.clients.values) { self.close(c) }
            self.publish()
        }
    }

    /// Đổi tên hiện trên tablet (khởi động lại quảng bá Bonjour).
    func rename(_ name: String) {
        queue.async {
            guard name != self.serviceName else { return }
            self.serviceName = name
            if !self.stopped { self.startListener() }
        }
    }

    func setVideo(_ v: Video) {
        queue.async {
            if let old = self.video, old != v {
                // SDP đã gửi cho tablet không còn đúng → ngắt để tablet kết nối lại và nhận SDP mới
                for c in Array(self.clients.values) { self.close(c) }
            }
            self.video = v
        }
    }

    func setAudio(_ a: Audio?) {
        queue.async {
            if self.audio != a {
                if self.audio != nil || a != nil { for c in Array(self.clients.values) where c.described { self.close(c) } }
                self.audio = a
                self.nextAudioTs = nil
            }
        }
    }

    /// Số byte đã gửi từ lần gọi trước (để hiện Mbps).
    func takeSentBytes(_ done: @escaping (Int) -> Void) {
        queue.async {
            let b = self.bytesSent
            self.bytesSent = 0
            DispatchQueue.main.async { done(b) }
        }
    }

    // MARK: - Dữ liệu từ bộ mã hoá

    /// 1 khung hình H.264 (các NAL không có mã bắt đầu). [ts90k] = thời điểm chụp, đơn vị 1/90000 s.
    func pushVideo(nals: [[UInt8]], ts90k: Int64, key: Bool) {
        queue.async {
            guard !self.clients.isEmpty else { return }
            let nals = nals.filter { !$0.isEmpty }
            guard !nals.isEmpty else { return }
            let size = nals.reduce(0) { $0 + $1.count + ($1.count / (RTP.maxPayload - 2) + 1) * 18 }
            let ts = UInt32(truncatingIfNeeded: ts90k)
            for c in Array(self.clients.values) {
                guard let ch = c.videoCh else { continue }
                if c.pendingPlay != nil {
                    // Phòng hờ: quá 2 s chưa có khung khoá thì vẫn trả lời PLAY (tablet không bị quá giờ chờ)
                    let late = Date().timeIntervalSince(c.pendingSince) > 2
                    guard key || late else { continue }
                    self.beginPlay(c, keyTs90k: ts90k)
                    if !key { c.waitKey = true }
                }
                guard c.playing else { continue }
                if c.pending > RTSPServer.dropBacklog { self.close(c); continue }
                if c.pending > RTSPServer.maxBacklog {
                    if !c.waitKey { self.onNeedKeyframe?() }
                    c.waitKey = true
                    continue
                }
                if c.waitKey {
                    if !key { continue }
                    c.waitKey = false
                }
                var out = [UInt8]()
                out.reserveCapacity(size)
                for (i, n) in nals.enumerated() {
                    RTP.appendH264(&out, nal: n, lastNal: i == nals.count - 1, channel: ch, seq: &c.vSeq, ts: ts, ssrc: c.vSsrc)
                }
                self.send(c, out)
            }
        }
    }

    /// 1 khung AAC (1024 mẫu). [ts] = thời điểm chụp tính theo số mẫu ở tần số của tiếng.
    func pushAudio(_ au: [UInt8], ts: Int64) {
        queue.async {
            self.nextAudioTs = ts + 1024
            guard !self.clients.isEmpty else { return }
            let payload = RTP.aacPayload(au)
            for c in self.clients.values {
                guard c.playing, let ch = c.audioCh, let from = c.audioFrom, ts >= from,
                      c.pending < RTSPServer.maxBacklog else { continue }
                var out = [UInt8]()
                out.reserveCapacity(payload.count + 16)
                RTP.appendInterleaved(&out, channel: ch, pt: 97, marker: true, seq: c.aSeq,
                                      ts: UInt32(truncatingIfNeeded: ts), ssrc: c.aSsrc, payload: payload)
                c.aSeq &+= 1
                self.send(c, out)
            }
        }
    }

    // MARK: - Lắng nghe

    private func startListener() {
        listener?.cancel()
        listener = nil
        #if !VARCAM_LITE
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        guard let port = NWEndpoint.Port(rawValue: RTSPServer.port) else { return }
        #endif
        do {
            #if VARCAM_LITE
            let l = SocketListener(port: RTSPServer.port, bonjourType: RTSPServer.serviceType, bonjourName: serviceName)
            #else
            let l = try NWListener(using: params, on: port)
            l.service = NWListener.Service(name: serviceName.isEmpty ? nil : serviceName, type: RTSPServer.serviceType)
            #endif
            l.stateUpdateHandler = { [weak self, weak l] st in
                guard let self, let l, self.listener === l else { return }
                switch st {
                case .ready:
                    self.listening = true
                    self.lastError = nil
                case .failed(let e):
                    self.listening = false
                    self.lastError = "Không mở được cổng \(RTSPServer.port): \(e.localizedDescription)"
                    l.cancel()
                    self.listener = nil
                    self.queue.asyncAfter(deadline: .now() + 2) {
                        if !self.stopped && self.listener == nil { self.startListener() }
                    }
                case .waiting(let e):
                    self.lastError = "Đang chờ mạng: \(e.localizedDescription)"
                default:
                    break
                }
                self.publish()
            }
            l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
            l.start(queue: queue)
            listener = l
        } catch {
            lastError = "Không mở được cổng \(RTSPServer.port): \(error.localizedDescription)"
            publish()
            queue.asyncAfter(deadline: .now() + 2) {
                if !self.stopped && self.listener == nil { self.startListener() }
            }
        }
    }

    private func accept(_ conn: PeerConnection) {
        let id = nextClientId
        nextClientId += 1
        #if VARCAM_LITE
        var peer = conn.peer.components(separatedBy: "%").first ?? "?"
        if peer.hasPrefix("::ffff:") { peer = String(peer.dropFirst(7)) }
        #else
        var peer = "?"
        if case let .hostPort(host, _) = conn.endpoint {
            peer = "\(host)".components(separatedBy: "%").first ?? "?"
            if peer.hasPrefix("::ffff:") { peer = String(peer.dropFirst(7)) }
        }
        #endif
        let c = Client(id: id, conn: conn, peer: peer)
        clients[id] = c
        conn.stateUpdateHandler = { [weak self] st in
            switch st {
            case .failed, .cancelled:
                if let self, let c = self.clients[id] { self.close(c) }
            default:
                break
            }
        }
        conn.start(queue: queue)
        receive(c)
        publish()
    }

    private func receive(_ c: Client) {
        c.conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, done, error in
            guard let self, self.clients[c.id] != nil else { return }
            if let data, !data.isEmpty {
                c.inbox.append(contentsOf: data)
                self.process(c)
            }
            if done || error != nil {
                self.close(c)
                return
            }
            if self.clients[c.id] != nil { self.receive(c) }
        }
    }

    // MARK: - Giao thức RTSP

    private func process(_ c: Client) {
        while !c.inbox.isEmpty {
            if c.inbox[0] == 0x24 {
                // Gói RTCP tablet gửi lên (nếu có) → bỏ qua
                guard c.inbox.count >= 4 else { return }
                let len = Int(c.inbox[2]) << 8 | Int(c.inbox[3])
                guard c.inbox.count >= 4 + len else { return }
                c.inbox.removeFirst(4 + len)
                continue
            }
            guard let headEnd = RTSPServer.headerEnd(c.inbox) else {
                if c.inbox.count > 32 * 1024 { close(c) }
                return
            }
            let head = String(decoding: c.inbox[0..<headEnd], as: UTF8.self)
            var lines = head.components(separatedBy: "\r\n")
            let requestLine = lines.isEmpty ? "" : lines.removeFirst()
            var headers: [String: String] = [:]
            for l in lines {
                guard let colon = l.firstIndex(of: ":") else { continue }
                let k = l[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = l[l.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
            let bodyLen = Int(headers["content-length"] ?? "0") ?? 0
            let total = headEnd + 4 + max(0, bodyLen)
            guard c.inbox.count >= total else { return }
            c.inbox.removeFirst(total)
            handle(c, requestLine: requestLine, headers: headers)
            if clients[c.id] == nil { return }
        }
    }

    private static func headerEnd(_ b: [UInt8]) -> Int? {
        guard b.count >= 4 else { return nil }
        var i = 0
        while i + 3 < b.count {
            if b[i] == 13 && b[i + 1] == 10 && b[i + 2] == 13 && b[i + 3] == 10 { return i }
            i += 1
        }
        return nil
    }

    private func handle(_ c: Client, requestLine: String, headers: [String: String]) {
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return }
        let method = parts[0].uppercased()
        let url = String(parts[1])
        let cseq = headers["cseq"] ?? "0"
        let session = "Session: \(c.session);timeout=60"

        switch method {
        case "OPTIONS":
            reply(c, cseq, extra: ["Public: OPTIONS, DESCRIBE, SETUP, PLAY, PAUSE, TEARDOWN, GET_PARAMETER, SET_PARAMETER"])

        case "DESCRIBE":
            guard let v = video else {
                reply(c, cseq, status: "503 Service Unavailable")
                return
            }
            let base = url.hasSuffix("/") ? url : url + "/"
            c.base = base
            c.described = true
            reply(c, cseq, extra: ["Content-Base: \(base)", "Content-Type: application/sdp"],
                  body: makeSdp(v, audio))

        case "SETUP":
            let isAudio = url.hasSuffix("trackID=1")
            if isAudio && audio == nil {
                reply(c, cseq, status: "404 Not Found")
                return
            }
            let transport = headers["transport"] ?? ""
            guard let r = transport.range(of: "interleaved=") else {
                // Chỉ hỗ trợ RTP qua TCP (ổn định hơn UDP trên Wi-Fi sân bãi)
                reply(c, cseq, status: "461 Unsupported Transport")
                return
            }
            let spec = transport[r.upperBound...].prefix { "0123456789-".contains($0) }
            let chans = spec.split(separator: "-").compactMap { UInt8($0) }
            guard let first = chans.first else {
                reply(c, cseq, status: "461 Unsupported Transport")
                return
            }
            let second = chans.count > 1 ? chans[1] : first &+ 1
            if isAudio { c.audioCh = first } else { c.videoCh = first }
            let ssrc = String(format: "%08X", isAudio ? c.aSsrc : c.vSsrc)
            reply(c, cseq, extra: ["Transport: RTP/AVP/TCP;unicast;interleaved=\(first)-\(second);ssrc=\(ssrc)", session])

        case "PLAY":
            guard c.videoCh != nil else {
                reply(c, cseq, status: "455 Method Not Valid in This State", extra: [session])
                return
            }
            if c.playing {
                reply(c, cseq, extra: [session, "Range: npt=0.000-"])
                return
            }
            if c.base.isEmpty { c.base = url.hasSuffix("/") ? url : url + "/" }
            // Trả lời ngay trước khung khoá kế tiếp (≤ 1 s) để RTP-Info chỉ đúng gói đầu tiên
            c.pendingPlay = cseq
            c.pendingSince = Date()
            onNeedKeyframe?()

        case "PAUSE":
            c.playing = false
            c.pendingPlay = nil
            reply(c, cseq, extra: [session])

        case "TEARDOWN":
            reply(c, cseq, extra: [session])
            c.playing = false
            c.pendingPlay = nil
            let finish = NWConnection.SendCompletion.contentProcessed { [weak self] _ in
                guard let self else { return }
                self.close(c)
            }
            #if VARCAM_LITE
            c.conn.send(content: nil, completion: finish)
            #else
            c.conn.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: finish)
            #endif

        case "GET_PARAMETER", "SET_PARAMETER":
            reply(c, cseq, extra: [session])

        default:
            reply(c, cseq, status: "501 Not Implemented")
        }
        publish()
    }

    private func beginPlay(_ c: Client, keyTs90k: Int64) {
        guard let cseq = c.pendingPlay else { return }
        var info = "url=\(c.base)trackID=0;seq=\(c.vSeq);rtptime=\(UInt32(truncatingIfNeeded: keyTs90k))"
        c.audioFrom = nil
        if c.audioCh != nil, let a = audio {
            // Mốc tiếng tương ứng đúng thời điểm khung khoá (cùng đồng hồ máy)
            let ats = keyTs90k * Int64(a.rate) / 90_000
            c.audioFrom = ats
            info += ",url=\(c.base)trackID=1;seq=\(c.aSeq);rtptime=\(UInt32(truncatingIfNeeded: ats))"
        }
        reply(c, cseq, extra: ["Session: \(c.session);timeout=60", "Range: npt=0.000-", "RTP-Info: \(info)"])
        c.pendingPlay = nil
        c.playing = true
        c.waitKey = false
        publish()
    }

    private func makeSdp(_ v: Video, _ a: Audio?) -> String {
        let plid = v.sps.count >= 4 ? String(format: "%02X%02X%02X", v.sps[1], v.sps[2], v.sps[3]) : "42E01F"
        let sps = Data(v.sps).base64EncodedString()
        let pps = Data(v.pps).base64EncodedString()
        var s = "v=0\r\n"
        s += "o=- 0 0 IN IP4 0.0.0.0\r\n"
        s += "s=VAR Cam\r\n"
        s += "c=IN IP4 0.0.0.0\r\n"
        s += "t=0 0\r\n"
        s += "m=video 0 RTP/AVP 96\r\n"
        s += "a=control:trackID=0\r\n"
        s += "a=rtpmap:96 H264/90000\r\n"
        s += "a=fmtp:96 packetization-mode=1; profile-level-id=\(plid); sprop-parameter-sets=\(sps),\(pps)\r\n"
        s += "a=framerate:\(v.fps)\r\n"
        if let a {
            let cfg = a.config.map { String(format: "%02X", $0) }.joined()
            s += "m=audio 0 RTP/AVP 97\r\n"
            s += "a=control:trackID=1\r\n"
            s += "a=rtpmap:97 mpeg4-generic/\(a.rate)/1\r\n"
            s += "a=fmtp:97 config=\(cfg); indexdeltalength=3; indexlength=3; mode=AAC-hbr; profile-level-id=1; sizelength=13; streamtype=5\r\n"
        }
        return s
    }

    private func reply(_ c: Client, _ cseq: String, status: String = "200 OK", extra: [String] = [], body: String? = nil) {
        var s = "RTSP/1.0 \(status)\r\nCSeq: \(cseq)\r\nServer: VARCam/1.0\r\n"
        for h in extra { s += h + "\r\n" }
        if let body {
            s += "Content-Length: \(body.utf8.count)\r\n\r\n" + body
        } else {
            s += "\r\n"
        }
        send(c, Array(s.utf8))
    }

    private func send(_ c: Client, _ bytes: [UInt8]) {
        let n = bytes.count
        c.pending += n
        bytesSent += n
        c.conn.send(content: Data(bytes), completion: .contentProcessed { [weak self] error in
            c.pending -= n
            if error != nil, let self { self.close(c) }
        })
    }

    private func close(_ c: Client) {
        guard clients.removeValue(forKey: c.id) != nil else { return }
        c.conn.stateUpdateHandler = nil
        c.conn.cancel()
        publish()
    }

    private func publish() {
        onClients?(!clients.isEmpty)
        let st = Status(listening: listening,
                        watchers: clients.values.filter { $0.playing }.map { $0.peer }.sorted(),
                        error: lastError)
        DispatchQueue.main.async { self.onStatus?(st) }
    }

    // MARK: - 1 tablet đang kết nối

    private final class Client {
        let id: Int
        let conn: PeerConnection
        let peer: String
        var inbox = [UInt8]()
        let session = String(format: "%08X", UInt32.random(in: 1...UInt32.max))
        var base = ""
        var described = false
        var videoCh: UInt8?
        var audioCh: UInt8?
        var playing = false
        /// CSeq của lệnh PLAY đang chờ khung khoá.
        var pendingPlay: String?
        var pendingSince = Date()
        var waitKey = true
        var vSeq = UInt16.random(in: 0...UInt16.max)
        var aSeq = UInt16.random(in: 0...UInt16.max)
        let vSsrc = UInt32.random(in: 1...UInt32.max)
        let aSsrc = UInt32.random(in: 1...UInt32.max)
        /// Mốc tiếng (đơn vị mẫu) bắt đầu gửi.
        var audioFrom: Int64?
        /// Số byte đã đưa cho mạng nhưng chưa gửi xong.
        var pending = 0

        init(id: Int, conn: PeerConnection, peer: String) {
            self.id = id
            self.conn = conn
            self.peer = peer
        }
    }
}
