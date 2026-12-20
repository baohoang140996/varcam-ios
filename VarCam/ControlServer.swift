import Foundation
import Network

/// Kênh điều khiển từ tablet (app VAR Pickleball): HTTP + JSON trên cổng 8555, chỉ trong mạng nội bộ.
/// Nếu pinProvider trả mã khác rỗng thì yêu cầu phải kèm header "X-VarCam-Pin"; mã rỗng = không cần mã.
///
///   GET  /status            → trạng thái + cấu hình hiện tại
///   POST /settings  {…}     → đổi cấu hình (độ phân giải, fps, bitrate, ống kính, ánh sáng, tiếng, giờ, xoay…)
///   POST /action    {…}     → lệnh tức thời: focus (x,y), lock, zoom, dim
final class ControlServer {
    static let port: UInt16 = 8555

    /// (method, path, body) → (mã HTTP, JSON). Gọi trên main thread.
    var handler: ((String, String, [String: Any]) -> (Int, [String: Any]))?
    /// Mã PIN hiện tại. Gọi trên main thread.
    var pinProvider: (() -> String)?

    private let queue = DispatchQueue(label: "control.server")
    private var listener: PeerListener?
    private var stopped = true

    func start() {
        queue.async {
            self.stopped = false
            self.startListener()
        }
    }

    func stop() {
        queue.async {
            self.stopped = true
            self.listener?.cancel()
            self.listener = nil
        }
    }

    private func startListener() {
        listener?.cancel()
        listener = nil
        #if VARCAM_LITE
        let l = SocketListener(port: ControlServer.port)
        #else
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let port = NWEndpoint.Port(rawValue: ControlServer.port),
              let l = try? NWListener(using: params, on: port) else {
            retryLater()
            return
        }
        #endif
        l.newConnectionHandler = { [weak self] c in self?.serve(c) }
        l.stateUpdateHandler = { [weak self, weak l] st in
            guard let self, let l, self.listener === l else { return }
            if case .failed = st {
                l.cancel()
                self.listener = nil
                self.retryLater()
            }
        }
        l.start(queue: queue)
        listener = l
    }

    private func retryLater() {
        queue.asyncAfter(deadline: .now() + 2) {
            if !self.stopped && self.listener == nil { self.startListener() }
        }
    }

    // MARK: - HTTP

    private struct Request {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    private func serve(_ c: PeerConnection) {
        c.start(queue: queue)
        receive(c, buffer: Data())
        // Kết nối treo quá 10 s thì đóng
        queue.asyncAfter(deadline: .now() + 10) { c.cancel() }
    }

    private func receive(_ c: PeerConnection, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, done, error in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let req = ControlServer.parse(buf) {
                self.respond(c, req)
                return
            }
            if done || error != nil || buf.count > 256 * 1024 {
                c.cancel()
                return
            }
            self.receive(c, buffer: buf)
        }
    }

    private static func parse(_ buf: Data) -> Request? {
        let bytes = [UInt8](buf)
        guard bytes.count >= 4 else { return nil }
        var headEnd = -1
        var i = 0
        while i + 3 < bytes.count {
            if bytes[i] == 13 && bytes[i + 1] == 10 && bytes[i + 2] == 13 && bytes[i + 3] == 10 { headEnd = i; break }
            i += 1
        }
        guard headEnd >= 0 else { return nil }
        let head = String(decoding: bytes[0..<headEnd], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.isEmpty ? "" : lines.removeFirst()
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for l in lines {
            guard let colon = l.firstIndex(of: ":") else { continue }
            headers[l[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] =
                l[l.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let len = Int(headers["content-length"] ?? "0") ?? 0
        let start = headEnd + 4
        guard bytes.count >= start + len else { return nil }
        let path = String(parts[1]).components(separatedBy: "?").first ?? "/"
        return Request(method: parts[0].uppercased(), path: path, headers: headers,
                       body: Data(bytes[start..<(start + len)]))
    }

    private func respond(_ c: PeerConnection, _ req: Request) {
        var code = 200
        var json: [String: Any] = [:]
        DispatchQueue.main.sync {
            let pin = self.pinProvider?() ?? ""
            if req.path == "/ping" {
                json = ["ok": true, "model": AppLog.model()]
            } else if !pin.isEmpty && req.headers["x-varcam-pin"] != pin {
                code = 401
                json = ["error": "pin"]
            } else {
                var body: [String: Any] = [:]
                if !req.body.isEmpty, let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any] {
                    body = obj
                }
                if let h = self.handler {
                    (code, json) = h(req.method, req.path, body)
                } else {
                    code = 503
                }
            }
        }
        let payload = (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8)
        let reason: String
        switch code {
        case 200: reason = "OK"
        case 401: reason = "Unauthorized"
        case 404: reason = "Not Found"
        default: reason = "Error"
        }
        var head = "HTTP/1.1 \(code) \(reason)\r\n"
        head += "Content-Type: application/json; charset=utf-8\r\n"
        head += "Content-Length: \(payload.count)\r\n"
        head += "Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(payload)
        c.send(content: out, completion: .contentProcessed { _ in c.cancel() })
    }
}
