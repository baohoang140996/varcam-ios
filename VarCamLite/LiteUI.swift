import UIKit

// Bộ màu giống app VAR Pickleball trên tablet
extension UIColor {
    static let varBg = UIColor(red: 0.039, green: 0.051, blue: 0.071, alpha: 1)
    static let varSurface = UIColor(red: 0.067, green: 0.086, blue: 0.114, alpha: 1)
    static let varSurface2 = UIColor(red: 0.094, green: 0.125, blue: 0.165, alpha: 1)
    static let varStroke = UIColor(red: 0.145, green: 0.188, blue: 0.251, alpha: 1)
    static let varText = UIColor(red: 0.914, green: 0.933, blue: 0.957, alpha: 1)
    static let varMuted = UIColor(red: 0.549, green: 0.600, blue: 0.663, alpha: 1)
    static let varGold = UIColor(red: 0.957, green: 0.718, blue: 0.251, alpha: 1)
    static let varGoldDark = UIColor(red: 0.180, green: 0.145, blue: 0.059, alpha: 1)
    static let varRed = UIColor(red: 0.898, green: 0.282, blue: 0.302, alpha: 1)
    static let varGreen = UIColor(red: 0.204, green: 0.827, blue: 0.600, alpha: 1)
    static let varAmber = UIColor(red: 0.961, green: 0.647, blue: 0.141, alpha: 1)
}

/// Nhãn có lề + nền bo góc (thẻ trạng thái, chip, cảnh báo).
final class PillLabel: UILabel {
    var insets = UIEdgeInsets(top: 5, left: 9, bottom: 5, right: 9)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor.varBg.withAlphaComponent(0.75)
        textColor = .varText
        font = .systemFont(ofSize: 12, weight: .semibold)
        layer.cornerRadius = 12
        layer.masksToBounds = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func drawText(in rect: CGRect) { super.drawText(in: rect.inset(by: insets)) }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let inner = CGSize(width: max(0, size.width - insets.left - insets.right), height: .greatestFiniteMagnitude)
        let s = super.sizeThatFits(inner)
        return CGSize(width: ceil(s.width) + insets.left + insets.right, height: ceil(s.height) + insets.top + insets.bottom)
    }
}

/// Nút có hành động dạng closure.
final class ActionButton: UIButton {
    var onTap: (() -> Void)?

    convenience init(_ title: String, size: CGFloat = 15, onTap: (() -> Void)? = nil) {
        self.init(type: .custom)
        setTitle(title, for: .normal)
        titleLabel?.font = .systemFont(ofSize: size, weight: .semibold)
        setTitleColor(.varText, for: .normal)
        backgroundColor = UIColor.varBg.withAlphaComponent(0.75)
        layer.cornerRadius = 20
        contentEdgeInsets = UIEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        self.onTap = onTap
        addTarget(self, action: #selector(fire), for: .touchUpInside)
    }

    @objc private func fire() { onTap?() }

    /// Bật trạng thái "đang chọn" (nền vàng).
    func setOn(_ on: Bool) {
        backgroundColor = on ? .varGold : UIColor.varBg.withAlphaComponent(0.75)
        setTitleColor(on ? .varGoldDark : .varText, for: .normal)
    }
}

/// Lưới căn vạch sân (kiểu chọn trong Cài đặt) + dấu giữa.
final class GridView: UIView {
    var style: GridStyle = .thirds { didSet { if style != oldValue { setNeedsDisplay() } } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ rect: CGRect) {
        let w = bounds.width, h = bounds.height
        let p = UIBezierPath()
        for (a, b) in style.segments {
            p.move(to: CGPoint(x: a.x * w, y: a.y * h)); p.addLine(to: CGPoint(x: b.x * w, y: b.y * h))
        }
        p.move(to: CGPoint(x: w / 2 - 14, y: h / 2)); p.addLine(to: CGPoint(x: w / 2 + 14, y: h / 2))
        p.move(to: CGPoint(x: w / 2, y: h / 2 - 14)); p.addLine(to: CGPoint(x: w / 2, y: h / 2 + 14))
        // Viền tối mờ dưới nét trắng: nhìn rõ cả trên sân nắng
        UIColor.black.withAlphaComponent(style.dense ? 0.2 : 0.3).setStroke()
        p.lineWidth = 2
        p.stroke()
        UIColor.white.withAlphaComponent(style.dense ? 0.38 : 0.5).setStroke()
        p.lineWidth = 1
        p.stroke()
    }
}

/// Chọn 1 trong nhiều mục (giống nút chọn trên tablet).
final class PickRow: UISegmentedControl {
    var onPick: ((Int) -> Void)?

    convenience init(_ items: [String], selected: Int?, onPick: @escaping (Int) -> Void) {
        self.init(items: items)
        selectedSegmentIndex = selected ?? UISegmentedControl.noSegment
        apportionsSegmentWidthsByContent = items.count > 4
        tintColor = .varGold
        if #available(iOS 13.0, *) {
            selectedSegmentTintColor = .varGold
            backgroundColor = .varSurface2
        }
        setTitleTextAttributes([.foregroundColor: UIColor.varText, .font: UIFont.systemFont(ofSize: 13, weight: .semibold)], for: .normal)
        setTitleTextAttributes([.foregroundColor: UIColor.varGoldDark, .font: UIFont.systemFont(ofSize: 13, weight: .bold)], for: .selected)
        self.onPick = onPick
        addTarget(self, action: #selector(changed), for: .valueChanged)
    }

    @objc private func changed() { onPick?(selectedSegmentIndex) }
}

/// Công tắc bật/tắt có nhãn.
final class SwitchRow: UIView {
    private let sw = UISwitch()
    private var onChange: ((Bool) -> Void)?

    init(_ title: String, _ value: Bool, onChange: @escaping (Bool) -> Void) {
        super.init(frame: .zero)
        let l = UILabel()
        l.text = title
        l.textColor = .varText
        l.font = .systemFont(ofSize: 14)
        l.numberOfLines = 0
        sw.isOn = value
        sw.onTintColor = .varGold
        sw.addTarget(self, action: #selector(changed), for: .valueChanged)
        self.onChange = onChange
        let st = UIStackView(arrangedSubviews: [l, sw])
        st.axis = .horizontal
        st.spacing = 8
        st.alignment = .center
        st.translatesAutoresizingMaskIntoConstraints = false
        addSubview(st)
        NSLayoutConstraint.activate([
            st.leadingAnchor.constraint(equalTo: leadingAnchor), st.trailingAnchor.constraint(equalTo: trailingAnchor),
            st.topAnchor.constraint(equalTo: topAnchor), st.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func changed() { onChange?(sw.isOn) }
}
