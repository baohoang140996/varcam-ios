import Foundation

/// Gọi YouTube: đăng nhập bằng mã + Live Streaming API (port từ YouTube.swift của bản Mac / live/YouTubeApi.kt của Tab).
///
/// Người dùng dán Client ID + secret của ứng dụng Google loại "TVs and Limited Input devices" (1 lần, lưu Keychain).
/// Khoá luồng chỉ là đường gửi hình; muốn lên kênh thì mỗi lần live phải có 1 "buổi phát" (liveBroadcast) mới gắn vào
/// khoá đó. YouTube không tự tạo buổi phát khi dùng lại khoá → app tự tạo ở đây.
final class YouTubeAPI {
    static let scope = "https://www.googleapis.com/auth/youtube"
    /// Khoá riêng của iPhone: khác tên với khoá của tablet / Mac để các máy live cùng lúc không giành nhau 1 khoá.
    static let streamTitle = "VAR Pickleball (iPhone)"

    /// Phần được hiện lên màn hình.
    struct UserCode: Equatable {
        let code: String
        let url: URL
    }
    struct DeviceCode {
        let device: String
        let shown: UserCode
        let interval: Int
        let expires: Date
    }
    struct Broadcast {
        let id: String
        let server: String
        let key: String
    }
    enum Poll { case granted, pending, slower }

    let store: AccountStore
    private let oauth: String
    private let api: String
    private let now: () -> Date

    init(store: AccountStore, oauth: String = "https://oauth2.googleapis.com", api: String = "https://www.googleapis.com/youtube/v3",
         now: @escaping () -> Date = Date.init) {
        self.store = store
        self.oauth = oauth
        self.api = api
        self.now = now
    }

    var clientId: String { store["clientId"] ?? "" }
    private var clientSecret: String { store["clientSecret"] ?? "" }
    var hasClient: Bool { !clientId.isEmpty && !clientSecret.isEmpty }
    var loggedIn: Bool { store["refresh"] != nil }
    var channel: String { store["channel"] ?? "" }
    var pendingId: String? { store["pending"] }

    func setClient(id: String, secret: String) {
        if id != clientId || secret != clientSecret { logout() }
        store.set(["clientId": id, "clientSecret": secret])
    }

    /// Quên tài khoản (và khoá luồng của kênh cũ); giữ Client ID / secret.
    func logout() {
        store.set(["refresh": nil, "access": nil, "accessExp": nil, "channel": nil, "streamId": nil, "pending": nil, "pendingEnd": nil])
    }

    // MARK: Đăng nhập bằng mã

    func requestCode() async throws -> DeviceCode {
        let o = try await form("/device/code", ["client_id": clientId, "scope": Self.scope])
        guard let d = o["device_code"] as? String, let u = o["user_code"] as? String else { throw Self.odd }
        return DeviceCode(device: d, shown: UserCode(code: u, url: Self.page(o["verification_url"] as? String)),
                          interval: max(1, int(o["interval"]) ?? 5), expires: now().addingTimeInterval(Double(int(o["expires_in"]) ?? 1800)))
    }

    /// Chỉ mở trang https của Google.
    static func page(_ s: String?) -> URL {
        if let s, let u = URL(string: s), u.scheme == "https", let h = u.host, h == "google.com" || h.hasSuffix(".google.com") { return u }
        return URL(string: "https://www.google.com/device")!
    }

    /// Hỏi 1 lần xem người dùng đã xác nhận chưa.
    func poll(_ c: DeviceCode) async throws -> Poll {
        let o: JSONMap
        do {
            o = try await form("/token", ["client_id": clientId, "client_secret": clientSecret, "device_code": c.device,
                                          "grant_type": "urn:ietf:params:oauth:grant-type:device_code"])
        } catch let e as AccountError {
            switch e.reason {
            case "authorization_pending": return .pending
            case "slow_down": return .slower
            default: throw e
            }
        }
        guard let r = o["refresh_token"] as? String, !r.isEmpty else {
            throw AccountError("Google không trả về phiên đăng nhập lâu dài — thử lại")
        }
        // Có thể là kênh khác → quên khoá luồng + buổi phát của kênh cũ
        store.set(["streamId": nil, "pending": nil, "pendingEnd": nil, "channel": nil, "refresh": r])
        _ = try saveAccess(o, for: r)
        return .granted
    }

    private func saveAccess(_ o: JSONMap, for refresh: String) throws -> String {
        guard let t = o["access_token"] as? String else { throw Self.odd }
        if store["refresh"] == refresh { // chưa bị đăng xuất trong lúc chờ
            store.set(["access": t, "accessExp": String(now().timeIntervalSince1970 + Double((int(o["expires_in"]) ?? 3600) - 120))])
        }
        return t
    }

