import AVFoundation
import UIKit

/// Màn hình chính VarCam Lite: hình camera toàn màn hình + vài thẻ nhỏ ở các góc + bảng Cài đặt.
final class LiteViewController: UIViewController, UITextFieldDelegate {
    let model = AppModel()

    private let preview = PreviewView()
    private let grid = GridView()
    /// 2 hàng chọn kiểu lưới trong Cài đặt (chọn hàng này thì bỏ chọn hàng kia).
    private var gridPickers: [PickRow] = []
    private let statusLabel = PillLabel()
    private let statsLabel = PillLabel()
    private let warnLabel = PillLabel()
    private let infoLabel = PillLabel()
    private lazy var rotateBtn = ActionButton("⟳ Xoay", size: 13) { [weak self] in self?.model.toggleRotate() }
    private lazy var gearBtn = ActionButton("⚙︎ Cài đặt", size: 13) { [weak self] in self?.togglePanel() }
    private lazy var zoomBtn = ActionButton("1×", size: 13) { [weak self] in self?.model.setZoom(1) }
    private lazy var lockBtn = ActionButton("Khoá nét & sáng", size: 13) { [weak self] in self?.model.toggleLock() }
    private lazy var dimBtn = ActionButton("Tắt màn hình", size: 13) { [weak self] in self?.model.dimmed = true }
    private let dimView = UIView()
    private let dimLabel = UILabel()

    // Bảng cài đặt
    private let panel = UIView()
    private let panelScroll = UIScrollView()
    private let panelStack = UIStackView()
    private var panelShown = false
    private var panelBuiltFor: StreamSettings?
    private let nameField = UITextField()

