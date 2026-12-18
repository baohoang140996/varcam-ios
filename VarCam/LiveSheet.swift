import SwiftUI
import UIKit
import WebKit

// Giao diện Live trực tiếp: nút 📡 Live + huy hiệu ● LIVE trên màn hình chính, bảng chọn nơi phát / tài khoản / bắt đầu – dừng,
// trang đăng nhập Facebook (WKWebView, bắt redirect https://localhost/varcheck-fb như bản Mac / Tab).

/// Nút mở bảng Live (màn hình chính). Đang live thì thành huy hiệu đỏ "● LIVE hh:mm:ss".
struct LiveButton: View {
    @ObservedObject var live: DirectLiveController
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            if live.isOn {
                HStack(spacing: 5) {
                    Circle().fill(Color.white).frame(width: 7, height: 7)
                    Text(live.phase == .live ? "LIVE \(live.clock)" : "LIVE …")
                        .font(.system(size: 12, weight: .heavy, design: .monospaced))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 10).frame(height: 36)
                .background(Capsule().fill(live.phase == .live && live.stats.onAir ? Color.varRed : Color.varRed.opacity(0.6)))
            } else {
                HStack(spacing: 5) {
                    Image(systemName: "dot.radiowaves.left.and.right")
                    Text("Live").font(.system(size: 13, weight: .bold))
                }
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.varText)
                .padding(.horizontal, 10).frame(height: 36)
                .background(Capsule().fill(Color.varBg.opacity(0.7)))
            }
        }
        .accessibilityLabel(live.isOn ? "Đang live trực tiếp" : "Live trực tiếp")
    }
}

/// Huy hiệu nhỏ "● LIVE" (màn hình tối).
struct LiveBadge: View {
    @ObservedObject var live: DirectLiveController

    var body: some View {
        if live.isOn {
            HStack(spacing: 5) {
                Circle().fill(Color.varRed).frame(width: 8, height: 8)
                Text(live.phase == .live ? "LIVE \(live.clock)" : "LIVE đang nối…")
                    .font(.system(size: 13, weight: .bold, design: .monospaced))
                    .foregroundColor(Color.varRed)
            }
        }
    }
}

