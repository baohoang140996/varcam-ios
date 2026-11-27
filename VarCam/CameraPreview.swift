import AVFoundation
import SwiftUI
import UIKit

/// Khung xem trước: hiện ĐÚNG khung hình gửi sang tablet (đã chèn giờ), không phải hình thô.
/// Chạm = lấy nét/đo sáng chỗ đó, chụm 2 ngón = zoom.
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

    func showFocus(at p: CGPoint) {
        focusRing.frame = CGRect(x: p.x - 40, y: p.y - 40, width: 80, height: 80)
        focusRing.alpha = 1
        focusRing.transform = CGAffineTransform(scaleX: 1.3, y: 1.3)
        UIView.animate(withDuration: 0.25) { self.focusRing.transform = .identity }
        UIView.animate(withDuration: 0.4, delay: 1.0, options: []) { self.focusRing.alpha = 0 }
    }
}
