import Foundation
import Security

// Tài khoản live trực tiếp (Facebook / YouTube) cho iPhone — lấy từ VarCheck-Mac/Sources/VarCheck/Accounts.swift.
// Token chỉ nằm trong Keychain; không bao giờ ghi token, khoá live hay địa chỉ phát vào nhật ký.

/// Lỗi đăng nhập / tạo buổi live, chữ tiếng Việt để hiện thẳng cho người dùng. Không bao giờ chứa token, khoá hay địa chỉ đã gọi.
struct AccountError: LocalizedError {
    let message: String
    var reason = ""
    /// Phiên đăng nhập hỏng → mở 📡 Live để đăng nhập lại.
    var needsLogin = false
    var errorDescription: String? { message }

    init(_ message: String, reason: String = "", needsLogin: Bool = false) {
        self.message = message
        self.reason = reason
        self.needsLogin = needsLogin
    }
    static func text(_ e: Error) -> String { (e as? AccountError)?.message ?? "Lỗi không rõ, thử lại" }
}

/// Nơi nhớ tài khoản của 1 dịch vụ: cả bộ nằm trong MỘT mục Keychain của iPhone (không bao giờ ở UserDefaults).
final class AccountStore {
    static let service = "com.varcheck.varcam.account"

    private let load: () -> [String: String]?
    private let save: ([String: String]) -> Bool
    private let lock = NSLock()
    private var cache: [String: String]?
    private var failed: String?

    init(load: @escaping () -> [String: String]?, save: @escaping ([String: String]) -> Bool) {
        self.load = load
        self.save = save
    }

    static func memory() -> AccountStore { AccountStore(load: { [:] }, save: { _ in true }) }

    static func keychain(_ account: String, service: String = service) -> AccountStore {
        let q: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
        return AccountStore(load: {
            var r = q
            r[kSecReturnData] = true
            var out: CFTypeRef?
            switch SecItemCopyMatching(r as CFDictionary, &out) {
            case errSecSuccess: return (out as? Data).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
            case errSecItemNotFound: return [:]
            default: return nil
            }
        }, save: { m in
            if m.isEmpty {
                let r = SecItemDelete(q as CFDictionary)
                return r == errSecSuccess || r == errSecItemNotFound
            }
            guard let data = try? JSONEncoder().encode(m) else { return false }
            let r = SecItemUpdate(q as CFDictionary, [kSecValueData: data] as CFDictionary)
            if r == errSecSuccess { return true }
            // Mục cũ không sửa được (vd bản build khác tạo ra) → thay bằng mục mới
            if r != errSecItemNotFound { SecItemDelete(q as CFDictionary) }
            var a = q
            a[kSecValueData] = data
            a[kSecAttrLabel] = "VarCam – tài khoản live"
            // Chỉ đọc được khi máy đã mở khoá ít nhất 1 lần, không sao lưu sang máy khác
            a[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return SecItemAdd(a as CFDictionary, nil) == errSecSuccess
        })
    }

    private func current() -> [String: String] { // gọi khi đang giữ [lock]
        if let c = cache { return c }
        let c = load()
        if c == nil { failed = "Chưa đọc được tài khoản đã lưu trong Keychain — đăng nhập lại" }
        cache = c ?? [:]
        return cache!
    }

    subscript(k: String) -> String? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return current()[k]
        }
        set { set([k: newValue]) }
    }

    /// Ghi nhiều giá trị một lần; nil = xoá.
    func set(_ v: [String: String?]) {
        lock.lock()
        defer { lock.unlock() }
        let old = current()
        var c = old
        for (k, x) in v { c[k] = x }
        guard c != old else { return }
        cache = c
        if !save(c) { failed = "Không lưu được tài khoản vào Keychain — lần mở app sau phải đăng nhập lại" }
    }

    /// Lỗi Keychain chưa báo cho người dùng (đọc 1 lần là xoá).
    func takeFailure() -> String? {
        lock.lock()
        defer { lock.unlock() }
        defer { failed = nil }
        return failed
    }
}

typealias JSONMap = [String: Any]