/// Bảng Live trực tiếp: Thi đấu · Facebook hoặc Tập luyện · YouTube.
struct LiveSheet: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var live: DirectLiveController
    var onClose: () -> Void
    @State private var confirmStop = false
    @State private var editingClient = false
    @State private var clientId = ""
    @State private var clientSecret = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("LIVE TRỰC TIẾP").font(.system(size: 13, weight: .bold)).tracking(1.5).foregroundColor(.varMuted)
                    Text("Từ iPhone lên Facebook / YouTube — không cần tablet, Mac")
                        .font(.system(size: 12, weight: .semibold)).foregroundColor(.varGold)
                }
                Spacer()
                Button(action: onClose) {
                    Text(live.showFacebookLogin ? "Đóng" : "Xong")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.varGoldDark)
                        .padding(.horizontal, 16).frame(height: 38)
                        .background(Capsule().fill(Color.varGold))
                }
            }
            .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 8)
            Divider().background(Color.varStroke)
            if live.showFacebookLogin {
                FacebookLoginPanel(live: live)
            } else {
                ScrollView { form.padding(16) }
            }
        }
        .background(Color.varSurface.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .alert(isPresented: $confirmStop) {
            Alert(title: Text("Dừng live?"),
                  message: Text("Buổi live trên \(live.platform.short) sẽ kết thúc, người xem không xem tiếp được."),
                  primaryButton: .destructive(Text("DỪNG LIVE")) { live.stop() },
                  secondaryButton: .cancel(Text("Tiếp tục live")))
        }
        .onAppear { live.sync() }
    }

    // MARK: - Nội dung

    private var form: some View {
        VStack(alignment: .leading, spacing: 16) {
            section("NƠI PHÁT") {
                segmented(LivePlatform.allCases, selected: live.platform, label: { $0.title }) { p in
                    live.platform = p
                    live.clearError()
                }
                .disabled(live.isOn)
            }

            section(live.platform == .facebook ? "TÀI KHOẢN FACEBOOK" : "TÀI KHOẢN YOUTUBE") {
                if live.platform == .facebook { facebookAccount } else { youtubeAccount }
            }

            section("TÊN BUỔI LIVE") {
                TextField(live.platform.liveTitle(""), text: $live.title)
                    .textFieldStyle(.plain)
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.varSurface2))
                    .foregroundColor(.varText)
                    .disabled(live.isOn)
                hint("Để trống = tên mặc định ở trên. Viết {ngày} để chèn ngày hôm nay.")
            }

            if live.platform == .youtube && live.ytChannel != nil {
                section("AI XEM ĐƯỢC") {
                    segmented(["public", "unlisted", "private"], selected: live.ytPrivacy, label: { k in
                        k == "public" ? "Công khai" : k == "unlisted" ? "Không công khai" : "Riêng tư"
                    }) { live.ytPrivacy = $0 }
                    .disabled(live.isOn)
                }
            }

            section(live.platform == .youtube ? "CHẤT LƯỢNG · 1080p 60 khung/giây" : "CHẤT LƯỢNG · 1080p 30 khung/giây") {
                segmented(DirectLiveController.bitrates, selected: live.bitrate, label: { "\($0) Mbps" }) { live.bitrate = $0 }
                    .disabled(live.isOn)
                hint(live.platform == .youtube
                     ? "60 khung/giây nên chọn 8 Mbps cho nét (mạng yếu chọn 6). Lúc live camera chuyển 1080p 60 (tablet vẫn nhận hình như thường); dừng live là trả lại cài đặt cũ."
                     : "6 Mbps là vừa. Mạng 4G/Wi-Fi yếu chọn 4. Lúc live camera chuyển 1080p 30 khung/giây (tablet nhận 30 khung trong lúc live); dừng live là trả lại cài đặt cũ.")
            }

            if !model.settings.audio {
                note("⚠ Đang tắt tiếng mic (Cài đặt → Hình & tiếng) — buổi live sẽ không có tiếng.", .varAmber)
            }
            note("Giữ app VAR Cam mở trong lúc live: khoá máy hoặc chuyển app khác là iOS tắt camera, live bị ngắt. Nên cắm sạc, bật Không làm phiền. Màn hình tự tối sau \(Int(AppModel.autoDimSeconds)) giây không chạm (vẫn đang live).", .varMuted)

            status
            mainButton

            if let e = live.error { note("⚠ " + e, .varRed) }
            if let n = live.notice { note(n, n.hasPrefix("⚠") ? .varAmber : .varMuted) }
        }
    }

    private var status: some View {
        let s = live.stats
        let text: String
        let color: Color
        switch live.phase {
        case .idle: text = "Chưa live"; color = .varMuted
        case .preparing: text = "Đang tạo buổi live trên \(live.platform.short)…"; color = .varAmber
        case .stopping: text = "Đang huỷ…"; color = .varAmber
        case .live:
            if s.onAir {
                text = "ĐANG LIVE \(live.clock) · \(String(format: "%.1f", s.mbps)) Mbps · \(s.sentFps) khung/giây"
                    + (s.reconnects > 0 ? " · nối lại \(s.reconnects)" : "") + (s.drops > 0 ? " · bỏ đoạn \(s.drops)" : "")
                color = .varRed
            } else {
                text = s.state + (s.reconnects > 0 ? " (nối lại \(s.reconnects))" : "")
                color = .varAmber
            }
        }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Circle().fill(color).frame(width: 9, height: 9)
                Text(text).font(.system(size: 14, weight: .bold, design: .monospaced)).foregroundColor(color)
            }
            if !live.airText.isEmpty {
                Text("YouTube: " + live.airText).font(.system(size: 12)).foregroundColor(live.airText.hasPrefix("⚠") ? .varAmber : .varGreen)
            }
        }
    }

    private var canStart: Bool {
        guard live.phase == .idle, !live.busy else { return false }
        switch live.platform {
        case .facebook: return live.fbUser != nil && !live.fbExpired && !live.fbPageId.isEmpty
        case .youtube: return live.ytChannel != nil && live.ytCode == nil
        }
    }

    private var mainButton: some View {
        let on = live.isOn
        let label: String
        switch live.phase {
        case .idle: label = "BẮT ĐẦU LIVE"
        case .preparing: label = "ĐANG TẠO… (BẤM ĐỂ HUỶ)"
        case .stopping: label = "ĐANG HUỶ…"
        case .live: label = "DỪNG LIVE"
        }
        let enabled = on ? live.phase != .stopping : canStart
        return Button {
            switch live.phase {
            case .idle: live.start()
            case .preparing: live.stop()
            case .live: confirmStop = true
            case .stopping: break
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: on ? "stop.fill" : "dot.radiowaves.left.and.right")
                Text(label).font(.system(size: 18, weight: .heavy))
            }
            .foregroundColor(.white)
            .frame(maxWidth: .infinity, minHeight: 54)
            .background(RoundedRectangle(cornerRadius: 14).fill(on ? Color.varRed.opacity(0.85) : Color.varRed))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(on ? Color.white.opacity(0.6) : Color.clear, lineWidth: 2))
            .opacity(enabled ? 1 : 0.4)
        }
        .disabled(!enabled)
    }

    // MARK: - Facebook

    @ViewBuilder private var facebookAccount: some View {
        HStack(spacing: 8) {
            Text(live.fbUser.map { "Tài khoản: \($0)" } ?? "Chưa đăng nhập Facebook")
                .font(.system(size: 14, weight: .medium)).foregroundColor(.varText).lineLimit(1)
            Spacer()
            if live.busy { ProgressView() }
            smallButton(live.fbUser == nil ? "Đăng nhập Facebook" : "Đăng nhập lại") { live.loginFacebook() }
                .disabled(live.busy || live.isOn)
            if live.fbUser != nil {
                smallButton("Đăng xuất") { live.logoutFacebook() }.disabled(live.isOn)
            }
        }
        if live.fbExpired { note("⚠ Phiên Facebook hết hạn — bấm Đăng nhập lại.", .varAmber) }
        if !live.fbPages.isEmpty {
            HStack {
                Text("Fanpage").font(.system(size: 14)).foregroundColor(.varMuted)
                Spacer()
                Picker("Fanpage", selection: $live.fbPageId) {
                    ForEach(live.fbPages) { Text($0.name).tag($0.id) }
                }
                .pickerStyle(.menu)
                .disabled(live.isOn)
            }
            .padding(.horizontal, 12).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.varSurface2))
        } else if live.fbUser != nil {
            note("Chưa có Fanpage nào được cấp quyền — bấm Đăng nhập lại và chọn trang ở bước \"Chọn trang\".", .varAmber)
        }
        HStack {
            Spacer()
            Button("Đăng nhập bằng mật khẩu thay vì app Facebook") { live.loginFacebookWeb() }
                .font(.system(size: 12)).foregroundColor(.varMuted).disabled(live.busy || live.isOn)
        }
        hint("Bấm Đăng nhập Facebook sẽ mở app Facebook để xác nhận liên kết rồi tự quay lại VarCam (máy không có app Facebook thì mở trang đăng nhập). Bấm BẮT ĐẦU LIVE là tự tạo buổi live trên Fanpage và lên sóng ngay.")
    }

    // MARK: - YouTube

    @ViewBuilder private var youtubeAccount: some View {
        if let c = live.ytCode {
            ytCodeView(c)
        } else if editingClient || !live.ytHasClient {
            ytClientForm
        } else {
            HStack(spacing: 8) {
                Text(live.ytChannel.map { "Kênh: \($0)" } ?? "Chưa đăng nhập YouTube")
                    .font(.system(size: 14, weight: .medium)).foregroundColor(.varText).lineLimit(1)
                Spacer()
                if live.busy { ProgressView() }
                smallButton(live.ytChannel == nil ? "Đăng nhập YouTube" : "Đổi kênh") { live.loginYouTube() }
                    .disabled(live.busy || live.isOn)
                if live.ytChannel != nil {
                    smallButton("Đăng xuất") { live.logoutYouTube() }.disabled(live.isOn)
                }
            }
            hint("Bấm BẮT ĐẦU LIVE là app tự tạo buổi live mới trên kênh và lên sóng, bấm DỪNG LIVE là kết thúc. Không cần stream key. Ứng dụng Google ở chế độ Testing thì khoảng 7 ngày phải đăng nhập lại.")
            if !live.isOn {
                Button("Sửa Client ID") {
                    clientId = live.ytClientId
                    editingClient = true
                }
                .font(.system(size: 12)).foregroundColor(.varGold)
            }
        }
    }

    /// Nhập Client ID + secret của ứng dụng Google (1 lần, chỉ lưu trong Keychain của iPhone này).
    private var ytClientForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            hint("Làm 1 lần tại console.cloud.google.com: bật YouTube Data API v3, tạo OAuth client loại \"TVs and Limited Input devices\" (dùng lại ứng dụng của tablet / Mac cũng được). Dán 2 mã vào đây — chỉ lưu trong Keychain của iPhone này.")
            field(TextField("Client ID (….apps.googleusercontent.com)", text: $clientId))
            field(SecureField(live.ytHasClient ? "Client secret (để trống = giữ mã cũ)" : "Client secret", text: $clientSecret))
            HStack(spacing: 8) {
                smallButton("Tiếp tục") {
                    guard live.setYouTubeClient(id: clientId, secret: clientSecret) else { return }
                    clientSecret = ""
                    editingClient = false
                    live.loginYouTube()
                }
                if live.ytHasClient {
                    smallButton("Huỷ") {
                        clientSecret = ""
                        editingClient = false
                    }
                }
            }
        }
        .onAppear { if clientId.isEmpty { clientId = live.ytClientId } }
    }

    private func ytCodeView(_ c: YouTubeAPI.UserCode) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            hint("Bấm nút dưới: app chép mã và mở \((c.url.host ?? "").replacingOccurrences(of: "www.", with: "") + c.url.path) trong Safari. Dán mã, chọn đúng tài khoản và kênh rồi bấm Cho phép, sau đó quay lại VAR Cam — app tự nhận.")
            Text(c.code)
                .font(.system(size: 30, weight: .bold, design: .monospaced)).foregroundColor(.varGold)
                .frame(maxWidth: .infinity).padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.varBg))
            HStack(spacing: 8) {
                smallButton("Chép mã và mở Safari") {
                    UIPasteboard.general.string = c.code
                    UIApplication.shared.open(c.url)
                }
                smallButton("Huỷ") { live.cancelLogin() }
                ProgressView()
            }
        }
    }

    // MARK: - Phần tử nhỏ

    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 11, weight: .bold)).tracking(1).foregroundColor(.varMuted)
            content()
        }
    }

    private func hint(_ s: String) -> some View {
        Text(s).font(.system(size: 12)).foregroundColor(.varMuted).fixedSize(horizontal: false, vertical: true)
    }

    private func note(_ s: String, _ color: Color) -> some View {
        Text(s).font(.system(size: 12, weight: .medium)).foregroundColor(color).fixedSize(horizontal: false, vertical: true)
    }

    private func field<F: View>(_ f: F) -> some View {
        f.textFieldStyle(.plain)
            .autocapitalization(.none)
            .disableAutocorrection(true)
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.varSurface2))
            .foregroundColor(.varText)
    }

    private func smallButton(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.varText)
                .lineLimit(1)
                .padding(.horizontal, 12).frame(height: 34)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.varSurface2))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.varStroke, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func segmented<T: Hashable>(_ items: [T], selected: T, label: @escaping (T) -> String,
                                        pick: @escaping (T) -> Void) -> some View {
        HStack(spacing: 6) {
            ForEach(items, id: \.self) { item in
                let on = item == selected
                Button { pick(item) } label: {
                    Text(label(item))
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .padding(.horizontal, 2)
                        .foregroundColor(on ? .varGold : .varText)
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .background(RoundedRectangle(cornerRadius: 10).fill(on ? Color.varGoldDark : Color.varSurface2))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(on ? Color.varGold.opacity(0.7) : Color.varStroke, lineWidth: 1))
                }
            }
        }
    }
}

