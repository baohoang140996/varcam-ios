import Foundation

// Phát RTMP / RTMPS (lấy từ VarCheckCore/RTMP.swift của bản Mac): AMF0, chia khúc, bắt tay, xin phát, khung FLV.
// Không đụng tới mạng — DirectLive.swift lo phần kết nối.

/// Lỗi giao thức RTMP (chữ tiếng Việt, không chứa khoá live).
struct RTMPError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

/// [n] byte của [v], byte lớn trước.
func rtmpBE(_ v: Int, _ n: Int) -> [UInt8] {
    var o = [UInt8]()
    for i in stride(from: (n - 1) * 8, through: 0, by: -8) { o.append(UInt8(truncatingIfNeeded: v >> i)) }
    return o
}

/// Kiểu dữ liệu AMF0 của lệnh RTMP.
enum AMF: Equatable {
    case number(Double), bool(Bool), string(String), object([String: AMF]), null

    private func encode(_ o: inout [UInt8]) {
        switch self {
        case .number(let d):
            o.append(0)
            o += rtmpBE(Int(bitPattern: UInt(d.bitPattern)), 8)
        case .bool(let b):
            o += [1, b ? 1 : 0]
        case .string(let s):
            let u = Array(s.utf8)
            let long = u.count > 65_535
            o.append(long ? 12 : 2)
            o += rtmpBE(u.count, long ? 4 : 2)
            o += u
        case .object(let d):
            o.append(3)
            for (k, v) in d.sorted(by: { $0.key < $1.key }) {
                let u = Array(k.utf8)
                o += rtmpBE(u.count, 2)
                o += u
                v.encode(&o)
            }
            o += [0, 0, 9]
        case .null:
            o.append(5)
        }
    }

    static func encode(_ v: [AMF]) -> [UInt8] {
        var o = [UInt8]()
        for x in v { x.encode(&o) }
        return o
    }

    static func decode(_ b: [UInt8]) -> [AMF] {
        var i = 0
        var out = [AMF]()
        while i < b.count, let v = one(b, &i) { out.append(v) }
        return out
    }

    private static func int(_ b: [UInt8], _ i: inout Int, _ n: Int) -> Int? {
        guard i + n <= b.count else { return nil }
        var v = 0
        for k in 0..<n { v = v << 8 | Int(b[i + k]) }
        i += n
        return v
    }

    private static func str(_ b: [UInt8], _ i: inout Int, _ n: Int) -> String? {
        guard let c = int(b, &i, n), i + c <= b.count else { return nil }
        let s = String(decoding: b[i..<(i + c)], as: UTF8.self)
        i += c
        return s
    }

    private static func one(_ b: [UInt8], _ i: inout Int) -> AMF? {
        guard let t = int(b, &i, 1) else { return nil }
        switch t {
        case 0:
            guard i + 8 <= b.count else { return nil }
            var v: UInt64 = 0
            for k in 0..<8 { v = v << 8 | UInt64(b[i + k]) }
            i += 8
            return .number(Double(bitPattern: v))
        case 1:
            guard let v = int(b, &i, 1) else { return nil }
            return .bool(v != 0)
        case 2, 12:
            guard let s = str(b, &i, t == 2 ? 2 : 4) else { return nil }
            return .string(s)
        case 3, 8:
            if t == 8, int(b, &i, 4) == nil { return nil }
            var d = [String: AMF]()
            while let k = str(b, &i, 2) {
                if k.isEmpty, i < b.count, b[i] == 9 {
                    i += 1
                    return .object(d)
                }
                guard let v = one(b, &i) else { return nil }
                d[k] = v
            }
            return nil
        case 10:
            guard let n = int(b, &i, 4) else { return nil }
            for _ in 0..<n where one(b, &i) == nil { return nil }
            return .null
        case 5, 6:
            return .null
        default:
            return nil
        }
    }

    subscript(_ k: String) -> AMF? {
        if case .object(let d) = self { return d[k] }
        return nil
    }
    var text: String? {
        if case .string(let s) = self { return s }
        return nil
    }
    var value: Double? {
        if case .number(let d) = self { return d }
        return nil
    }
}

struct RTMPMessage: Equatable {
    var type: UInt8
    var stream: UInt32
    var ts: UInt32
    var body: [UInt8]
    init(type: UInt8, stream: UInt32, ts: UInt32, body: [UInt8]) {
        self.type = type; self.stream = stream; self.ts = ts; self.body = body
    }
}

