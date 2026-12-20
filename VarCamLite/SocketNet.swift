import Foundation
import Network

// Nhận kết nối bằng socket BSD cho bản Lite (iOS 12), thay NWListener / NWConnection.
// Lý do: trên iPhone 5s (iOS 12.5.8) hai cổng 8554 + 8555 ngừng nhận kết nối mới trong khi kết nối cũ vẫn chạy (thử 19/12).
// Hai lớp dưới giữ đúng tên hàm của Network.framework mà RTSPServer và ControlServer đang dùng, nên code máy chủ dùng chung.
// Mọi hàm (trừ start lúc mở) phải gọi trên hàng đợi đã đưa vào start(queue:).

/// Đếm kết nối để ghi nhật ký: đã nhận bao nhiêu, đang mở bao nhiêu (tăng mãi = rò rỉ).
enum SocketStats {
    private static let lock = NSLock()
    private static var accepted = 0
    private static var opened = 0
    static func add() { lock.lock(); accepted += 1; opened += 1; lock.unlock() }
    static func remove() { lock.lock(); opened -= 1; lock.unlock() }
    static var line: String { lock.lock(); defer { lock.unlock() }; return "đã nhận \(accepted) kết nối, đang mở \(opened)" }
}

private func posixError(_ code: Int32) -> NWError { .posix(POSIXErrorCode(rawValue: code) ?? .EIO) }

private func setOption(_ fd: Int32, _ level: Int32, _ name: Int32, _ value: Int32) {
    var v = value
    setsockopt(fd, level, name, &v, socklen_t(MemoryLayout<Int32>.size))
}

final class SocketListener {
    var stateUpdateHandler: ((NWListener.State) -> Void)?
    var newConnectionHandler: ((SocketConnection) -> Void)?

    private let port: UInt16
    private let bonjourType: String?
    private let bonjourName: String
    private var source: DispatchSourceRead?
    private var service: NetService?
    private var cancelled = false

    /// Máy bên kia ngắt đột ngột ngay lúc vừa nối thì SO_NOSIGPIPE không đặt được, và lần gửi kế tiếp làm iOS tắt cả app
    /// → bỏ qua tín hiệu này cho toàn app (lỗi gửi vẫn báo về bình thường).
    private static let ignoreSigpipe: Void = { signal(SIGPIPE, SIG_IGN) }()

    init(port: UInt16, bonjourType: String? = nil, bonjourName: String = "") {
        _ = Self.ignoreSigpipe
        self.port = port
        self.bonjourType = bonjourType
        self.bonjourName = bonjourName
    }