enum AccountHTTP {
    struct Reply {
        let code: Int
        /// nil = máy chủ không trả về JSON.
        let json: JSONMap?
        var ok: Bool { (200..<300).contains(code) }
    }

    /// Không cookie, không bộ nhớ đệm → không có gì rơi ra đĩa.
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    static func send(_ method: String, _ url: String, body: Data? = nil, type: String? = nil, bearer: String? = nil,
                     timeout: TimeInterval = 20, offline: String) async throws -> Reply {
        guard let u = URL(string: url) else { throw AccountError(offline, reason: "network") }
        var r = URLRequest(url: u, timeoutInterval: timeout)
        r.httpMethod = method
        r.httpBody = body
        if let type { r.setValue(type, forHTTPHeaderField: "Content-Type") }
        if let bearer { r.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization") }
        do {
            let (d, h) = try await session.data(for: r)
            let text = d.isEmpty ? Data("{}".utf8) : d
            return Reply(code: (h as? HTTPURLResponse)?.statusCode ?? 0, json: (try? JSONSerialization.jsonObject(with: text)) as? JSONMap)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            // Lỗi của hệ thống có kèm địa chỉ (chứa token) → không chuyển tiếp
            throw AccountError(offline, reason: "network")
        }
    }

    private static let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    static func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: safe) ?? "" }
    static func form(_ p: [String: String]) -> String { p.sorted { $0.key < $1.key }.map { enc($0.key) + "=" + enc($0.value) }.joined(separator: "&") }

    /// Máy chủ có khi chép lại token trong câu báo lỗi → che đi.
    static func redact(_ s: String, _ secrets: [String?]) -> String {
        secrets.compactMap { $0 }.filter { $0.count >= 4 }.reduce(s) { $0.replacingOccurrences(of: $1, with: "…") }
    }

    /// "rtmps://máy:443/rtmp/KHOÁ?x=y" → ("rtmps://máy:443/rtmp", "KHOÁ?x=y").
    static func split(_ url: String) -> (server: String, key: String)? {
        let path = url.prefix { $0 != "?" }
        guard let i = path.lastIndex(of: "/"), path.contains("://") else { return nil }
        let server = String(url[..<i]), key = String(url[url.index(after: i)...])
        return key.isEmpty || server.hasSuffix(":/") || server.hasSuffix("/") ? nil : (server, key)
    }
}

/// Cho việc chạy lần lượt: tạo buổi và kết thúc buổi không chen nhau.
actor SerialGate {
    private var busy = false
    private var waiting = [CheckedContinuation<Void, Never>]()

    private func enter() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiting.append($0) }
    }
    private func leave() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }
    nonisolated func run<T>(_ f: () async throws -> T) async rethrows -> T {
        await enter()
        do {
            let r = try await f()
            await leave()
            return r
        } catch {
            await leave()
            throw error
        }
    }
}

/// Nơi phát live trực tiếp từ iPhone.
enum LivePlatform: String, CaseIterable, Identifiable {
    case facebook, youtube
    var id: String { rawValue }
    /// Chữ trên nút chọn: ghi rõ chế độ để khỏi phát nhầm nơi.
    var title: String { self == .facebook ? "Thi đấu · Facebook" : "Tập luyện · YouTube" }
    var short: String { self == .facebook ? "Facebook" : "YouTube" }

    /// Tên mặc định (giống Tab / Mac): Thi đấu "PPA VP OPEN <ngày>", Tập luyện "TẬP LUYỆN PPA OPEN <ngày>".
    var defaultTitle: String { self == .youtube ? "TẬP LUYỆN PPA OPEN {ngày}" : "PPA VP OPEN {ngày}" }

    /// Tên buổi live: trống → tên mặc định; {ngày} → ngày hôm nay (dd/MM/yyyy).
    func liveTitle(_ t: String, now: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "dd/MM/yyyy"
        let s = t.trimmingCharacters(in: .whitespacesAndNewlines)
        return (s.isEmpty ? defaultTitle : s).replacingOccurrences(of: "{ngày}", with: f.string(from: now))
            .replacingOccurrences(of: "{ngay}", with: f.string(from: now))
    }
}
