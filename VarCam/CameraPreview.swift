import AVFoundation
import SwiftUI
import UIKit

/// Khung xem trước camera. Chạm = lấy nét/đo sáng chỗ đó, chụm 2 ngón = zoom.
struct CameraPreview: UIViewRepresentable {
    let model: AppModel

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeUIView(context: Context) -> PreviewView {
        let v = PreviewView()
        v.previewLayer.session = model.camera.session
        v.previewLayer.videoGravity = .resizeAspect
        v.backgroundColor = .black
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
            let dp = v.previewLayer.captureDevicePointConverted(fromLayerPoint: p)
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
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    var onOrientation: ((AVCaptureVideoOrientation) -> Void)?
    private var lastOrientation: AVCaptureVideoOrientation?
    private let focusRing = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        focusRing.layer.borderColor = UIColor(red: 0.957, green: 0.718, blue: 0.251, alpha: 1).cgColor
        focusRing.layer.borderWidth = 2
        focusRing.layer.cornerRadius = 8
        focusRing.alpha = 0
        focusRing.isUserInteractionEnabled = false
        addSubview(focusRing)
        // Kết nối của khung xem trước chỉ có khi camera đã chạy → đặt lại hướng lúc đó
        NotificationCenter.default.addObserver(forName: .AVCaptureSessionDidStartRunning, object: nil, queue: .main) { [weak self] _ in
            self?.setNeedsLayout()
            self?.layoutIfNeeded()
        }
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
        // Luôn kiểm tra lại (kết nối có thể mới xuất hiện sau khi camera chạy)
        if let conn = previewLayer.connection, conn.isVideoOrientationSupported, conn.videoOrientation != o {
            conn.videoOrientation = o
        }
        if o != lastOrientation {
            lastOrientation = o
            onOrientation?(o)
        }
    }

    func showFocus(at p: CGPoint) {
        focusRing.frame = CGRect(x: p.x - 40, y: p.y - 40, width: 80, height: 80)
        focusRing.alpha = 1
        focusRing.transform = CGAffineTransform(scaleX: 1.3, y: 1.3)
        UIView.animate(withDuration: 0.25) { self.focusRing.transform = .identity }
        UIView.animate(withDuration: 0.4, delay: 1.0, options: []) { self.focusRing.alpha = 0 }
    }
}
