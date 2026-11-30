import AVFoundation
import SwiftUI
import UIKit

/// Khung xem trước: hiện ĐÚNG khung hình gửi sang tablet (đã chèn giờ), không phải hình thô.
/// Chạm = lấy nét/đo sáng chỗ đó, chạm và giữ = khoá AE/AF, chụm 2 ngón = zoom.
struct CameraPreview: UIViewRepresentable {
    let model: AppModel

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeUIView(context: Context) -> PreviewView {
        let v = PreviewView()
        v.displayLayer.videoGravity = .resizeAspect
        v.backgroundColor = .black
        model.attachPreview(v.displayLayer)
        let c = context.coordinator
        c.view = v
        v.addGestureRecognizer(UITapGestureRecognizer(target: c, action: #selector(Coordinator.tap(_:))))
        v.addGestureRecognizer(UIPinchGestureRecognizer(target: c, action: #selector(Coordinator.pinch(_:))))
        let hold = UILongPressGestureRecognizer(target: c, action: #selector(Coordinator.hold(_:)))
        hold.minimumPressDuration = 0.6
        v.addGestureRecognizer(hold)
        v.onOrientation = { o in c.model.camera.setOrientation(o) }
        return v
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}

    final class Coordinator: NSObject {
        let model: AppModel
        weak var view: PreviewView?
        private var pinchStart: CGFloat = 1

        init(model: AppModel) { self.model = model }

        @objc func tap(_ g: UITapGestureRecognizer) {
            guard let v = view else { return }
            let p = g.location(in: v)
            guard let dp = v.devicePoint(for: p, flipped: model.settings.rotated) else { return }
            model.focus(at: dp)
            v.showFocus(at: p)
            v.hideLock()
        }

        /// Chạm và giữ = lấy nét + sáng tại điểm đó rồi khoá (giống camera iPhone).
        @objc func hold(_ g: UILongPressGestureRecognizer) {
            guard g.state == .began, let v = view else { return }
            let p = g.location(in: v)
            guard let dp = v.devicePoint(for: p, flipped: model.settings.rotated) else { return }
            v.showFocus(at: p, holding: true)
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            model.focusAndLock(at: dp)
            v.showLock()
        }

        @objc func pinch(_ g: UIPinchGestureRecognizer) {
            switch g.state {
            case .began: pinchStart = model.zoom
            case .changed: model.setZoom(pinchStart * g.scale)
            default: break
            }
        }
    }
}

final class PreviewView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
    var onOrientation: ((AVCaptureVideoOrientation) -> Void)?
    private var orientation: AVCaptureVideoOrientation = .landscapeRight
    private var reported = false
    private let focusRing = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        focusRing.layer.borderColor = UIColor(red: 0.957, green: 0.718, blue: 0.251, alpha: 1).cgColor
        focusRing.layer.borderWidth = 2
        focusRing.layer.cornerRadius = 8
        focusRing.alpha = 0
        focusRing.isUserInteractionEnabled = false
        addSubview(focusRing)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Hình luôn theo đúng chiều cầm máy (ngang trái hoặc ngang phải)
        let o: AVCaptureVideoOrientation
        switch window?.windowScene?.interfaceOrientation {
        case .landscapeLeft: o = .landscapeLeft
        case .portrait: o = .portrait
        case .portraitUpsideDown: o = .portraitUpsideDown
        default: o = .landscapeRight
        }
        if o != orientation || !reported {
            orientation = o
            reported = true
            onOrientation?(o)
        }
    }

    /// Điểm chạm trên màn hình → toạ độ camera (0…1, theo chiều cảm biến) để lấy nét.
    func devicePoint(for p: CGPoint, flipped: Bool) -> CGPoint? {
        let b = bounds
        guard b.width > 0, b.height > 0 else { return nil }
        // Khung hình 16:9 đặt vừa màn hình
        let aspect: CGFloat = 16.0 / 9.0
        var w = b.width, h = b.width / aspect
        if h > b.height { h = b.height; w = h * aspect }
        let r = CGRect(x: (b.width - w) / 2, y: (b.height - h) / 2, width: w, height: h)
        guard r.contains(p) else { return nil }
        let u = (p.x - r.minX) / r.width
        let v = (p.y - r.minY) / r.height
        // Cảm biến camera sau nằm theo chiều ngang phải; ngang trái = xoay 180°
        // Nút "Xoay hình" đảo thêm 180°
        let left = (orientation == .landscapeLeft) != flipped
        return left ? CGPoint(x: 1 - u, y: 1 - v) : CGPoint(x: u, y: v)
    }

    func showFocus(at p: CGPoint, holding: Bool = false) {
        focusRing.layer.removeAllAnimations()
        focusRing.frame = CGRect(x: p.x - 40, y: p.y - 40, width: 80, height: 80)
        focusRing.alpha = 1
        focusRing.transform = CGAffineTransform(scaleX: 1.3, y: 1.3)
        UIView.animate(withDuration: 0.25) { self.focusRing.transform = .identity }
        if holding {
            // Nháy 2 lần như camera iPhone khi khoá
            // Nháy 1 lần báo đã khoá, giữ khung lâu hơn
            UIView.animate(withDuration: 0.15, delay: 0.25, options: [.autoreverse]) {
                self.focusRing.alpha = 0.3
            } completion: { _ in
                self.focusRing.alpha = 1
                UIView.animate(withDuration: 0.4, delay: 1.6, options: []) { self.focusRing.alpha = 0 }
            }
        } else {
            UIView.animate(withDuration: 0.4, delay: 1.0, options: []) { self.focusRing.alpha = 0 }
        }
    }

    private lazy var lockLabel: UILabel = {
        let l = UILabel()
        l.text = "  KHOÁ AE/AF  "
        l.font = .systemFont(ofSize: 14, weight: .bold)
        l.textColor = UIColor(red: 0.12, green: 0.09, blue: 0.02, alpha: 1)
        l.backgroundColor = UIColor(red: 0.957, green: 0.718, blue: 0.251, alpha: 1)
        l.layer.cornerRadius = 6
        l.layer.masksToBounds = true
        l.alpha = 0
        l.isUserInteractionEnabled = false
        addSubview(l)
        return l
    }()

    func showLock() {
        lockLabel.sizeToFit()
        lockLabel.center = CGPoint(x: bounds.midX, y: bounds.minY + 34)
        UIView.animate(withDuration: 0.2) { self.lockLabel.alpha = 1 }
        UIView.animate(withDuration: 0.5, delay: 3.0, options: []) { self.lockLabel.alpha = 0 }
    }

    func hideLock() {
        lockLabel.layer.removeAllAnimations()
        lockLabel.alpha = 0
    }
}