enum RTMPChunks {
    /// 1 tin → các khúc. Mốc giờ ≥ 0xFFFFFF (live quá 4 giờ 39 phút) dùng trường mở rộng ở MỌI khúc.
    static func write(_ m: RTMPMessage, csid: UInt8, chunk: Int) -> [UInt8] {
        let ext = m.ts >= 0xFFFFFF
        var o = [UInt8]()
        o.reserveCapacity(m.body.count + 32 + m.body.count / chunk * 5)
        o.append(csid)
        o += rtmpBE(ext ? 0xFFFFFF : Int(m.ts), 3)
        o += rtmpBE(m.body.count, 3)
        o.append(m.type)
        o += rtmpBE(Int(m.stream.byteSwapped), 4) // riêng trường này là byte nhỏ trước
        if ext { o += rtmpBE(Int(m.ts), 4) }
        var i = 0
        while i < m.body.count {
            if i > 0 {
                o.append(0xC0 | csid)
                if ext { o += rtmpBE(Int(m.ts), 4) }
            }
            let e = min(m.body.count, i + chunk)
            o.append(contentsOf: m.body[i..<e])
            i = e
        }
        return o
    }
}

final class RTMPChunkReader {
    private struct Head {
        var ts: UInt32 = 0
        var delta: UInt32 = 0
        var len = 0
        var type: UInt8 = 0
        var stream: UInt32 = 0
        var ext = false
        var body = [UInt8]()
    }
    private var heads = [Int: Head]()
    private var buf = [UInt8]()
    private var pos = 0
    private var chunk = 128

    init() {}

    func feed(_ b: [UInt8]) throws -> [RTMPMessage] {
        buf += b
        var out = [RTMPMessage]()
        pos = 0
        var done = 0
        while try step(&out) { done = pos }
        buf.removeFirst(done)
        return out
    }

    private func need(_ n: Int) -> Bool { buf.count - pos >= n }
    private func num(_ n: Int) -> Int {
        var v = 0
        for k in 0..<n { v = v << 8 | Int(buf[pos + k]) }
        pos += n
        return v
    }

    /// Đọc 1 khúc; false = chưa đủ dữ liệu.
    private func step(_ out: inout [RTMPMessage]) throws -> Bool {
        guard need(1) else { return false }
        let b0 = num(1)
        let fmt = b0 >> 6
        var cs = b0 & 0x3F
        if cs == 0 {
            guard need(1) else { return false }
            cs = 64 + num(1)
        } else if cs == 1 {
            guard need(2) else { return false }
            let a = num(1)
            let b = num(1)
            cs = 64 + a + b * 256
        }
        let sizes = [11, 7, 3, 0]
        guard need(sizes[fmt]) else { return false }
        var h = heads[cs] ?? Head()
        let fresh = h.body.isEmpty
        var t = 0
        if fmt < 3 {
            t = num(3)
            h.ext = t == 0xFFFFFF
        }
        if fmt < 2 {
            h.len = num(3)
            h.type = UInt8(num(1))
            guard h.len <= 4_000_000 else { throw RTMPError("Tin RTMP quá lớn") }
        }
        if fmt == 0 { h.stream = UInt32(num(4)).byteSwapped }
        if h.ext {
            guard need(4) else { return false }
            let e = num(4)
            if fmt < 3 { t = e }
        }
        if fmt == 0 {
            h.ts = UInt32(truncatingIfNeeded: t)
            h.delta = 0
        } else if fmt < 3 {
            h.delta = UInt32(truncatingIfNeeded: t)
            h.ts = h.ts &+ h.delta
        } else if fresh {
            h.ts = h.ts &+ h.delta
        }
        guard h.len >= h.body.count else { throw RTMPError("Khúc RTMP sai độ dài") }
        let take = min(chunk, h.len - h.body.count)
        guard need(take) else { return false }
        h.body.append(contentsOf: buf[pos..<(pos + take)])
        pos += take
        if h.body.count == h.len {
            if h.type == 1, h.len >= 4 {
                chunk = max(1, h.body.prefix(4).reduce(0) { $0 << 8 | Int($1) } & 0x7FFF_FFFF)
            }
            out.append(RTMPMessage(type: h.type, stream: h.stream, ts: h.ts, body: h.body))
            h.body = []
        }
        heads[cs] = h
        return true
    }
}

/// Địa chỉ phát: máy chủ + khoá. Khoá không bao giờ xuất hiện trong [description].
struct RTMPTarget: CustomStringConvertible, Equatable {
    let tls: Bool
    let host: String
    let port: UInt16
    let app: String
    let key: String

    private var scheme: String { tls ? "rtmps" : "rtmp" }
    var tcUrl: String {
        let std: UInt16 = tls ? 443 : 1935
        return "\(scheme)://\(host)\(port == std ? "" : ":\(port)")/\(app)"
    }
    var description: String { "\(scheme)://\(host):\(port)" }

