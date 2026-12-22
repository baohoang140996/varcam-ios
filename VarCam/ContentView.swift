import SwiftUI

// Bộ màu giống app VAR Pickleball trên tablet
extension Color {
    static let varBg = Color(red: 0.039, green: 0.051, blue: 0.071)
    static let varSurface = Color(red: 0.067, green: 0.086, blue: 0.114)
    static let varSurface2 = Color(red: 0.094, green: 0.125, blue: 0.165)
    static let varStroke = Color(red: 0.145, green: 0.188, blue: 0.251)
    static let varText = Color(red: 0.914, green: 0.933, blue: 0.957)
    static let varMuted = Color(red: 0.549, green: 0.600, blue: 0.663)
    static let varGold = Color(red: 0.957, green: 0.718, blue: 0.251)
    static let varGoldDark = Color(red: 0.180, green: 0.145, blue: 0.059)
    static let varRed = Color(red: 0.898, green: 0.282, blue: 0.302)
    static let varGreen = Color(red: 0.204, green: 0.827, blue: 0.600)
    static let varAmber = Color(red: 0.961, green: 0.647, blue: 0.141)
}

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @State private var showSettings = false
    /// Bảng Live trực tiếp (Facebook / YouTube từ iPhone).
    @State private var showLive = false
    /// Thẻ địa chỉ đầy đủ (hướng dẫn kết nối). nil = tự động: mở khi chưa có tablet, gọn khi đang phát.
    @State private var infoExpanded: Bool? = nil

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CameraPreview(model: model).ignoresSafeArea()
            if model.settings.grid { GridOverlay(style: model.settings.gridKind).ignoresSafeArea().allowsHitTesting(false) }

            // Giao diện gọn: chỉ 1 thẻ nhỏ mỗi góc, để thấy gần hết hình
            VStack(spacing: 6) {
                HStack(alignment: .top, spacing: 6) {
                    statusPill
                    Spacer()
                    // Chừa góc trên bên phải cho dòng giờ trong hình
                    HStack(alignment: .top, spacing: 6) {
                        stats
                        // Live trực tiếp lên Facebook / YouTube (đang live: huy hiệu đỏ ● LIVE)
                        LiveButton(live: model.live) { showLive = true }
                        // Xoay hình 180° (iPhone gắn ngược / đang khoá xoay màn hình)
                        Button { model.toggleRotate() } label: {
                            Image(systemName: "rotate.right")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(model.settings.rotated ? .varGoldDark : .varText)
                                .frame(width: 36, height: 36)
                                .background(Circle().fill(model.settings.rotated ? Color.varGold : Color.varBg.opacity(0.7)))
                        }
                        .accessibilityLabel("Xoay hình 180 độ")
                        iconButton(showSettings ? "xmark" : "gearshape.fill") {
                            withAnimation(.easeOut(duration: 0.2)) { showSettings.toggle() }
                        }
                    }
                    .padding(.top, model.settings.showClock ? 34 : 0)
                }
                warnings
                Spacer()
                HStack(alignment: .bottom, spacing: 6) {
                    addressCard
                    Spacer()
                    controls
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            if showSettings {
                // Chạm ra ngoài bảng để đóng
                Color.black.opacity(0.35)
                    .ignoresSafeArea()
                    .onTapGesture { withAnimation(.easeOut(duration: 0.2)) { showSettings = false } }
                HStack {
                    Spacer()
                    SettingsPanel(onClose: { withAnimation(.easeOut(duration: 0.2)) { showSettings = false } })
                        .frame(width: 360)
                        .transition(.move(edge: .trailing))
                }
                .padding([.top, .trailing, .bottom], 12)
            }

            if model.dimmed { dimOverlay }
        }
        // Mọi lần chạm (kể cả bấm nút, chụm zoom) → tính lại giờ tự tắt màn hình
        // Lúc mở Cài đặt: tắt cử chỉ này (DragGesture khoảng cách 0 ở gốc chặn cuộn ScrollView trên iOS 17–18: iPhone 11 không kéo
        // xuống được) — chỉ giữ cử chỉ của các nút/thanh cuộn bên trong; vẫn tính giờ tự tắt màn hình bằng hẹn giờ bên dưới.
        .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in model.poke() }, including: showSettings ? .subviews : .all)
        .onReceive(Timer.publish(every: 5, on: .main, in: .common).autoconnect()) { _ in if showSettings || showLive { model.poke() } }
        .sheet(isPresented: $showLive) {
            LiveSheet(live: model.live, onClose: { showLive = false }).environmentObject(model)
        }
        .statusBarHidden(true)
        .preferredColorScheme(.dark)
    }

    // MARK: - Thanh trên

    private var statusPill: some View {
        let live = !model.watchers.isEmpty
        let text: String
        let color: Color
        if model.permissionDenied {
            text = "Chưa cho phép Camera"; color = .varRed
        } else if !model.listening {
            text = "Đang mở máy chủ…"; color = .varAmber
        } else if live {
            text = model.watchers.count == 1 ? "ĐANG PHÁT" : "ĐANG PHÁT · \(model.watchers.count) tablet"
            color = .varGreen
        } else {
            text = "Chờ tablet"; color = .varAmber
        }
        // Gộp nhãn VAR CAM + trạng thái vào 1 thẻ nhỏ
        return HStack(spacing: 6) {
            Text("VAR")
                .font(.system(size: 11, weight: .heavy))
                .foregroundColor(Color.varGoldDark)
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.varGold))
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(.system(size: 12, weight: .semibold)).foregroundColor(.varText).lineLimit(1)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(Capsule().fill(Color.varBg.opacity(0.7)))
        .overlay(Capsule().stroke(color.opacity(0.5), lineWidth: 1))
    }

    private var stats: some View {
        HStack(spacing: 4) {
            chip("\(model.fps) fps")
            chip(String(format: "%.1f Mbps", model.mbps))
            if model.battery >= 0 {
                chip("\(model.charging ? "⚡︎" : "")\(Int(model.battery * 100))%",
                     color: model.battery < 0.2 && !model.charging ? .varRed : .varText)
            }
            if model.thermal == .serious || model.thermal == .critical {
                chip("Máy nóng", color: .varRed)
            } else if model.heat > 0 {
                chip("Ngoài trời", color: .varAmber)
            }
        }
    }

    @ViewBuilder private var warnings: some View {
        VStack(spacing: 6) {
            if model.permissionDenied {
                banner("Vào Cài đặt → VAR Cam → bật Camera và Micro, rồi mở lại app.", .varRed)
            }
            if let e = model.cameraError { banner(e, .varAmber) }
            if let e = model.serverError, !model.listening { banner(e, .varRed) }
            if model.thermal == .critical {
                banner("iPhone QUÁ NÓNG — app vẫn giữ nguyên thông số đã đặt, nhưng iOS có thể tự tắt camera. Kiểm tra sò lạnh, che nắng.", .varRed)
            } else if model.thermal == .serious {
                banner("iPhone đang nóng — vẫn giữ nguyên thông số đã đặt. Kiểm tra sò lạnh.", .varAmber)
            }
            if model.ips.isEmpty {
                banner("iPhone chưa vào Wi-Fi. Kết nối cùng Wi-Fi với tablet (hoặc bật Điểm truy cập cá nhân).", .varAmber)
            }
        }
        .frame(maxWidth: 520)
    }

    // MARK: - Dưới

    /// Mặc định: chưa có tablet → thẻ đầy đủ (hướng dẫn); đang phát → 1 dòng gọn. Chạm để đổi.
    private var showFullInfo: Bool { infoExpanded ?? model.watchers.isEmpty }

    @ViewBuilder private var addressCard: some View {
        if showFullInfo { fullAddressCard } else { compactAddressCard }
    }

    private var compactAddressCard: some View {
        let url = model.streamURLs.first.map { $0.replacingOccurrences(of: "rtsp://", with: "") } ?? "chưa có Wi-Fi"
        let audio = model.hasAudio && model.settings.audio
        return HStack(spacing: 6) {
            Text(model.settings.name).font(.system(size: 12, weight: .semibold)).foregroundColor(.varText).lineLimit(1)
            Text(url).font(.system(size: 11, weight: .medium, design: .monospaced)).foregroundColor(.varGold).lineLimit(1)
            Text("\(model.activeFps)fps · \(model.settings.bitrateMbps)M")
                .font(.system(size: 11, design: .monospaced)).foregroundColor(.varMuted)
            Image(systemName: audio ? "speaker.wave.2.fill" : "speaker.slash.fill")
                .font(.system(size: 10)).foregroundColor(.varMuted)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Capsule().fill(Color.varBg.opacity(0.7)))
        .contentShape(Capsule())
        .onTapGesture { withAnimation(.easeOut(duration: 0.15)) { infoExpanded = true } }
    }

    private var fullAddressCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("TRÊN TABLET: Thêm camera → iPhone → Tìm")
                .font(.system(size: 11, weight: .bold)).tracking(0.8)
                .foregroundColor(.varMuted)
            HStack(spacing: 10) {
                Text(model.settings.name)
                    .font(.system(size: 15, weight: .semibold)).foregroundColor(.varText)
                Text("Tablet điều khiển được")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.varGoldDark)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(Color.varGold))
            }
            ForEach(model.streamURLs, id: \.self) { url in
                Text(url)
                    .font(.system(size: 14, weight: .medium, design: .monospaced))
                    .foregroundColor(.varGold)
            }
            Text("\(model.activeSize) · \(model.activeFps) khung/giây · \(model.settings.bitrateMbps) Mbps · \(model.hasAudio && model.settings.audio ? "có tiếng" : "không tiếng")")
                .font(.system(size: 12)).foregroundColor(.varMuted)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.varBg.opacity(0.8)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.varStroke, lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onTapGesture { withAnimation(.easeOut(duration: 0.15)) { infoExpanded = false } }
    }

    private var controls: some View {
        HStack(spacing: 6) {
            if model.zoom > 1.01 {
                Button { model.setZoom(1) } label: {
                    Text(String(format: "%.1f×", model.zoom))
                        .font(.system(size: 13, weight: .bold)).foregroundColor(.varGold)
                        .frame(width: 52, height: 40)
                        .background(Capsule().fill(Color.varBg.opacity(0.75)))
                }
            }
            // Khoá nét & sáng: chỉ biểu tượng; đang khoá thì nền vàng + chữ "KHOÁ"
            Button { model.toggleLock() } label: {
                HStack(spacing: 5) {
                    Image(systemName: model.locked ? "lock.fill" : "lock.open")
                    if model.locked { Text("KHOÁ").font(.system(size: 12, weight: .bold)) }
                }
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(model.locked ? .varGoldDark : .varText)
                .padding(.horizontal, model.locked ? 12 : 0)
                .frame(minWidth: 40, minHeight: 40)
                .background(Capsule().fill(model.locked ? Color.varGold : Color.varBg.opacity(0.75)))
            }
            .accessibilityLabel(model.locked ? "Đã khoá nét và sáng" : "Khoá nét và sáng")
            Button { model.dimmed = true } label: {
                Image(systemName: "moon.fill")
                    .font(.system(size: 15, weight: .semibold)).foregroundColor(.varText)
                    .frame(width: 40, height: 40)
                    .background(Circle().fill(Color.varBg.opacity(0.75)))
            }
            .accessibilityLabel("Tắt màn hình")
        }
    }

    private var dimOverlay: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Circle().fill(model.watchers.isEmpty ? Color.varAmber : Color.varGreen).frame(width: 8, height: 8)
                    Text(model.watchers.isEmpty ? "VAR Cam đang chờ tablet" : "VAR Cam đang phát")
                        .font(.system(size: 14, weight: .semibold))
                }
                LiveBadge(live: model.live)
                Text("Màn hình tối để đỡ nóng và tốn pin (tự tắt sau \(Int(AppModel.autoDimSeconds)) giây không chạm) · chạm để mở lại")
                    .font(.system(size: 12))
            }
            .foregroundColor(Color.white.opacity(0.35))
        }
        .contentShape(Rectangle())
        .onTapGesture { model.dimmed = false }
    }

    // MARK: - Phần tử nhỏ

    private func chip(_ s: String, color: Color = .varText) -> some View {
        Text(s)
            .font(.system(size: 11, weight: .semibold, design: .monospaced))
            .foregroundColor(color)
            .padding(.horizontal, 7).padding(.vertical, 5)
            .background(Capsule().fill(Color.varBg.opacity(0.7)))
    }

    private func banner(_ s: String, _ color: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundColor(color)
            Text(s).font(.system(size: 12)).foregroundColor(.varText)
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.varBg.opacity(0.85)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(color.opacity(0.6), lineWidth: 1))
    }

    private func iconButton(_ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.varText)
                .frame(width: 36, height: 36)
                .background(Circle().fill(Color.varBg.opacity(0.7)))
        }
    }
}