    func start(queue: DispatchQueue) {
        // Báo kết quả ở vòng sau, để nơi gọi kịp giữ lại listener này
        queue.async {
            guard !self.cancelled else { return }
            let r = self.open()
            guard r.fd >= 0 else {
                AppLog.log("mạng", "⚠ không mở được cổng \(self.port): \(String(cString: strerror(r.error)))")
                self.stateUpdateHandler?(.failed(posixError(r.error)))
                return
            }
            let fd = r.fd
            let s = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            s.setEventHandler { [weak self] in self?.acceptAll(fd, queue) }
            s.setCancelHandler { Darwin.close(fd) }
            self.source = s
            s.resume()
            self.publish()
            self.stateUpdateHandler?(.ready)
        }
    }

    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        source?.cancel()
        source = nil
        if let sv = service {
            service = nil
            DispatchQueue.main.async { sv.stop() }
        }
    }

    private func open() -> (fd: Int32, error: Int32) {
        // Socket IPv6 nhận luôn IPv4 (như NWListener)
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { return (-1, errno) }
        setOption(fd, IPPROTO_IPV6, IPV6_V6ONLY, 0)
        setOption(fd, SOL_SOCKET, SO_REUSEADDR, 1)
        // Đổi tên camera = mở lại cổng ngay trong khi socket cũ chưa kịp đóng
        setOption(fd, SOL_SOCKET, SO_REUSEPORT, 1)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var a = sockaddr_in6()
        a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        a.sin6_family = sa_family_t(AF_INET6)
        a.sin6_port = port.bigEndian
        a.sin6_addr = in6addr_any
        let bound = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        }
        guard bound == 0, listen(fd, 64) == 0 else {
            let e = errno
            Darwin.close(fd)
            return (-1, e)
        }
        return (fd, 0)
    }

    private func acceptAll(_ fd: Int32, _ queue: DispatchQueue) {
        while !cancelled {
            var addr = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let c = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(fd, $0, &len) }
            }
            if c < 0 {
                let e = errno
                if e == EINTR || e == ECONNABORTED { continue }
                if e == EWOULDBLOCK || e == EAGAIN { return }
                // Hết chỗ mở file, socket bị iOS thu hồi… → máy chủ đóng rồi mở lại cổng sau 2 giây
                AppLog.log("mạng", "⚠ cổng \(port) không nhận được kết nối: \(String(cString: strerror(e))) (\(SocketStats.line)) → mở lại")
                stateUpdateHandler?(.failed(posixError(e)))
                return
            }
            newConnectionHandler?(SocketConnection(fd: c, peer: Self.host(&addr, len)))
        }
    }

    private static func host(_ addr: inout sockaddr_storage, _ len: socklen_t) -> String {
        var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getnameinfo($0, len, &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST)
            }
        }
        return r == 0 ? String(cString: name) : "?"
    }

    private func publish() {
        guard let type = bonjourType else { return }
        let sv = NetService(domain: "", type: type + ".", name: bonjourName, port: Int32(port))
        service = sv
        // NetService cần vòng lặp của luồng chính
        DispatchQueue.main.async { sv.publish() }
    }
}

final class SocketConnection {
    /// Địa chỉ máy bên kia.
    let peer: String
    var stateUpdateHandler: ((NWConnection.State) -> Void)?

    private let fd: Int32
    private var queue: DispatchQueue?
    private var reader: DispatchSourceRead?
    private var writer: DispatchSourceWrite?
    private var writerOn = false
    private var closed = false

    private struct Outgoing {
        let data: Data
        var sent = 0
        let done: (NWError?) -> Void
    }
    private var outbox: [Outgoing] = []
    private var pendingRead: (max: Int, done: (Data?, NWConnection.ContentContext?, Bool, NWError?) -> Void)?
    private var readerOn = false

    init(fd: Int32, peer: String) {
        self.fd = fd
        self.peer = peer
        SocketStats.add()
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        setOption(fd, SOL_SOCKET, SO_NOSIGPIPE, 1)
        setOption(fd, IPPROTO_TCP, TCP_NODELAY, 1)
        // Máy bên kia mất Wi-Fi: ~11 giây là biết để dọn kết nối
        setOption(fd, SOL_SOCKET, SO_KEEPALIVE, 1)
        setOption(fd, IPPROTO_TCP, TCP_KEEPALIVE, 5)
        setOption(fd, IPPROTO_TCP, TCP_KEEPINTVL, 2)
        setOption(fd, IPPROTO_TCP, TCP_KEEPCNT, 3)
    }

    deinit {
        // Chưa start mà bị bỏ → vẫn phải đóng socket
        if queue == nil { Darwin.close(fd); SocketStats.remove(); return }
        // Bị bỏ mà chưa cancel: nguồn đang tạm dừng mà giải phóng thì iOS cho văng app → cho chạy lại rồi huỷ
        guard !closed else { return }
        reader?.cancel(); if !readerOn { reader?.resume() }
        writer?.cancel(); if !writerOn { writer?.resume() }
    }