    init?(server: String, key: String) {
        guard let u = URLComponents(string: server.trimmingCharacters(in: .whitespacesAndNewlines)),
              let sc = u.scheme?.lowercased(), sc == "rtmp" || sc == "rtmps",
              let h = u.host, !h.isEmpty else { return nil }
        var path = u.path.split(separator: "/").map { String($0) }
        var k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        // Để trống khoá: phần cuối của địa chỉ là khoá
        if k.isEmpty, path.count >= 2 {
            k = path.removeLast()
            if let q = u.percentEncodedQuery { k += "?" + q }
        }
        guard !k.isEmpty, !path.isEmpty else { return nil }
        tls = sc == "rtmps"
        host = h
        port = UInt16(exactly: u.port ?? (sc == "rtmps" ? 443 : 1935)) ?? 1935
        app = path.joined(separator: "/")
        self.key = k
    }
}

/// Bắt tay và xin phát RTMP, không đụng tới mạng: nhận byte vào, trả ra việc phải làm.
final class RTMPPublisher {
    enum Action {
        case send([UInt8])
        case publishing
        case failed(String)
    }
    private enum Phase { case handshake, connecting, creating, publishing, live }

    private let target: RTMPTarget
    private var phase = Phase.handshake
    private var hs = [UInt8]()
    private let reader = RTMPChunkReader()
    private var streamId: UInt32 = 0
    private var received = 0
    private var acked = 0
    private var window = 2_500_000
    static let chunk = 4096

    init(_ t: RTMPTarget) { target = t }

    /// C0 + C1.
    func start() -> [UInt8] {
        var c = [UInt8](repeating: 0, count: 1537)
        c[0] = 3
        for i in 9..<1537 { c[i] = UInt8.random(in: 0...255) }
        return c
    }

    func receive(_ b: [UInt8]) throws -> [Action] {
        received += b.count
        var out = [Action]()
        var data = b
        if phase == .handshake {
            hs += b
            if let v = hs.first, v != 3 { throw RTMPError("Máy chủ không nói RTMP") }
            guard hs.count >= 1 + 1536 * 2 else { return [] }
            out.append(.send(Array(hs[1..<1537]))) // C2 = S1
            data = Array(hs[3073...])
            hs = []
            phase = .connecting
            out.append(.send(control(1, rtmpBE(Self.chunk, 4))))
            let info: [String: AMF] = [
                "app": .string(target.app), "type": .string("nonprivate"),
                "flashVer": .string("FMLE/3.0 (compatible; VarCam)"), "tcUrl": .string(target.tcUrl),
            ]
            out.append(.send(command("connect", 1, [.object(info)], stream: 0)))
        }
        for m in try reader.feed(data) { handle(m, &out) }
        if received - acked >= window / 2 {
            acked = received
            out.append(.send(control(3, rtmpBE(received, 4))))
        }
        return out
    }

    private func handle(_ m: RTMPMessage, _ out: inout [Action]) {
        switch m.type {
        case 5:
            guard m.body.count >= 4 else { return }
            window = max(1000, m.body.prefix(4).reduce(0) { $0 << 8 | Int($1) })
        case 4:
            guard m.body.count >= 6, m.body[0] == 0, m.body[1] == 6 else { return } // ping → pong
            out.append(.send(control(4, [0, 7] + Array(m.body[2..<6]))))
        case 20, 17:
            let v = AMF.decode(m.type == 17 ? Array(m.body.dropFirst()) : m.body)
            guard let name = v.first?.text else { return }
            reply(name, id: v.count > 1 ? v[1].value ?? 0 : 0, info: v.last, &out)
        default:
            break
        }
    }

    private func reply(_ name: String, id: Double, info: AMF?, _ out: inout [Action]) {
        switch name {
        case "_result":
            if phase == .connecting, id == 1 {
                phase = .creating
                out.append(.send(command("releaseStream", 2, [.null, .string(target.key)], stream: 0)))
                out.append(.send(command("FCPublish", 3, [.null, .string(target.key)], stream: 0)))
                out.append(.send(command("createStream", 4, [.null], stream: 0)))
            } else if phase == .creating, id == 4 {
                streamId = UInt32(max(0, min(1e9, info?.value ?? 1)))
                phase = .publishing
                out.append(.send(command("publish", 5, [.null, .string(target.key), .string("live")], stream: streamId)))
            }
        case "_error":
            // releaseStream / FCPublish bị từ chối là bình thường ở vài máy chủ
            if id == 1 || id == 4 || id == 5 { out.append(.failed(reason(info))) }
        case "onStatus":
            let code = info?["code"]?.text ?? ""
            if code == "NetStream.Publish.Start" {
                if phase == .publishing {
                    phase = .live
                    out.append(.publishing)
                }
            } else if info?["level"]?.text == "error" || code.contains("BadName") || code.contains("Failed") || code.contains("Unpublish") {
                out.append(.failed(reason(info)))
            }
        default:
            break
        }
    }