/// Lưới căn vạch sân (kiểu chọn trong Cài đặt) + dấu giữa. Viền tối mờ dưới nét trắng để nhìn rõ cả trên sân nắng.
struct GridOverlay: View {
    var style: GridStyle = .thirds

    var body: some View {
        GeometryReader { g in
            let path = Path { p in
                let w = g.size.width, h = g.size.height
                for (a, b) in style.segments {
                    p.move(to: CGPoint(x: a.x * w, y: a.y * h)); p.addLine(to: CGPoint(x: b.x * w, y: b.y * h))
                }
                p.move(to: CGPoint(x: w / 2 - 14, y: h / 2)); p.addLine(to: CGPoint(x: w / 2 + 14, y: h / 2))
                p.move(to: CGPoint(x: w / 2, y: h / 2 - 14)); p.addLine(to: CGPoint(x: w / 2, y: h / 2 + 14))
            }
            ZStack {
                path.stroke(Color.black.opacity(style.dense ? 0.2 : 0.3), lineWidth: 2)
                path.stroke(Color.white.opacity(style.dense ? 0.38 : 0.5), lineWidth: 1)
            }
        }
    }
}

struct SettingsPanel: View {
    @EnvironmentObject var model: AppModel
    var onClose: () -> Void = {}
    @State private var name = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("CÀI ĐẶT")
                        .font(.system(size: 13, weight: .bold)).tracking(1.5)
                        .foregroundColor(.varMuted)
                    Text("VarCam \(AppModel.version)")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.varGold)
                }
                Spacer()
                Button(action: onClose) {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark")
                        Text("Xong")
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.varGoldDark)
                    .padding(.horizontal, 16).frame(height: 38)
                    .background(Capsule().fill(Color.varGold))
                }
            }
            .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 8)
            Divider().background(Color.varStroke)
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                section("TÊN HIỆN TRÊN TABLET") {
                    TextField("VAR Cam iPhone", text: $name, onCommit: {
                        let n = name.trimmingCharacters(in: .whitespaces)
                        model.update { $0.name = n.isEmpty ? "VAR Cam iPhone" : String(n.prefix(40)) }
                    })
                    .textFieldStyle(.plain)
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.varSurface2))
                    .foregroundColor(.varText)
                    // Đặt nhanh khi dùng 2 iPhone (tên phải khác nhau để tablet phân biệt)
                    segmented(["iPhone chính", "iPhone phụ"], selected: model.settings.name, label: { $0 }) { n in
                        name = n
                        model.update { $0.name = n }
                    }
                    hint("Dùng 2 iPhone: chọn \"iPhone chính\" cho máy quay chính, \"iPhone phụ\" cho máy còn lại.")
                }

                if model.lenses.count > 1 {
                    section("ỐNG KÍNH") {
                        segmented(model.lenses, selected: model.settings.lens, label: { $0.label }) { l in
                            model.update { $0.lens = l }
                        }
                    }
                }

                hint("VarCam bản \(AppModel.build) · hỗ trợ tới 4K và 120 khung/giây (tuỳ iPhone)")

                section("ĐỘ PHÂN GIẢI") {
                    segmented(Resolution.allCases.filter { model.caps[$0] != nil }, selected: model.settings.resolution, label: { $0.label }) { r in
                        model.update { $0.resolution = r }
                    }
                    hint("Chỉ hiện độ phân giải máy này quay được. 4K nét nhất khi phóng to VAR nhưng máy nóng và tablet giải mã nặng hơn.")
                }

                section("KHUNG / GIÂY") {
                    segmented(model.caps[model.settings.resolution] ?? [30, 60], selected: model.settings.fps, label: { "\($0)" }) { f in
                        model.update { $0.fps = f }
                    }
                    hint("Chỉ hiện mức máy này quay được ở độ phân giải đã chọn. Check VAR trên tablet chạy đúng số khung/giây này: 120 xem chậm mượt nhất (dưới đèn sân có thể nháy sáng), 60 cân bằng. Máy nóng thì hạ về 30.")
                }

                section("CHẤT LƯỢNG (BITRATE)") {
                    segmented([6, 8, 10, 14, 20, 30], selected: model.settings.bitrateMbps, label: { "\($0)" }) { b in
                        model.update { $0.bitrateMbps = b }
                    }
                    hint("Mbps. 1080p: 8–14. 4K: 20–30 (Wi-Fi phải khoẻ). Live tổng trên tablet tự nén lại theo mức đã chọn ở tablet.")
                }

                section("ÁNH SÁNG SÂN") {
                    segmented(Lighting.allCases, selected: model.settings.light, label: { $0.label }) { l in
                        model.update { $0.lighting = l }
                    }
                    if model.settings.light == .manual {
                        stepperRow("Màn trập", "1/\(model.settings.shutterDenom) s") { model.stepShutter($0) }
                        stepperRow("ISO", "\(model.settings.isoValue)") { model.stepISO($0) }
                        let ap = model.camera.exposureRange.aperture
                        if ap > 0 {
                            hint("Khẩu độ f/\(String(format: "%.2g", ap)) — iPhone cố định, không chỉnh được.")
                        }
                    }
                    hint(lightingHint(model.settings.light))
                }

                section("HÌNH & TIẾNG") {
                    toggle("Gửi kèm tiếng mic", model.settings.audio) { v in
                        model.update { $0.audio = v }
                    }
                    if model.settings.audio {
                        segmented(MicMode.allCases, selected: model.settings.mic, label: { $0.label }) { m in
                            model.update { $0.micMode = m }
                        }
                        hint(model.settings.mic == .court
                             ? "Toàn sân: mic sau thu đều mọi phía, không lọc ồn — giữ tiếng bóng, tiếng người chơi ở xa."
                             : "Giọng nói: iPhone lọc ồn, ưu tiên tiếng gần (hợp bình luận, phỏng vấn).")
                    }
                    toggle("Chèn giờ vào góc phải hình (như camera Imou)", model.settings.showClock) { v in
                        model.update { $0.clock = v }
                    }
                    Text("Lưới căn vạch sân").font(.system(size: 14)).foregroundColor(.varText)
                    // 2 hàng cho đủ chỗ chữ: Tắt 3×3 4×4 6×6 / 8×8 10×10 12×12 Chéo
                    let gridOpts = ["off"] + GridStyle.allCases.map { $0.rawValue }
                    let gridSel = model.settings.grid ? model.settings.gridKind.rawValue : "off"
                    ForEach([Array(gridOpts.prefix(4)), Array(gridOpts.dropFirst(4))], id: \.self) { row in
                        segmented(row, selected: gridSel, label: { GridStyle(rawValue: $0)?.label ?? "Tắt" }) { v in
                            model.update { s in
                                if let g = GridStyle(rawValue: v) { s.grid = true; s.gridStyle = g } else { s.grid = false }
                            }
                        }
                    }
                    hint("Chỉ hiện trên màn iPhone, không có trong hình gửi tablet / live. Chéo: 2 đường chéo + chữ thập giữa, hợp khi đặt máy ở góc chéo sân.")
                }

                section("CHẾ ĐỘ NGOÀI TRỜI") {
                    toggle("Chế độ ngoài trời (mát máy)", model.settings.coolMode) { v in
                        model.update { $0.cool = v }
                    }
                    hint("Tắt (nên để vậy khi có sò lạnh): máy nóng app vẫn giữ đúng độ nét, khung/giây và bitrate đã đặt. Bật: luôn quay 30 khung/giây, tối đa 1080p 8 Mbps cho mát máy.")
                }

                section("NHẬT KÝ") {
                    Button {
                        AppLog.share(name: model.settings.name, status: model.statusLine())
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "square.and.arrow.up")
                            Text("Xuất nhật ký để gửi Claude")
                        }
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.varGoldDark)
                        .padding(.horizontal, 16).frame(height: 38)
                        .background(Capsule().fill(Color.varGold))
                    }
                    hint("App luôn ghi nhật ký (giữ 7 ngày). Khi có lỗi: bấm nút này → gửi qua Zalo / Messenger / AirDrop / Mail, hoặc Lưu vào Tệp. Cũng xem được trong app Tệp → Trên iPhone → VAR Cam → Logs.")
                }

                section("MẸO ĐẶT MÁY") {
                    hint("• Cắm sạc liên tục, tháo ốp, tránh nắng trực tiếp.\n• Chạm vào vạch sân để lấy nét, rồi bấm \"Khoá nét & sáng\".\n• Bật chế độ Không làm phiền để cuộc gọi không chen ngang.\n• Wi-Fi yếu: đặt iPhone gần router hoặc hạ bitrate.")
                }
            }
            .padding(16)
        }
        }
        .background(RoundedRectangle(cornerRadius: 18).fill(Color.varSurface.opacity(0.96)))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.varStroke, lineWidth: 1))
        .onAppear { name = model.settings.name }
    }

    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 11, weight: .bold)).tracking(1).foregroundColor(.varMuted)
            content()
        }
    }

    private func lightingHint(_ l: Lighting) -> String {
        switch l {
        case .smart: return "Ưu tiên màn trập rồi mới tới ISO. Dưới đèn sân giữ 1/100 s (không nháy); trời sáng thì tự thử màn trập nhanh 1/1000–1/250 s, đo thấy nháy hình là về ngay 1/100 s."
        case .mains50: return "Màn trập khoá 1/100 s theo nhịp đèn điện 50 Hz → không nháy dưới mọi loại đèn sân. ISO tự chỉnh."
        case .outdoor: return "Màn trập nhanh 1/1000 → 1/250 s, bóng nét nhất, ISO tự chỉnh. Chỉ dùng dưới nắng — dưới đèn sân có thể nháy hình."
        case .auto: return "iPhone tự chỉnh hoàn toàn. Bóng bay nhanh có thể bị nhoè."
        case .manual: return "Tự đặt màn trập và ISO, máy giữ nguyên không tự đổi. Dưới đèn sân nên dùng 1/100 hoặc 1/50 s để không nháy; màn trập càng nhanh bóng càng nét nhưng hình tối hơn → tăng ISO (ISO cao thì hình nhiễu hạt)."
        }
    }

    /// Một dòng chỉnh tay: tên · [−] giá trị [+].
    private func stepperRow(_ title: String, _ value: String, step: @escaping (Int) -> Void) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.system(size: 14, weight: .semibold)).foregroundColor(.varText)
            Spacer()
            stepButton("minus") { step(-1) }
            Text(value)
                .font(.system(size: 16, weight: .bold).monospacedDigit())
                .foregroundColor(.varGold)
                .frame(minWidth: 84)
            stepButton("plus") { step(1) }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.varSurface2))
    }

    private func stepButton(_ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(.varText)
                .frame(width: 40, height: 34)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.varSurface))
        }
        .buttonStyle(.plain)
    }

    private func hint(_ s: String) -> some View {
        Text(s).font(.system(size: 12)).foregroundColor(.varMuted).fixedSize(horizontal: false, vertical: true)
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

    private func toggle(_ title: String, _ value: Bool, set: @escaping (Bool) -> Void) -> some View {
        Toggle(isOn: Binding(get: { value }, set: set)) {
            Text(title).font(.system(size: 14)).foregroundColor(.varText)
        }
        .tint(.varGold)
    }
}