    private func token(force: Bool) async throws -> String {
        if !force, let t = store["access"], let e = store["accessExp"].flatMap(Double.init), e > now().timeIntervalSince1970 { return t }
        guard let r = store["refresh"] else { throw AccountError("Chưa đăng nhập YouTube — mở 📡 Live để đăng nhập", needsLogin: true) }
        do {
            return try saveAccess(try await form("/token", ["client_id": clientId, "client_secret": clientSecret,
                                                            "refresh_token": r, "grant_type": "refresh_token"]), for: r)
        } catch let e as AccountError where e.reason == "invalid_grant" {
            store.set(["refresh": nil, "access": nil])
            throw AccountError("Phiên đăng nhập YouTube đã hết hạn — đăng nhập lại", reason: e.reason, needsLogin: true)
        }
    }

    @discardableResult
    func loadChannel() async throws -> String {
        guard let i = items(try await call("GET", "channels?part=snippet&mine=true")).first else {
            throw AccountError("Tài khoản Google này chưa có kênh YouTube")
        }
        let n = (i["snippet"] as? JSONMap)?["title"] as? String ?? ""
        store["channel"] = n
        return n
    }

    // MARK: Buổi phát

    /// Khoá luồng riêng của app trên kênh (dùng lại mãi, không đụng khoá người dùng đang dùng trong Studio).
    private func stream() async throws -> Broadcast {
        func parse(_ s: JSONMap) throws -> Broadcast {
            let i = (s["cdn"] as? JSONMap)?["ingestionInfo"] as? JSONMap
            // Ưu tiên đường mã hoá, như địa chỉ mặc định của bản Mac
            guard let id = s["id"] as? String, let key = i?["streamName"] as? String,
                  let a = i?["rtmpsIngestionAddress"] as? String ?? i?["ingestionAddress"] as? String else { throw Self.odd }
            return Broadcast(id: id, server: a, key: key)
        }
        if let id = store["streamId"], let s = items(try await call("GET", "liveStreams?part=id,cdn&id=" + AccountHTTP.enc(id))).first {
            return try parse(s)
        }
        let mine = items(try await call("GET", "liveStreams?part=id,snippet,cdn&mine=true&maxResults=50"))
        let s: JSONMap
        if let old = mine.first(where: { ($0["snippet"] as? JSONMap)?["title"] as? String == Self.streamTitle }) { s = old } else {
            s = try await call("POST", "liveStreams?part=id,snippet,cdn,contentDetails", [
                "snippet": ["title": Self.streamTitle],
                "cdn": ["ingestionType": "rtmp", "resolution": "variable", "frameRate": "variable"],
                "contentDetails": ["isReusable": true],
            ])
        }
        let b = try parse(s)
        store["streamId"] = b.id
        return b
    }

    /// created / ready / testing / live / complete…; nil = không còn.
    func lifeCycle(_ id: String) async throws -> String? {
        let i = items(try await call("GET", "liveBroadcasts?part=status&id=" + AccountHTTP.enc(id))).first
        return i.map { ($0["status"] as? JSONMap)?["lifeCycleStatus"] as? String ?? "" }
    }

    /// Chuẩn bị 1 buổi phát: app bị tắt ngang khi đang live thì nối lại đúng buổi đó (người xem không phải đổi link),
    /// còn lại tạo buổi mới, tự lên sóng khi có hình.
    func prepare(title: String, privacy: String) async throws -> Broadcast {
        let s = try await stream()
        if let id = store["pending"] {
            if store["pendingEnd"] != nil { try await end(id) } else if let st = try await lifeCycle(id), st != "complete", st != "revoked" {
                return Broadcast(id: id, server: s.server, key: s.key)
            }
            store["pending"] = nil
        }
        let b = try await call("POST", "liveBroadcasts?part=id,snippet,status,contentDetails", [
            "snippet": ["title": Self.cleanTitle(title), "scheduledStartTime": ISO8601DateFormatter().string(from: now().addingTimeInterval(60))],
            "status": ["privacyStatus": privacy, "selfDeclaredMadeForKids": false],
            // Không bật tự dừng: YouTube sẽ đóng buổi phát nếu mạng sân mất quá 1 phút. App tự kết thúc khi bấm DỪNG.
            "contentDetails": ["enableAutoStart": true, "enableAutoStop": false, "enableDvr": true,
                               "monitorStream": ["enableMonitorStream": false]],
        ])
        guard let id = b["id"] as? String else { throw Self.odd }
        store.set(["pending": id, "pendingEnd": nil])
        do {
            _ = try await call("POST", "liveBroadcasts/bind?part=id,contentDetails&id=\(AccountHTTP.enc(id))&streamId=\(AccountHTTP.enc(s.id))")
        } catch {
            store["pendingEnd"] = "1"
            try? await end(id)
            throw error
        }
        return Broadcast(id: id, server: s.server, key: s.key)
    }

    /// Phòng khi tự lên sóng không chạy: yêu cầu lên sóng (chỉ được khi hình đã tới YouTube).
    func goLive(_ id: String) async throws {
        _ = try await call("POST", "liveBroadcasts/transition?part=status&broadcastStatus=live&id=" + AccountHTTP.enc(id))
    }

