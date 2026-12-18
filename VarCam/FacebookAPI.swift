import Foundation

/// Phát live lên Fanpage bằng tài khoản Facebook, không cần stream key (port từ Facebook.swift của bản Mac).
///
/// Đăng nhập: Facebook Login for Business (config_id) trong WKWebView, nhận token qua redirect https://localhost/varcheck-fb
/// (app bắt lại ngay, không tải trang đó — xem LiveSheet.swift). Cách này chỉ cần mã ứng dụng công khai.
/// Phát: POST /{page}/live_videos?status=LIVE_NOW → secure_stream_url. Dừng: POST /{video}?end_live_video=true.
/// Không đăng lại video sau live (người dùng 17/12: bỏ cho nhẹ app).
final class FacebookAPI {
    /// Mã công khai, nằm ngay trong địa chỉ trang đăng nhập (cùng ứng dụng với Tab / Mac).
    static let appId = "1945131299802945"
    static let configId = "1621211809221931"
    static let redirect = "https://localhost/varcheck-fb"
    /// Đăng nhập qua app Facebook (chuyển app): app Facebook trả kết quả về địa chỉ riêng của VarCam fb<mã ứng dụng>://authorize.
    /// Cần khai báo trong Info.plist (CFBundleURLTypes + LSApplicationQueriesSchemes fbauth2) và mã gói com.varcheck.varcam
    /// trong mục iOS của ứng dụng trên Meta for Developers.
    static let appScheme = "fb" + appId
    static let appRedirect = appScheme + "://authorize/"

    struct Page: Codable {
        let id: String
        let name: String
        let token: String
    }
    struct PageInfo: Identifiable, Equatable {
        let id: String
        let name: String
    }
    struct Token {
        let value: String
        /// 0 = không hết hạn.
        let seconds: Double
    }
    struct Live {
        let id: String
        let server: String
        let key: String
        fileprivate let token: String
    }
    private struct Pending: Codable {
        let live: String
        let page: String
        var end = false
    }

    let store: AccountStore
    private let graph: String
    private let dialog: String
    private let now: () -> Date

    init(store: AccountStore, graph: String = "https://graph.facebook.com/v21.0",
         dialog: String = "https://www.facebook.com/v21.0/dialog/oauth", now: @escaping () -> Date = Date.init) {
        self.store = store
        self.graph = graph
        self.dialog = dialog
        self.now = now
    }

    private func read<T: Decodable>(_ k: String) -> T? { store[k].flatMap { try? JSONDecoder().decode(T.self, from: Data($0.utf8)) } }
    private func text<T: Encodable>(_ v: T) -> String? { (try? JSONEncoder().encode(v)).map { String(decoding: $0, as: UTF8.self) } }

    var loggedIn: Bool { store["userToken"] != nil }
    var userName: String { store["userName"] ?? "Facebook" }
    var pages: [Page] { read("pages") ?? [] }
    /// Phiên còn dùng được (chừa 2 phút).
    var tokenValid: Bool {
        guard loggedIn else { return false }
        let e = store["userTokenExp"].flatMap(Double.init) ?? 0
        return e == 0 || now().timeIntervalSince1970 < e - 120
    }
    func logout() { store.set(["userToken": nil, "userTokenExp": nil, "userName": nil, "pages": nil, "pending": nil]) }

    // MARK: Đăng nhập

    func loginURL(state: String, display: String = "touch") -> URL? {
        URL(string: dialog + "?" + AccountHTTP.form(["client_id": Self.appId, "redirect_uri": Self.redirect, "response_type": "token",
                                                     "config_id": Self.configId, "display": display, "state": state]))
    }

    /// Mở app Facebook để xác nhận liên kết (cùng tham số như Facebook SDK dùng khi chuyển app).
    func appLoginURL(state: String) -> URL? {
        var c = URLComponents()
        c.scheme = "fbauth2"
        c.host = "authorize"
        c.queryItems = ["client_id": Self.appId, "redirect_uri": Self.appRedirect, "response_type": "token",
                        "config_id": Self.configId, "display": "touch", "sdk": "ios", "return_scopes": "true",
                        "fbapp_pres": "1", "state": state].sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        return c.url
    }