    private func reason(_ i: AMF?) -> String {
        let s = [i?["code"]?.text, i?["description"]?.text].compactMap { $0 }.joined(separator: " – ")
        return (s.isEmpty ? "Máy chủ từ chối" : s).replacingOccurrences(of: target.key, with: "•••")
    }

    private func control(_ type: UInt8, _ b: [UInt8]) -> [UInt8] {
        RTMPChunks.write(RTMPMessage(type: type, stream: 0, ts: 0, body: b), csid: 2, chunk: Self.chunk)
    }
    private func command(_ n: String, _ id: Double, _ a: [AMF], stream: UInt32) -> [UInt8] {
        let head: [AMF] = [.string(n), .number(id)]
        return RTMPChunks.write(RTMPMessage(type: 20, stream: stream, ts: 0, body: AMF.encode(head + a)), csid: 3, chunk: Self.chunk)
    }

    // MARK: - Hình, tiếng (khung FLV)

    /// [audioRate] = 0: không có tiếng.
    func meta(width: Int, height: Int, fps: Int, bitrate: Int, audioRate: Int) -> [UInt8] {
        var d: [String: AMF] = [
            "width": .number(Double(width)), "height": .number(Double(height)), "framerate": .number(Double(fps)),
            "videodatarate": .number(Double(bitrate) / 1000), "videocodecid": .number(7), "encoder": .string("VarCam iPhone"),
        ]
        if audioRate > 0 {
            d["audiocodecid"] = .number(10)
            d["audiodatarate"] = .number(64)
            d["audiosamplerate"] = .number(Double(audioRate))
            d["audiosamplesize"] = .number(16)
            d["stereo"] = .bool(false)
        }
        let b = AMF.encode([.string("@setDataFrame"), .string("onMetaData"), .object(d)])
        return RTMPChunks.write(RTMPMessage(type: 18, stream: streamId, ts: 0, body: b), csid: 4, chunk: Self.chunk)
    }

    static func avcConfig(sps: [UInt8], pps: [UInt8]) -> [UInt8] {
        var b: [UInt8] = [1, sps[1], sps[2], sps[3], 0xFF, 0xE1]
        b += rtmpBE(sps.count, 2)
        b += sps
        b.append(1)
        b += rtmpBE(pps.count, 2)
        b += pps
        return b
    }

    func videoHeader(sps: [UInt8], pps: [UInt8]) -> [UInt8] {
        media(9, [0x17, 0, 0, 0, 0], Self.avcConfig(sps: sps, pps: pps), 0)
    }
    func video(_ avcc: [UInt8], key: Bool, ts: UInt32) -> [UInt8] {
        media(9, [key ? 0x17 : 0x27, 1, 0, 0, 0], avcc, ts)
    }
    func audioHeader(_ config: [UInt8]) -> [UInt8] { media(8, [0xAF, 0], config, 0) }
    func audio(_ au: [UInt8], ts: UInt32) -> [UInt8] { media(8, [0xAF, 1], au, ts) }

    private func media(_ type: UInt8, _ head: [UInt8], _ b: [UInt8], _ ts: UInt32) -> [UInt8] {
        RTMPChunks.write(RTMPMessage(type: type, stream: streamId, ts: ts, body: head + b), csid: type == 9 ? 6 : 5, chunk: Self.chunk)
    }
}

/// Hàng đợi gửi live. Mạng chậm thì bỏ cả đoạn tồn và đi tiếp từ khung khoá mới, không để live trễ dần rồi đứng.
struct RTMPSendQueue {
    struct Item {
        let bytes: [UInt8]
        let tsMs: UInt32
        let video: Bool
        let key: Bool
        init(bytes: [UInt8], tsMs: UInt32, video: Bool, key: Bool) {
            self.bytes = bytes; self.tsMs = tsMs; self.video = video; self.key = key
        }
    }
    private var items = [Item]()
    private let maxMs: UInt32
    private var waitKey = true
    private(set) var drops = 0

    init(maxMs: UInt32) { self.maxMs = maxMs }
    var count: Int { items.count }

    /// Trả về true khi cần bộ mã hoá làm ngay 1 khung khoá.
    mutating func push(_ i: Item) -> Bool {
        if waitKey {
            guard i.video && i.key else { return false }
            waitKey = false
        }
        items.append(i)
        if let f = items.first, i.tsMs > f.tsMs, i.tsMs - f.tsMs > maxMs {
            items.removeAll()
            waitKey = true
            drops += 1
            return true
        }
        return false
    }
    mutating func pop() -> Item? { items.isEmpty ? nil : items.removeFirst() }
    mutating func reset() { items.removeAll(); waitKey = true }
}