    func start(queue q: DispatchQueue) {
        guard queue == nil else { return }
        queue = q
        let fd = fd
        let r = DispatchSource.makeReadSource(fileDescriptor: fd, queue: q)
        let w = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: q)
        r.setEventHandler { [weak self] in self?.readNow() }
        w.setEventHandler { [weak self] in self?.flush() }
        // Chỉ đóng socket khi cả 2 nguồn đã dừng hẳn
        let g = DispatchGroup()
        g.enter(); g.enter()
        r.setCancelHandler { g.leave() }
        w.setCancelHandler { g.leave() }
        g.notify(queue: q) { Darwin.close(fd); SocketStats.remove() }
        reader = r
        writer = w
    }

    func receive(minimumIncompleteLength: Int, maximumLength: Int,
                 completion: @escaping (Data?, NWConnection.ContentContext?, Bool, NWError?) -> Void) {
        guard !closed else { return }
        pendingRead = (maximumLength, completion)
        if !readerOn { readerOn = true; reader?.resume() }
    }

    private func readNow() {
        guard !closed, let p = pendingRead else {
            // Chưa ai hỏi dữ liệu → ngừng báo, dữ liệu nằm chờ trong socket
            if readerOn && !closed { readerOn = false; reader?.suspend() }
            return
        }
        var buf = [UInt8](repeating: 0, count: p.max)
        let n = recv(fd, &buf, buf.count, 0)
        if n < 0 {
            let e = errno
            if e == EAGAIN || e == EWOULDBLOCK || e == EINTR { return }
            pendingRead = nil
            p.done(nil, nil, false, posixError(e))
            return
        }
        pendingRead = nil
        if n == 0 { p.done(nil, nil, true, nil) } else { p.done(Data(buf[0..<n]), nil, false, nil) }
    }

    func send(content: Data?, completion: NWConnection.SendCompletion) {
        var done: (NWError?) -> Void = { _ in }
        if case .contentProcessed(let f) = completion { done = f }
        guard !closed else {
            queue?.async { done(posixError(ECANCELED)) }
            return
        }
        outbox.append(Outgoing(data: content ?? Data(), done: done))
        if !writerOn { flush() }
    }

    /// Gửi tới khi socket đầy; phần còn lại chờ socket trống. Luôn báo "xong" ở vòng sau (nơi gọi có thể đang duyệt danh sách máy).
    private func flush() {
        var finished: [(NWError?) -> Void] = []
        var failure: NWError?
        var full = false
        while !closed, let o = outbox.first {
            if o.sent < o.data.count {
                let n = o.data.withUnsafeBytes { raw -> Int in
                    Darwin.send(fd, raw.baseAddress! + o.sent, o.data.count - o.sent, 0)
                }
                if n < 0 {
                    let e = errno
                    if e == EINTR { continue }
                    if e == EAGAIN || e == EWOULDBLOCK || e == ENOBUFS { full = true } else { failure = posixError(e) }
                    break
                }
                outbox[0].sent += n
                if outbox[0].sent < o.data.count { continue }
            }
            finished.append(o.done)
            outbox.removeFirst()
        }
        if !closed {
            if full && !writerOn { writerOn = true; writer?.resume() }
            if !full && writerOn { writerOn = false; writer?.suspend() }
        }
        if let failure {
            let rest = outbox.map { $0.done }
            outbox = []
            queue?.async { rest.forEach { $0(failure) } }
        }
        if !finished.isEmpty { queue?.async { finished.forEach { $0(nil) } } }
    }

    func cancel() {
        guard !closed else { return }
        closed = true
        pendingRead = nil
        let rest = outbox.map { $0.done }
        outbox = []
        // Nguồn đang tạm dừng phải cho chạy lại thì lệnh huỷ mới có tác dụng
        reader?.cancel(); if !readerOn { reader?.resume() }
        writer?.cancel(); if !writerOn { writer?.resume() }
        reader = nil
        writer = nil
        queue?.async {
            rest.forEach { $0(posixError(ECANCELED)) }
            self.stateUpdateHandler?(.cancelled)
            self.stateUpdateHandler = nil
        }
    }
}