    /// App Facebook mở lại VarCam bằng fb<mã>://authorize… (nil = không phải địa chỉ đó).
    static func parse(appCallback u: URL, state: String) -> Result<Token, AccountError>? {
        guard u.scheme?.lowercased() == appScheme, u.host == "authorize", let c = URLComponents(url: u, resolvingAgainstBaseURL: false) else { return nil }
        func items(_ q: String?) -> [String: String] {
            var x = URLComponents()
            x.percentEncodedQuery = q?.replacingOccurrences(of: "+", with: "%20")
            return Dictionary((x.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        }
        let p = items(c.percentEncodedQuery).merging(items(c.percentEncodedFragment)) { _, f in f }
        if let t = p["access_token"], !t.isEmpty {
            guard p["state"] == nil || p["state"] == state else { return .failure(AccountError("Kết quả đăng nhập không khớp — bấm Đăng nhập lại.")) }
            return .success(Token(value: t, seconds: p["expires_in"].flatMap(Double.init) ?? 0))
        }
        let why = p["error_message"] ?? p["error_description"] ?? p["error_reason"] ?? p["error"]
        return .failure(AccountError(why.map { "Facebook báo: \($0)" } ?? "Bạn đã huỷ hoặc chưa cho phép quyền."))
    }

    /// Địa chỉ trang đang chuyển tới có phải là lúc Facebook trả kết quả không (nil = không phải).
    static func parse(redirect u: URL, state: String) -> Result<Token, AccountError>? {
        guard u.scheme == "https", u.host == "localhost", u.path == "/varcheck-fb", let c = URLComponents(url: u, resolvingAgainstBaseURL: false) else { return nil }
        // Token nằm sau dấu # (fragment); lỗi nằm ở query
        func items(_ q: String?) -> [String: String] {
            var x = URLComponents()
            x.percentEncodedQuery = q?.replacingOccurrences(of: "+", with: "%20")
            return Dictionary((x.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        }
        let f = items(c.percentEncodedFragment), q = items(c.percentEncodedQuery)
        guard let t = f["access_token"], !t.isEmpty, (f["state"] ?? q["state"]) == state else {
            let why = q["error_description"] ?? q["error_reason"] ?? f["error_description"]
            return .failure(AccountError(why.map { "Facebook báo: \($0)" } ?? "Bạn đã huỷ hoặc chưa cho phép quyền."))
        }
        return .success(Token(value: t, seconds: f["expires_in"].flatMap(Double.init) ?? 0))
    }

    /// Lưu token, đọc tên + danh sách trang (kèm token trang).
    @discardableResult
    func completeLogin(_ t: Token) async throws -> [Page] {
        let me = try await get("/me", ["fields": "name"], t.value)
        var out = [Page]()
        var p = ["fields": "id,name,access_token", "limit": "100"]
        while true {
            let r = try await get("/me/accounts", p, t.value)
            for o in r["data"] as? [JSONMap] ?? [] {
                guard let id = o["id"] as? String else { continue }
                out.append(Page(id: id, name: o["name"] as? String ?? id, token: o["access_token"] as? String ?? ""))
            }
            // Không mở thẳng địa chỉ "next" (chứa token), chỉ lấy vị trí trang sau
            guard let g = r["paging"] as? JSONMap, g["next"] != nil, let after = (g["cursors"] as? JSONMap)?["after"] as? String,
                  after != p["after"] else { break }
            p["after"] = after
        }
        try Task.checkCancellation()
        store.set(["userToken": t.value, "userTokenExp": String(t.seconds > 0 ? now().timeIntervalSince1970 + t.seconds : 0),
                   "userName": me["name"] as? String ?? "Facebook", "pages": text(out)])
        return out
    }

    // MARK: Buổi live

    /// Tạo buổi live trên trang, lên sóng ngay khi có hình.
    func createLive(page id: String, title: String) async throws -> Live {
        guard loggedIn else { throw AccountError("Chưa đăng nhập Facebook — bấm Đăng nhập Facebook", needsLogin: true) }
        guard tokenValid else { throw AccountError("Phiên Facebook hết hạn — đăng nhập lại", reason: "190", needsLogin: true) }
        guard let page = pages.first(where: { $0.id == id }) else {
            throw AccountError("Chưa chọn Fanpage, hoặc tài khoản đang đăng nhập không quản lý trang này — chọn trang khác hoặc đăng nhập lại", needsLogin: true)
        }
        guard !page.token.isEmpty else { throw AccountError("Thiếu quyền quản lý trang — đăng nhập lại và cho phép đủ quyền", needsLogin: true) }
        await endPending() // buổi trước chưa kết thúc được (mất mạng, app tắt ngang)
        var p = ["status": "LIVE_NOW"]
        if !title.isEmpty {
            p["title"] = title
            p["description"] = title
        }
        let r = try await post("/\(id)/live_videos", p, page.token)
        guard let live = r["id"] as? String, !live.isEmpty else { throw AccountError("Facebook không trả về buổi live") }
        store["pending"] = text(Pending(live: live, page: id))
        func url(_ o: JSONMap) -> String? { [o["secure_stream_url"], o["stream_url"]].compactMap { $0 as? String }.first { !$0.isEmpty } }
        do {
            var u = url(r)
            if u == nil { u = url(try await get("/\(live)", ["fields": "secure_stream_url,stream_url"], page.token)) }
            guard let u, let s = AccountHTTP.split(u) else { throw AccountError("Facebook không trả về địa chỉ phát live") }
            return Live(id: live, server: s.server, key: s.key, token: page.token)
        } catch {
            markEnd()
            await endPending()
            throw error
        }
    }

    func endLive(_ l: Live) async throws {
        _ = try await post("/\(l.id)", ["end_live_video": "true"], l.token)
        if let p: Pending = read("pending"), p.live == l.id { store["pending"] = nil }
    }

    var hasPending: Bool { store["pending"] != nil }
    func markEnd() {
        guard var p: Pending = read("pending") else { return }
        p.end = true
        store["pending"] = text(p)
    }
    /// Kết thúc buổi còn treo. Lỗi mạng thì để lần sau; lỗi khác (đã kết thúc, đã xoá) thì thôi.
    func endPending() async {
        guard let p: Pending = read("pending") else { return }
        if let t = pages.first(where: { $0.id == p.page })?.token, !t.isEmpty {
            do { _ = try await post("/\(p.live)", ["end_live_video": "true"], t) } catch {
                if (error as? AccountError)?.reason == "network" { return }
            }
        }
        store["pending"] = nil
    }

    // MARK: HTTP

    private func get(_ path: String, _ p: [String: String], _ token: String) async throws -> JSONMap {
        try await request("GET", graph + path, p, token)
    }
    private func post(_ path: String, _ p: [String: String], _ token: String) async throws -> JSONMap {
        try await request("POST", graph + path, p, token)
    }

    private func request(_ method: String, _ url: String, _ p: [String: String], _ token: String, timeout: TimeInterval = 15) async throws -> JSONMap {
        let q = AccountHTTP.form(p.merging(["access_token": token]) { a, _ in a })
        let isGet = method == "GET"
        let r = try await AccountHTTP.send(method, isGet ? url + "?" + q : url, body: isGet ? nil : Data(q.utf8),
                                           type: isGet ? nil : "application/x-www-form-urlencoded", timeout: timeout,
                                           offline: "Không kết nối được Facebook — kiểm tra mạng")
        guard let o = r.json else { throw AccountError("Facebook trả lời lạ (HTTP \(r.code))") }
        if let e = o["error"] as? JSONMap {
            let code = (e["code"] as? NSNumber)?.intValue ?? 0
            let user = e["error_user_msg"] as? String ?? ""
            let msg = AccountHTTP.redact(user.isEmpty ? e["message"] as? String ?? "Lỗi Facebook" : user, [token])
            throw AccountError(Self.friendly(code, msg), reason: String(code), needsLogin: [190, 102, 10, 200].contains(code))
        }
        guard r.ok else { throw AccountError("Facebook báo lỗi HTTP \(r.code)") }
        return o
    }

    private static func friendly(_ code: Int, _ msg: String) -> String {
        if code == 190 || code == 102 { return "Phiên đăng nhập Facebook đã hết hạn — đăng nhập lại" }
        if code == 10 || code == 200 || (code == 100 && msg.localizedCaseInsensitiveContains("permission")) {
            return "Facebook từ chối quyền phát live: \(msg)\n(Trang cần ≥100 người theo dõi và tài khoản tạo >60 ngày; bạn phải là quản trị viên trang.)"
        }
        return msg
    }
}