// MARK: - Đăng nhập Facebook

/// Trang đăng nhập Facebook trong app. Không giữ cookie: mỗi lần mở là đăng nhập mới, đóng là quên.
struct FacebookLoginPanel: View {
    @ObservedObject var live: DirectLiveController
    @State private var state = UUID().uuidString
    @State private var host = ""
    @State private var loading = true
    @State private var failed = false
    /// Đang ở trang Google (bấm "Tiếp tục với Google"): Google không cho đăng nhập trong cửa sổ nhúng.
    @State private var google = false
    @State private var reload = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                // Tên máy chủ đang mở, để người dùng kiểm tra trước khi gõ mật khẩu
                Text(host.isEmpty ? "đang mở…" : host).font(.system(size: 12)).foregroundColor(.varMuted).lineLimit(1)
                Spacer()
                if loading { ProgressView() }
                Button("Huỷ") { live.showFacebookLogin = false }.font(.system(size: 13, weight: .semibold)).foregroundColor(.varGold)
            }
            if failed {
                HStack {
                    Text("⚠ Không mở được trang Facebook — kiểm tra mạng.").font(.system(size: 12)).foregroundColor(.varRed)
                    Button("Thử lại") { reload += 1 }.font(.system(size: 13, weight: .semibold)).foregroundColor(.varGold)
                }
            }
            if google {
                HStack(alignment: .top) {
                    Text("⚠ Google không cho đăng nhập trong app. Bấm \"Về trang Facebook\" rồi đăng nhập bằng SỐ ĐIỆN THOẠI / EMAIL + MẬT KHẨU Facebook.")
                        .font(.system(size: 12)).foregroundColor(.varAmber).fixedSize(horizontal: false, vertical: true)
                    Button("Về trang Facebook") { reload += 1 }.font(.system(size: 13, weight: .semibold)).foregroundColor(.varGold)
                }
            }
            FacebookWebView(url: live.facebook.loginURL(state: state), state: state, reload: reload,
                            onStatus: { h, l, f, g in
                                host = h
                                loading = l
                                failed = f
                                google = g
                            },
                            onResult: { live.facebookRedirect($0) })
                .clipShape(RoundedRectangle(cornerRadius: 10))
        }
        .padding(12)
    }
}

