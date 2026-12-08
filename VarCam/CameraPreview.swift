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