    /// Đánh dấu "người dùng đã dừng" trước khi gọi mạng: lỗi mạng thì lần sau dọn tiếp, không nối lại buổi cũ.
    func markEnd() { if store["pending"] != nil { store["pendingEnd"] = "1" } }

    /// Kết thúc buổi phát. Buổi chưa lên sóng lần nào thì xoá (để khỏi treo trong danh sách và giành luồng của buổi sau).
    func end(_ id: String) async throws {
        switch try await lifeCycle(id) {
        case nil, "complete", "revoked": break
        case "created", "ready", "testStarting": _ = try await call("DELETE", "liveBroadcasts?id=" + AccountHTTP.enc(id))
        default: _ = try await call("POST", "liveBroadcasts/transition?part=status&broadcastStatus=complete&id=" + AccountHTTP.enc(id))
        }
        if store["pending"] == id { store.set(["pending": nil, "pendingEnd": nil]) }
    }

    /// YouTube: tiêu đề ≤ 100 ký tự, không có < >.
    static func cleanTitle(_ t: String) -> String {
        let s = String(t.filter { $0 != "<" && $0 != ">" }.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
        return s.isEmpty ? "Live" : s
    }

    // MARK: HTTP

    private static let offline = "Không kết nối được YouTube — kiểm tra mạng"
    private static let odd = AccountError("YouTube trả lời lạ — thử lại")
    private func items(_ o: JSONMap) -> [JSONMap] { o["items"] as? [JSONMap] ?? [] }
    private func int(_ v: Any?) -> Int? { (v as? NSNumber)?.intValue ?? (v as? String).flatMap { Int($0) } }

    private func call(_ method: String, _ path: String, _ body: JSONMap? = nil) async throws -> JSONMap {
        let data = try body.map { try JSONSerialization.data(withJSONObject: $0) } ?? (method == "POST" ? Data() : nil)
        func go(_ force: Bool) async throws -> JSONMap {
            let t = try await token(force: force)
            let r = try await AccountHTTP.send(method, "\(api)/\(path)", body: data, type: data == nil ? nil : "application/json",
                                               bearer: t, offline: Self.offline)
            return try check(r, api: true, secrets: [t])
        }
        do { return try await go(false) } catch let e as AccountError where e.reason == "authError" { return try await go(true) }
    }

    private func form(_ path: String, _ p: [String: String]) async throws -> JSONMap {
        let r = try await AccountHTTP.send("POST", oauth + path, body: Data(AccountHTTP.form(p).utf8), type: "application/x-www-form-urlencoded",
                                           offline: Self.offline)
        return try check(r, api: false, secrets: [p["client_secret"], p["refresh_token"], p["device_code"]])
    }

    private func check(_ r: AccountHTTP.Reply, api: Bool, secrets: [String?]) throws -> JSONMap {
        let o = r.json ?? [:]
        if r.ok { return o }
        let err = o["error"] as? JSONMap
        let reason: String
        if api, r.code == 401 { reason = "authError" } else if let err {
            reason = (err["errors"] as? [JSONMap])?.first?["reason"] as? String ?? ""
        } else { reason = o["error"] as? String ?? o["error_code"] as? String ?? "" }
        let raw = AccountHTTP.redact((err?["message"] ?? o["error_description"]) as? String ?? "", secrets)
        let text: String
        switch reason {
        case "access_denied": text = "Google từ chối đăng nhập (bạn bấm Huỷ, hoặc tài khoản này không được phép dùng ứng dụng)"
        case "expired_token": text = "Mã đã hết hạn — lấy mã mới"
        case "invalid_client", "unauthorized_client":
            text = "Client ID / Client secret không đúng, hoặc loại ứng dụng không phải \"TVs and Limited Input devices\""
        case "authError": text = "Phiên đăng nhập YouTube không còn hiệu lực — đăng nhập lại"
        case "insufficientPermissions": text = "Chưa cho phép app quản lý YouTube — đăng nhập lại và tích đủ quyền"
        case "liveStreamingNotEnabled":
            text = "Kênh chưa bật phát trực tiếp. Vào studio.youtube.com → Tạo → Phát trực tiếp để bật (lần đầu có thể phải chờ 24 giờ)"
        case "livePermissionBlocked": text = "Kênh đang bị YouTube chặn phát trực tiếp"
        case "accessNotConfigured": text = "Chưa bật \"YouTube Data API v3\" trong Google Cloud"
        case "quotaExceeded": text = "Đã hết lượt gọi YouTube trong ngày — mai thử lại"
        case "userRequestsExceedRateLimit", "rateLimitExceeded": text = "Tạo buổi live quá nhanh — chờ ít phút rồi thử lại"
        default: text = "YouTube báo lỗi \(r.code): " + (!raw.isEmpty ? raw : !reason.isEmpty ? reason : "không rõ")
        }
        throw AccountError(text, reason: reason, needsLogin: reason == "authError" || reason == "insufficientPermissions")
    }
}