/// WKWebView mở trang đăng nhập; thấy chuyển tới https://localhost/varcheck-fb thì chặn lại, đọc token, không tải trang đó.
struct FacebookWebView: UIViewRepresentable {
    let url: URL?
    let state: String
    let reload: Int
    /// (máy chủ đang mở, đang tải, lỗi mạng, đang ở trang Google)
    let onStatus: (String, Bool, Bool, Bool) -> Void
    let onResult: (Result<FacebookAPI.Token, AccountError>) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let c = WKWebViewConfiguration()
        c.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: c)
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        web.isOpaque = false
        web.backgroundColor = .black
        context.coordinator.loaded = reload
        if let url { web.load(URLRequest(url: url)) }
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        context.coordinator.parent = self
        if reload != context.coordinator.loaded, let url {
            context.coordinator.loaded = reload
            context.coordinator.failed = false
            web.load(URLRequest(url: url))
        }
    }

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        coordinator.done = true
        web.stopLoading()
        web.navigationDelegate = nil
        web.uiDelegate = nil
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var parent: FacebookWebView
        var loaded = 0
        var done = false
        var host = ""
        var loading = true
        var failed = false
        var google = false

        init(_ p: FacebookWebView) { parent = p }

        private func report() {
            let (h, l, f, g) = (host, loading, failed, google)
            let cb = parent.onStatus
            DispatchQueue.main.async { cb(h, l, f, g) }
        }

        func webView(_ w: WKWebView, decidePolicyFor a: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let u = a.request.url, let r = FacebookAPI.parse(redirect: u, state: parent.state) else { return decisionHandler(.allow) }
            decisionHandler(.cancel)
            guard !done else { return }
            done = true
            let cb = parent.onResult
            DispatchQueue.main.async { cb(r) }
        }
        /// Trang muốn mở cửa sổ mới → mở ngay tại đây.
        func webView(_ w: WKWebView, createWebViewWith c: WKWebViewConfiguration, for a: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            w.load(a.request)
            return nil
        }
        func webView(_ w: WKWebView, didStartProvisionalNavigation n: WKNavigation!) {
            loading = true
            report()
        }
        func webView(_ w: WKWebView, didCommit n: WKNavigation!) {
            host = (w.url?.scheme == "https" ? "🔒 " : "⚠ ") + (w.url?.host ?? "")
            let h = w.url?.host ?? ""
            google = h == "google.com" || h.hasSuffix(".google.com")
            failed = false
            report()
        }
        func webView(_ w: WKWebView, didFinish n: WKNavigation!) {
            loading = false
            report()
        }
        func webView(_ w: WKWebView, didFail n: WKNavigation!, withError e: Error) { fail(e) }
        func webView(_ w: WKWebView, didFailProvisionalNavigation n: WKNavigation!, withError e: Error) { fail(e) }
        private func fail(_ e: Error) {
            let c = e as NSError
            loading = false
            // Tự chuyển trang hoặc mình vừa chặn redirect → không phải lỗi
            if !(c.domain == NSURLErrorDomain && c.code == NSURLErrorCancelled || c.domain == "WebKitErrorDomain" && c.code == 102) {
                failed = true
            }
            report()
        }
    }
}
