import Combine
import Foundation
import UIKit
import AuthenticationServices

/// Live trực tiếp từ iPhone lên Facebook (Fanpage) hoặc YouTube, không cần tablet / Mac:
/// đăng nhập, tạo buổi live, nối AppModel để đẩy hình 1080p 30 khung/giây, theo dõi, kết thúc.
/// Mọi hàm gọi từ luồng chính (giao diện); việc mạng chạy trong Task rồi quay về luồng chính để đổi trạng thái.
final class DirectLiveController: ObservableObject {
    enum Phase: Equatable { case idle, preparing, live, stopping }

    // Lựa chọn của người dùng (không bí mật → UserDefaults)
    @Published var platform: LivePlatform { didSet { defaults.set(platform.rawValue, forKey: "live.platform") } }
    @Published var titleFacebook: String { didSet { defaults.set(titleFacebook, forKey: "live.title.facebook") } }
    @Published var titleYouTube: String { didSet { defaults.set(titleYouTube, forKey: "live.title.youtube") } }
    /// Mbps: 4 / 6 / 8.
    @Published var bitrate: Int { didSet { defaults.set(bitrate, forKey: "live.bitrate") } }
    @Published var ytPrivacy: String { didSet { defaults.set(ytPrivacy, forKey: "live.ytPrivacy") } }
    @Published var fbPageId: String { didSet { defaults.set(fbPageId, forKey: "live.fbPage") } }
    static let bitrates = [4, 6, 8]

    // Tài khoản (token chỉ nằm trong Keychain, ở đây chỉ có tên để hiện)
    @Published private(set) var fbUser: String?
    @Published private(set) var fbExpired = false
    @Published private(set) var fbPages = [FacebookAPI.PageInfo]()
    /// Đang hiện trang đăng nhập Facebook (WKWebView trong bảng Live).
    @Published var showFacebookLogin = false
    @Published private(set) var ytChannel: String?
    @Published private(set) var ytHasClient = false
    @Published private(set) var ytClientId = ""
    /// Mã đang hiện để người dùng nhập ở google.com/device.
    @Published private(set) var ytCode: YouTubeAPI.UserCode?

    // Trạng thái
    /// Đang đăng nhập / đọc tài khoản.
    @Published private(set) var busy = false
    @Published private(set) var phase = Phase.idle
    @Published private(set) var stats = DirectLiveSession.Stats()
    @Published private(set) var error: String?
    /// Thông báo ngắn (đã kết thúc buổi live trên kênh…).
    @Published private(set) var notice: String?
    /// Tình trạng trên kênh YouTube: "đang lên kênh…", "đã lên kênh", "⚠ …"; rỗng = không có.
    @Published private(set) var airText = ""

    /// AppModel nối vào: bắt đầu đẩy hình tới [RTMPTarget] với bitrate (Mbps) đã chọn — ép 1080p 30 khung/giây.
    var begin: ((RTMPTarget, Int) -> DirectLiveSession?)?
    /// AppModel nối vào: ngừng đẩy hình, trả lại cài đặt quay thường.
    var end: (() -> Void)?

    var isOn: Bool { phase != .idle }
    var title: String {
        get { platform == .facebook ? titleFacebook : titleYouTube }
        set { if platform == .facebook { titleFacebook = newValue } else { titleYouTube = newValue } }
    }

    private enum Active {
        case youtube(String)
        case facebook(FacebookAPI.Live)
    }
    private var active: Active?
    let youtube: YouTubeAPI
    let facebook: FacebookAPI
    private let defaults: UserDefaults
    private let gate = SerialGate()
    private var session: DirectLiveSession?
    private var timer: Timer?
    private var login: Task<Void, Never>?
    private var watch: Task<Void, Never>?

    init(youtube: YouTubeAPI = YouTubeAPI(store: .keychain("youtube")), facebook: FacebookAPI = FacebookAPI(store: .keychain("facebook")),
         defaults: UserDefaults = .standard) {
        self.youtube = youtube
        self.facebook = facebook
        self.defaults = defaults
        platform = LivePlatform(rawValue: defaults.string(forKey: "live.platform") ?? "") ?? .facebook
        titleFacebook = defaults.string(forKey: "live.title.facebook") ?? ""
        titleYouTube = defaults.string(forKey: "live.title.youtube") ?? ""
        let b = defaults.integer(forKey: "live.bitrate")
        bitrate = Self.bitrates.contains(b) ? b : 6
        ytPrivacy = defaults.string(forKey: "live.ytPrivacy") ?? "public"
        fbPageId = defaults.string(forKey: "live.fbPage") ?? ""
    }