    private var pinchStart: CGFloat = 1

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        preview.displayLayer.videoGravity = .resizeAspect
        preview.backgroundColor = .black
        model.attachPreview(preview.displayLayer)
        let cam = model.camera
        preview.onOrientation = { o in cam.setOrientation(o) }
        preview.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tap(_:))))
        preview.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinch(_:))))
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(hold(_:)))
        hold.minimumPressDuration = 0.6
        preview.addGestureRecognizer(hold)
        view.addSubview(preview)
        view.addSubview(grid)

        warnLabel.numberOfLines = 0
        warnLabel.font = .systemFont(ofSize: 12)
        infoLabel.numberOfLines = 0
        infoLabel.layer.cornerRadius = 10
        statsLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        for v in [statusLabel, statsLabel, warnLabel, infoLabel] as [UIView] { view.addSubview(v) }
        for b in [rotateBtn, gearBtn, zoomBtn, lockBtn, dimBtn] { view.addSubview(b) }

        setupPanel()

        dimView.backgroundColor = .black
        dimView.isHidden = true
        dimLabel.numberOfLines = 0
        dimLabel.textAlignment = .center
        dimLabel.textColor = UIColor.white.withAlphaComponent(0.35)
        dimLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        dimView.addSubview(dimLabel)
        dimView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(undim)))
        view.addSubview(dimView)

        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(refresh), name: LiteBus.changed, object: nil)
        // Mở app / quay lại từ nền → chạy camera + máy chủ; ra nền → dừng (giống bản thường)
        nc.addObserver(self, selector: #selector(becameActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        nc.addObserver(self, selector: #selector(enteredBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        refresh()
    }

    @objc private func becameActive() { model.start() }
    @objc private func enteredBackground() { model.pause() }
    @objc private func undim() { model.dimmed = false }

    // MARK: - Cử chỉ trên hình

    @objc private func tap(_ g: UITapGestureRecognizer) {
        if panelShown { togglePanel(); return }
        let p = g.location(in: preview)
        guard let dp = preview.devicePoint(for: p, flipped: model.settings.rotated) else { return }
        model.focus(at: dp)
        preview.showFocus(at: p)
        preview.hideLock()
    }

    @objc private func hold(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began else { return }
        let p = g.location(in: preview)
        guard let dp = preview.devicePoint(for: p, flipped: model.settings.rotated) else { return }
        preview.showFocus(at: p, holding: true)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        model.focusAndLock(at: dp)
        preview.showLock()
    }

    @objc private func pinch(_ g: UIPinchGestureRecognizer) {
        switch g.state {
        case .began: pinchStart = model.zoom
        case .changed: model.setZoom(pinchStart * g.scale)
        default: break
        }
    }

    // MARK: - Cập nhật giao diện theo trạng thái

    @objc private func refresh() {
        let m = model
        let s = m.settings
        let live = !m.watchers.isEmpty
        let color: UIColor
        let text: String
        if m.permissionDenied {
            text = "Chưa cho phép Camera"; color = .varRed
        } else if !m.listening {
            text = "Đang mở máy chủ…"; color = .varAmber
        } else if live {
            text = m.watchers.count == 1 ? "ĐANG PHÁT" : "ĐANG PHÁT · \(m.watchers.count) tablet"; color = .varGreen
        } else {
            text = "Chờ tablet"; color = .varAmber
        }
        statusLabel.text = "VAR LITE  ●  " + text
        statusLabel.layer.borderColor = color.withAlphaComponent(0.6).cgColor
        statusLabel.layer.borderWidth = 1
        let a = NSMutableAttributedString(string: statusLabel.text ?? "")
        a.addAttribute(.foregroundColor, value: UIColor.varText, range: NSRange(location: 0, length: a.length))
        a.addAttribute(.foregroundColor, value: UIColor.varGold, range: NSRange(location: 0, length: 8))
        a.addAttribute(.foregroundColor, value: color, range: NSRange(location: 10, length: 1))
        statusLabel.attributedText = a

        var chips = ["\(m.fps) fps", String(format: "%.1f Mbps", m.mbps)]
        if m.battery >= 0 { chips.append("\(m.charging ? "⚡︎" : "")\(Int(m.battery * 100))%") }
        if m.thermal == .serious || m.thermal == .critical { chips.append("Máy nóng") }
        else if m.heat > 0 { chips.append("Ngoài trời") }
        statsLabel.text = chips.joined(separator: " · ")
        statsLabel.textColor = (m.thermal == .serious || m.thermal == .critical || (m.battery >= 0 && m.battery < 0.2 && !m.charging)) ? .varRed : .varText

        var warns: [String] = []
        if m.permissionDenied { warns.append("Vào Cài đặt → VAR Cam Lite → bật Camera và Micro, rồi mở lại app.") }
        if let e = m.cameraError { warns.append(e) }
        if let e = m.serverError, !m.listening { warns.append(e) }
        if m.thermal == .critical {
            warns.append("iPhone QUÁ NÓNG — app vẫn giữ nguyên thông số đã đặt, nhưng iOS có thể tự tắt camera. Làm mát máy.")
        } else if m.thermal == .serious {
            warns.append("iPhone đang nóng — vẫn giữ nguyên thông số đã đặt. Nên làm mát máy.")
        }
        if m.ips.isEmpty { warns.append("iPhone chưa vào Wi-Fi. Kết nối cùng Wi-Fi với tablet.") }
        warnLabel.text = warns.map { "⚠︎ " + $0 }.joined(separator: "\n")
        warnLabel.isHidden = warns.isEmpty

        let urls = m.streamURLs
        var info = live ? "" : "TRÊN TABLET: Thêm camera → iPhone → Tìm\n"
        info += s.name + "\n"
        info += urls.isEmpty ? "chưa có Wi-Fi" : urls.joined(separator: "\n")
        info += "\n\(m.activeSize) · \(m.activeFps) khung/giây · \(s.bitrateMbps) Mbps · \(m.hasAudio && s.audio ? "có tiếng" : "không tiếng")"
        infoLabel.text = info
        infoLabel.font = .systemFont(ofSize: live ? 11 : 12, weight: .medium)

        grid.isHidden = !s.grid
        grid.style = s.gridKind
        rotateBtn.setOn(s.rotated)
        lockBtn.setOn(m.locked)
        lockBtn.setTitle(m.locked ? "🔒 ĐÃ KHOÁ" : "Khoá nét & sáng", for: .normal)
        zoomBtn.isHidden = m.zoom <= 1.01
        zoomBtn.setTitle(String(format: "%.1f× ✕", m.zoom), for: .normal)
        gearBtn.setOn(panelShown)

        dimView.isHidden = !m.dimmed
        dimLabel.text = (live ? "VAR Cam đang phát" : "VAR Cam đang chờ tablet") + "\nMàn hình tối để đỡ nóng và tốn pin · chạm để mở lại"

        if panelShown && panelBuiltFor != s && !nameField.isFirstResponder { buildPanel() }
        view.setNeedsLayout()
    }

    // MARK: - Bố cục

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let b = view.bounds
        let ins = view.safeAreaInsets
        let left = ins.left + 10, right = b.width - ins.right - 10
        let top = ins.top + 8, bottom = b.height - ins.bottom - 8
        preview.frame = b
        grid.frame = b
        dimView.frame = b
        dimLabel.frame = b.insetBy(dx: 40, dy: 40)

        // Trên trái: trạng thái
        let st = statusLabel.sizeThatFits(CGSize(width: 320, height: 40))
        statusLabel.frame = CGRect(x: left, y: top, width: st.width, height: st.height)

        // Trên phải: chừa chỗ cho dòng giờ trong hình
        let rTop = top + (model.settings.showClock ? 30 : 0)
        let btnH: CGFloat = 40
        func place(_ v: UIView, _ x: inout CGFloat, y: CGFloat, w: CGFloat, h: CGFloat) {
            x -= w
            v.frame = CGRect(x: x, y: y, width: w, height: h)
            x -= 6
        }
        var x = right
        place(gearBtn, &x, y: rTop, w: gearBtn.intrinsicContentSize.width, h: btnH)
        place(rotateBtn, &x, y: rTop, w: rotateBtn.intrinsicContentSize.width, h: btnH)
        let ss = statsLabel.sizeThatFits(CGSize(width: 300, height: 40))
        place(statsLabel, &x, y: rTop + (btnH - ss.height) / 2, w: ss.width, h: ss.height)

        // Cảnh báo dưới thanh trên
        if !warnLabel.isHidden {
            let w = min(520, right - left)
            let ws = warnLabel.sizeThatFits(CGSize(width: w, height: 400))
            warnLabel.frame = CGRect(x: left, y: rTop + btnH + 8, width: ws.width, height: ws.height)
        }

        // Dưới phải: nút
        x = right
        let by = bottom - btnH
        place(dimBtn, &x, y: by, w: dimBtn.intrinsicContentSize.width, h: btnH)
        place(lockBtn, &x, y: by, w: lockBtn.intrinsicContentSize.width, h: btnH)
        if !zoomBtn.isHidden { place(zoomBtn, &x, y: by, w: zoomBtn.intrinsicContentSize.width, h: btnH) }

        // Dưới trái: địa chỉ (chừa chỗ cho các nút bên phải)
        let iw = max(160, x - left - 4)
        let isz = infoLabel.sizeThatFits(CGSize(width: iw, height: 200))
        infoLabel.frame = CGRect(x: left, y: bottom - isz.height, width: min(isz.width, iw), height: isz.height)

        // Bảng cài đặt bên phải
        let pw = min(360, b.width - 40)
        panel.frame = CGRect(x: panelShown ? right - pw : b.width + 10, y: top, width: pw, height: bottom - top)
        panelScroll.frame = panel.bounds
        let cw = pw - 28
        panelStack.frame.size.width = cw
        let h = panelStack.systemLayoutSizeFitting(CGSize(width: cw, height: 0),
                                                   withHorizontalFittingPriority: .required,
                                                   verticalFittingPriority: .fittingSizeLevel).height
        panelStack.frame = CGRect(x: 14, y: 14, width: cw, height: h)
        panelScroll.contentSize = CGSize(width: pw, height: h + 28)
    }

    // MARK: - Bảng cài đặt

    private func setupPanel() {
        panel.backgroundColor = UIColor.varSurface.withAlphaComponent(0.97)
        panel.layer.cornerRadius = 16
        panel.layer.borderColor = UIColor.varStroke.cgColor
        panel.layer.borderWidth = 1
        panel.clipsToBounds = true
        panelStack.axis = .vertical
        panelStack.spacing = 10
        panelScroll.addSubview(panelStack)
        panelScroll.keyboardDismissMode = .onDrag
        panel.addSubview(panelScroll)
        view.addSubview(panel)

        nameField.delegate = self
        nameField.textColor = .varText
        nameField.backgroundColor = .varSurface2
        nameField.layer.cornerRadius = 8
        nameField.font = .systemFont(ofSize: 14)
        nameField.returnKeyType = .done
        nameField.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 10, height: 10))
        nameField.leftViewMode = .always
        nameField.heightAnchor.constraint(equalToConstant: 38).isActive = true
    }

    private func togglePanel() {
        panelShown.toggle()
        if panelShown { buildPanel() } else { view.endEditing(true) }
        gearBtn.setOn(panelShown)
        UIView.animate(withDuration: 0.2) { self.view.setNeedsLayout(); self.view.layoutIfNeeded() }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
        let n = (textField.text ?? "").trimmingCharacters(in: .whitespaces)
        model.update { $0.name = n.isEmpty ? "VAR Cam iPhone" : String(n.prefix(40)) }
    }

    private func buildPanel() {
        let m = model
        let s = m.settings
        panelBuiltFor = s
        panelStack.arrangedSubviews.forEach { $0.removeFromSuperview() }

        let head = UIStackView()
        head.axis = .horizontal
        let title = sectionLabel("CÀI ĐẶT")
        let done = ActionButton("✓ Xong", size: 14) { [weak self] in self?.togglePanel() }
        done.setOn(true)
        done.heightAnchor.constraint(equalToConstant: 36).isActive = true
        done.layer.cornerRadius = 18
        head.addArrangedSubview(title)
        head.addArrangedSubview(done)
        add(head)

        add(sectionLabel("TÊN HIỆN TRÊN TABLET"))
        nameField.text = s.name
        add(nameField)
        let presets = ["iPhone chính", "iPhone phụ"]
        add(PickRow(presets, selected: presets.firstIndex(of: s.name)) { [weak self] i in
            self?.model.update { $0.name = presets[i] }
        })

        if m.lenses.count > 1 {
            add(sectionLabel("ỐNG KÍNH"))
            let ls = m.lenses
            add(PickRow(ls.map { $0.label }, selected: ls.firstIndex(of: s.lens)) { [weak self] i in
                self?.model.update { $0.lens = ls[i] }
            })
        }

        add(sectionLabel("ĐỘ PHÂN GIẢI"))
        let res = Resolution.allCases.filter { m.caps[$0] != nil }
        add(PickRow(res.map { $0.label }, selected: res.firstIndex(of: s.resolution)) { [weak self] i in
            self?.model.update { $0.resolution = res[i] }
        })

        add(sectionLabel("KHUNG / GIÂY"))
        let fpsList = m.caps[s.resolution] ?? [30, 60]
        add(PickRow(fpsList.map { "\($0)" }, selected: fpsList.firstIndex(of: s.fps)) { [weak self] i in
            self?.model.update { $0.fps = fpsList[i] }
        })
        add(hint("Máy cũ dễ nóng: nên dùng 1080p 30 hoặc 720p 60. App không tự hạ khi nóng."))

        add(sectionLabel("CHẤT LƯỢNG (Mbps)"))
        let rates = [4, 6, 8, 10, 14]
        add(PickRow(rates.map { "\($0)" }, selected: rates.firstIndex(of: s.bitrateMbps)) { [weak self] i in
            self?.model.update { $0.bitrateMbps = rates[i] }
        })

        add(sectionLabel("ÁNH SÁNG SÂN"))
        let lights = Lighting.allCases
        add(PickRow(lights.map { $0.label }, selected: lights.firstIndex(of: s.light)) { [weak self] i in
            self?.model.update { $0.lighting = lights[i] }
        })
        if s.light == .manual {
            add(stepRow("Màn trập", "1/\(s.shutterDenom) s") { [weak self] d in self?.model.stepShutter(d) })
            add(stepRow("ISO", "\(s.isoValue)") { [weak self] d in self?.model.stepISO(d) })
        }

        add(sectionLabel("HÌNH & TIẾNG"))
        add(SwitchRow("Gửi kèm tiếng mic", s.audio) { [weak self] v in self?.model.update { $0.audio = v } })
        if s.audio {
            let mics = MicMode.allCases
            add(PickRow(mics.map { $0.label }, selected: mics.firstIndex(of: s.mic)) { [weak self] i in
                self?.model.update { $0.micMode = mics[i] }
            })
        }
        add(SwitchRow("Chèn giờ vào góc phải hình", s.showClock) { [weak self] v in self?.model.update { $0.clock = v } })
        add(hint("Lưới căn vạch sân (chỉ hiện trên màn iPhone)"))
        // 2 hàng cho vừa màn nhỏ: Tắt 3×3 4×4 6×6 / 8×8 10×10 12×12 Chéo; chọn hàng này thì bỏ chọn hàng kia
        let opts: [GridStyle?] = [nil] + GridStyle.allCases.map { Optional($0) }
        let cur = s.grid ? opts.firstIndex(of: s.gridKind) ?? 1 : 0
        let rows = [Array(opts.prefix(4)), Array(opts.dropFirst(4))]
        gridPickers = []
        for (r, row) in rows.enumerated() {
            let base = r == 0 ? 0 : 4
            let sel = (base..<base + row.count).contains(cur) ? cur - base : nil
            let pr = PickRow(row.map { $0?.label ?? "Tắt" }, selected: sel) { [weak self] i in
                for (k, p) in (self?.gridPickers ?? []).enumerated() where k != r { p.selectedSegmentIndex = UISegmentedControl.noSegment }
                self?.model.update { st in
                    if let g = row[i] { st.grid = true; st.gridStyle = g } else { st.grid = false }
                }
            }
            gridPickers.append(pr)
            add(pr)
        }
        add(SwitchRow("Xoay hình 180°", s.rotated) { [weak self] v in self?.model.update { $0.rotate180 = v } })

        add(sectionLabel("CHẾ ĐỘ NGOÀI TRỜI"))
        add(SwitchRow("Chế độ ngoài trời (mát máy)", s.coolMode) { [weak self] v in self?.model.update { $0.cool = v } })
        add(hint("Bật: luôn quay 30 khung/giây, tối đa 1080p 8 Mbps. Tắt: máy nóng app vẫn giữ đúng thông số đã đặt."))

        add(sectionLabel("NHẬT KÝ"))
        let logBtn = ActionButton("⤴︎ Xuất nhật ký để gửi Claude", size: 14) { [weak self] in
            guard let self else { return }
            AppLog.share(name: self.model.settings.name, status: self.model.statusLine(), from: self.panel)
        }
        logBtn.heightAnchor.constraint(equalToConstant: 38).isActive = true
        add(logBtn)
        add(hint("Khi có lỗi: bấm nút trên → gửi qua Zalo / Messenger / Mail. Nhật ký giữ 7 ngày."))

        add(hint("VarCam Lite bản \(AppModel.build) · dành cho iPhone iOS 12 (5s, 6, 6 Plus).\n• Cắm sạc liên tục, tháo ốp, tránh nắng.\n• Chạm vào vạch sân để lấy nét, chạm và giữ để khoá nét & sáng."))
        view.setNeedsLayout()
    }

    private func add(_ v: UIView) { panelStack.addArrangedSubview(v) }

    private func sectionLabel(_ t: String) -> UILabel {
        let l = UILabel()
        l.text = t
        l.font = .systemFont(ofSize: 11, weight: .bold)
        l.textColor = .varMuted
        return l
    }

    private func hint(_ t: String) -> UILabel {
        let l = UILabel()
        l.text = t
        l.numberOfLines = 0
        l.font = .systemFont(ofSize: 12)
        l.textColor = .varMuted
        return l
    }

    private func stepRow(_ title: String, _ value: String, step: @escaping (Int) -> Void) -> UIView {
        let l = UILabel()
        l.text = title
        l.font = .systemFont(ofSize: 14, weight: .semibold)
        l.textColor = .varText
        let v = UILabel()
        v.text = value
        v.font = UIFont.monospacedDigitSystemFont(ofSize: 16, weight: .bold)
        v.textColor = .varGold
        v.textAlignment = .center
        v.widthAnchor.constraint(equalToConstant: 84).isActive = true
        let minus = ActionButton("−", size: 18) { step(-1) }
        let plus = ActionButton("+", size: 18) { step(1) }
        for b in [minus, plus] {
            b.backgroundColor = .varSurface2
            b.layer.cornerRadius = 8
            b.widthAnchor.constraint(equalToConstant: 44).isActive = true
            b.heightAnchor.constraint(equalToConstant: 36).isActive = true
        }
        let row = UIStackView(arrangedSubviews: [l, minus, v, plus])
        row.axis = .horizontal
        row.spacing = 8
        row.alignment = .center
        return row
    }
}