    /// Gọi 1 lần lúc mở app: đọc Keychain, sau đó dọn buổi live còn treo (app bị tắt ngang khi đang live).
    func startup() {
        sync()
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            await self?.cleanup()
        }
    }

    func sync() {
        ytHasClient = youtube.hasClient
        ytClientId = youtube.clientId
        ytChannel = youtube.loggedIn ? (youtube.channel.isEmpty ? "đã đăng nhập" : youtube.channel) : nil
        fbUser = facebook.loggedIn ? facebook.userName : nil
        fbExpired = facebook.loggedIn && !facebook.tokenValid
        fbPages = facebook.pages.map { .init(id: $0.id, name: $0.name) }
        if !fbPages.isEmpty, !fbPages.contains(where: { $0.id == fbPageId }) { fbPageId = fbPages[0].id }
        if let f = youtube.store.takeFailure() ?? facebook.store.takeFailure() { notice = f }
    }

    func clearError() { error = nil }

    // MARK: - Đăng nhập YouTube

    /// Lưu ứng dụng Google của người dùng. [secret] để trống + ID như cũ = giữ secret đang có.
    func setYouTubeClient(id: String, secret: String) -> Bool {
        guard !isOn else { return false }
        let i = id.trimmingCharacters(in: .whitespacesAndNewlines), s = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        error = nil
        if !i.hasSuffix(".apps.googleusercontent.com") {
            error = "Client ID phải kết thúc bằng .apps.googleusercontent.com"
            return false
        }
        if s.isEmpty {
            if i == youtube.clientId, youtube.hasClient { return true }
            error = "Nhập Client secret"
            return false
        }
        youtube.setClient(id: i, secret: s)
        sync()
        return true
    }

    /// Lấy mã, hiện mã ([ytCode]), chờ người dùng xác nhận ở google.com/device.
    func loginYouTube() {
        guard !isOn, login == nil else { return }
        busy = true
        error = nil
        login = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.youtubeLogin()
                AppLog.log("live", "đã đăng nhập YouTube")
            } catch {
                if !(error is CancellationError), !Task.isCancelled { self.error = AccountError.text(error) }
            }
            self.ytCode = nil
            self.busy = false
            self.login = nil
            self.sync()
        }
    }

    @MainActor
    private func youtubeLogin() async throws {
        let c = try await youtube.requestCode()
        try Task.checkCancellation()
        ytCode = c.shown
        var wait = Double(c.interval)
        while Date() < c.expires {
            try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            do {
                switch try await youtube.poll(c) {
                case .granted:
                    do { try await youtube.loadChannel() } catch { youtube.logout(); throw error }
                    return
                case .slower: wait += 5
                case .pending: break
                }
            } catch let e as AccountError where e.reason == "network" {}
        }
        throw AccountError("Mã đã hết hạn — bấm đăng nhập lại để lấy mã mới")
    }

    func cancelLogin() { login?.cancel() }

    func logoutYouTube() {
        guard !isOn else { return }
        login?.cancel()
        youtube.logout()
        error = nil
        AppLog.log("live", "đăng xuất YouTube")
        sync()
    }

    // MARK: - Đăng nhập Facebook

    /// Mã đối chiếu của lần đăng nhập Safari đang chờ kết quả.
    private var fbAppState: String?
    private var fbSafari: ASWebAuthenticationSession?
    private let fbAnchor = SafariAnchor()

    /// Đăng nhập Facebook bằng Safari: dùng chung phiên Facebook đã đăng nhập trong Safari, xong tự quay lại VarCam.
    func loginFacebook() {
        guard !isOn, !busy else { return }
        error = nil
        let state = UUID().uuidString
        guard let u = facebook.safariLoginURL(state: state) else { return loginFacebookWeb() }
        fbAppState = state
        let s = ASWebAuthenticationSession(url: u, callbackURLScheme: FacebookAPI.appScheme) { [weak self] url, err in
            DispatchQueue.main.async {
                guard let self else { return }
                self.fbSafari = nil
                if let url { self.handleOpenURL(url); return }
                self.fbAppState = nil
                if let e = err as? ASWebAuthenticationSessionError, e.code == .canceledLogin { return }
                self.error = "Không đăng nhập được qua Safari" + (err.map { ": \($0.localizedDescription)" } ?? "")
                    + ". Thử lại, hoặc bấm \"Đăng nhập bằng mật khẩu\"."
            }
        }
        s.presentationContextProvider = fbAnchor
        s.prefersEphemeralWebBrowserSession = false // dùng chung cookie Safari: đã đăng nhập Facebook trong Safari thì chỉ cần bấm Tiếp tục
        fbSafari = s
        if !s.start() {
            fbSafari = nil
            fbAppState = nil
            loginFacebookWeb()
        } else {
            AppLog.log("live", "mở Safari để đăng nhập Facebook")
        }
    }

    /// Đăng nhập bằng trang Facebook trong VarCam (số điện thoại / email + mật khẩu).
    func loginFacebookWeb() {
        guard !isOn, !busy else { return }
        error = nil
        fbSafari?.cancel()
        fbSafari = nil
        fbAppState = nil
        showFacebookLogin = true
    }

    /// App Facebook mở lại VarCam sau khi xác nhận. Trả về true nếu đúng là kết quả đăng nhập.
    @discardableResult
    func handleOpenURL(_ u: URL) -> Bool {
        guard let r = FacebookAPI.parse(appCallback: u, state: fbAppState ?? "") else { return false }
        guard fbAppState != nil else { return true } // không có lần đăng nhập nào đang chờ: bỏ qua
        fbAppState = nil
        AppLog.log("live", "Safari trả kết quả đăng nhập Facebook")
        facebookRedirect(r)
        return true
    }

    /// Trang đăng nhập Facebook trả về token (hoặc câu lỗi).
    func facebookRedirect(_ r: Result<FacebookAPI.Token, AccountError>) {
        showFacebookLogin = false
        switch r {
        case .failure(let e): error = e.message
        case .success(let t):
            busy = true
            login = Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    if try await self.facebook.completeLogin(t).isEmpty {
                        self.error = "Đăng nhập được nhưng chưa có trang nào được cấp quyền. Bấm Đăng nhập lại và chọn Fanpage ở bước \"Chọn trang\"."
                    }
                    AppLog.log("live", "đã đăng nhập Facebook")
                } catch {
                    if !(error is CancellationError) { self.error = AccountError.text(error) }
                }
                self.busy = false
                self.login = nil
                self.sync()
            }
        }
    }

    func logoutFacebook() {
        guard !isOn else { return }
        login?.cancel()
        facebook.logout()
        error = nil
        AppLog.log("live", "đăng xuất Facebook")
        sync()
    }

    // MARK: - Buổi live

    /// Bấm BẮT ĐẦU LIVE: tạo buổi live trên kênh / Fanpage, rồi AppModel đẩy hình.
    func start() {
        guard phase == .idle, login == nil else { return }
        let p = platform
        let name = p.liveTitle(title)
        let privacy = ytPrivacy, page = fbPageId
        let (gate, youtube, facebook) = (self.gate, self.youtube, self.facebook)
        error = nil
        notice = nil
        stats = DirectLiveSession.Stats()
        phase = .preparing
        AppLog.log("live", "tạo buổi live \(p.short)…")
        Task { @MainActor [weak self] in
            // Task riêng: bấm DỪNG giữa chừng không cắt ngang lời gọi đang tạo buổi (kẻo còn buổi live không ai quản)
            let work: Task<(Active, String, String), Error> = Task {
                switch p {
                case .youtube:
                    let b = try await gate.run { try await youtube.prepare(title: name, privacy: privacy) }
                    return (.youtube(b.id), b.server, b.key)
                case .facebook:
                    let l = try await gate.run { try await facebook.createLive(page: page, title: name) }
                    return (.facebook(l), l.server, l.key)
                }
            }
            let result: (Active, String, String)
            do {
                result = try await work.value
            } catch {
                guard let self else { return }
                let e = error as? AccountError
                AppLog.log("live", "⚠ không tạo được buổi live \(p.short): \(e?.reason.isEmpty == false ? e!.reason : "lỗi")")
                if self.phase == .preparing { self.error = AccountError.text(error) }
                self.phase = .idle
                self.sync()
                return
            }
            guard let self else { return }
            self.active = result.0
            // Người dùng đã bấm DỪNG trong lúc tạo → kết thúc luôn buổi vừa tạo
            guard self.phase == .preparing else {
                self.finishActive()
                self.phase = .idle
                return
            }
            guard let target = RTMPTarget(server: result.1, key: result.2), let s = self.begin?(target, self.bitrate) else {
                self.error = "Địa chỉ phát live không hợp lệ — thử lại"
                self.finishActive()
                self.phase = .idle
                return
            }
            self.session = s
            self.phase = .live
            AppLog.log("live", "đã tạo buổi live \(p.short), bắt đầu đẩy hình 1080p \(p == .youtube ? 60 : 30) khung/giây \(self.bitrate) Mbps")
            self.startTimer()
            if case .youtube(let id) = result.0 { self.watchYouTube(id) }
            self.sync()
        }
    }

    /// Bấm DỪNG LIVE (đã xác nhận): ngừng đẩy hình ngay, rồi kết thúc buổi trên kênh (lỗi mạng thì thử lại).
    func stop() {
        switch phase {
        case .idle, .stopping: return
        case .preparing:
            // Task đang tạo buổi sẽ thấy và tự kết thúc buổi vừa tạo
            phase = .stopping
            AppLog.log("live", "huỷ trong lúc đang tạo buổi live")
            return
        case .live: break
        }
        AppLog.log("live", "người dùng bấm DỪNG LIVE")
        timer?.invalidate()
        timer = nil
        session?.stop()
        session = nil
        end?()
        finishActive()
        phase = .idle
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
    }

    private func refresh() {
        guard let s = session else { return }
        let st = s.stats
        if st != stats { stats = st }
    }

    /// Kết thúc buổi trên kênh (chạy nền, thử lại tối đa 4 lần).
    private func finishActive() {
        guard let a = active else { return }
        active = nil
        watch?.cancel()
        watch = nil
        airText = ""
        switch a {
        case .youtube: youtube.markEnd()
        case .facebook: facebook.markEnd()
        }
        notice = "Đang kết thúc buổi live trên kênh…"
        let (gate, youtube, facebook) = (self.gate, self.youtube, self.facebook)
        Task { @MainActor [weak self] in
            for i in 1...4 {
                do {
                    try await gate.run {
                        switch a {
                        case .youtube(let id): try await youtube.end(id)
                        case .facebook(let l): try await facebook.endLive(l)
                        }
                    }
                    AppLog.log("live", "đã kết thúc buổi live trên kênh")
                    if self?.phase == .idle { self?.notice = "Đã kết thúc buổi live trên kênh" }
                    return
                } catch {
                    AppLog.log("live", "kết thúc buổi live lần \(i) chưa được")
                    if i == 4 {
                        self?.notice = "⚠ Chưa kết thúc được buổi live trên kênh: \(AccountError.text(error)) — lần mở app sau sẽ thử lại"
                    } else {
                        try? await Task.sleep(nanoseconds: UInt64(5_000_000_000 * i))
                    }
                }
            }
        }
    }

    /// YouTube: theo dõi tới khi thật sự lên kênh; 30 giây chưa lên thì tự yêu cầu lên sóng.
    private func watchYouTube(_ id: String) {
        airText = "đang lên kênh…"
        let youtube = self.youtube
        watch = Task { @MainActor [weak self] in
            let t0 = Date()
            while !Task.isCancelled {
                // nil = lỗi mạng lần này, bỏ qua
                let st: String?
                do { st = try await youtube.lifeCycle(id) ?? "complete" } catch { st = nil }
                if Task.isCancelled { return }
                let sec = Date().timeIntervalSince(t0)
                switch st {
                case "live":
                    if self?.airText != "đã lên kênh" { AppLog.log("live", "YouTube đã lên kênh sau \(Int(sec)) giây") }
                    self?.airText = "đã lên kênh"
                case "complete", "revoked": self?.airText = "⚠ buổi live đã bị kết thúc trên YouTube, bấm DỪNG rồi phát lại"
                case nil, "liveStarting": break
                default:
                    if sec >= 30 { try? await youtube.goLive(id) }
                    if Task.isCancelled { return }
                    if sec >= 60 { self?.airText = "⚠ YouTube chưa cho lên kênh" }
                }
                // Hết 5 phút vẫn chưa lên thì hỏi thưa lại (đỡ tốn lượt gọi trong ngày)
                let wait: Double = st == "live" || sec > 300 ? 60 : 5
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
        }
    }

    /// App từng bị tắt ngang khi live → đóng buổi còn treo.
    @MainActor
    private func cleanup() async {
        guard youtube.pendingId != nil || facebook.hasPending else { return }
        let (youtube, facebook) = (self.youtube, self.facebook)
        await gate.run {
            guard !isOn else { return }
            if youtube.loggedIn, let id = youtube.pendingId {
                youtube.markEnd()
                try? await youtube.end(id)
            }
        }
        await gate.run {
            guard !isOn else { return }
            facebook.markEnd()
            await facebook.endPending()
        }
    }

    /// Đồng hồ "hh:mm:ss" của buổi live.
    var clock: String {
        let s = stats.seconds
        return String(format: "%02d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
    }
}

/// Cửa sổ để Safari đăng nhập hiện lên trên.
final class SafariAnchor: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? scenes.first?.windows.first ?? ASPresentationAnchor()
    }
}
