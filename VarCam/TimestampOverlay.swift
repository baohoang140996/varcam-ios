import CoreVideo
import UIKit

/// Chèn giờ thực "HH:mm:ss" (24 giờ) vào góc trên bên phải của khung hình, giống dòng giờ
/// của camera Imou: chữ trắng viền đen, không nền. Vẽ thẳng vào ảnh NV12 trước khi mã hoá,
/// nên giờ có trong hình gửi sang tablet, trong bộ đệm VAR và luồng live.
/// Gọi trên hàng đợi hình của camera.
final class TimestampOverlay {
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()
    private var lastText = ""
    private var lastHeight = 0
    /// Mỗi điểm 2 byte: độ sáng (đã nhân alpha), alpha.
    private var mask: [UInt8] = []
    private var maskW = 0
    private var maskH = 0

    func apply(to pb: CVPixelBuffer, date: Date = Date()) {
        guard CVPixelBufferGetPlaneCount(pb) == 2 else { return }
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let text = formatter.string(from: date)
        if text != lastText || h != lastHeight {
            render(text, frameHeight: h)
            lastText = text
            lastHeight = h
        }
        let margin = (h / 36) & ~1
        let x0 = (w - maskW - margin) & ~1
        let y0 = margin
        guard maskW > 0, maskH > 0, x0 >= 0, y0 + maskH <= h else { return }

        guard CVPixelBufferLockBaseAddress(pb, []) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let yRaw = CVPixelBufferGetBaseAddressOfPlane(pb, 0),
              let uvRaw = CVPixelBufferGetBaseAddressOfPlane(pb, 1) else { return }
        let yBase = yRaw.assumingMemoryBound(to: UInt8.self)
        let uvBase = uvRaw.assumingMemoryBound(to: UInt8.self)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        let videoRange = CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

        mask.withUnsafeBufferPointer { m in
            // Độ sáng
            for my in 0..<maskH {
                let row = yBase + (y0 + my) * yStride + x0
                let mrow = my * maskW * 2
                for mx in 0..<maskW {
                    let a = Int(m[mrow + mx * 2 + 1])
                    if a == 0 { continue }
                    let g = Int(m[mrow + mx * 2])
                    let c = videoRange ? (16 * a + g * 219) / 255 : g
                    row[mx] = UInt8(clamping: Int(row[mx]) * (255 - a) / 255 + c)
                }
            }
            // Màu: chỗ có chữ đưa về trung tính để chữ trắng/đen sạch, không ám màu
            for cy in 0..<(maskH / 2) {
                let row = uvBase + (y0 / 2 + cy) * uvStride + x0
                for cx in 0..<(maskW / 2) {
                    let i0 = ((cy * 2) * maskW + cx * 2) * 2 + 1
                    let i1 = i0 + 2
                    let i2 = i0 + maskW * 2
                    let i3 = i2 + 2
                    let a = max(max(Int(m[i0]), Int(m[i1])), max(Int(m[i2]), Int(m[i3])))
                    if a == 0 { continue }
                    let u = Int(row[cx * 2])
                    let v = Int(row[cx * 2 + 1])
                    row[cx * 2] = UInt8(clamping: (u * (255 - a) + 128 * a) / 255)
                    row[cx * 2 + 1] = UInt8(clamping: (v * (255 - a) + 128 * a) / 255)
                }
            }
        }
    }

    /// Vẽ chữ ra mặt nạ (chỉ khi giây đổi).
    private func render(_ text: String, frameHeight: Int) {
        let fontSize = max(14, CGFloat(frameHeight) / 22)
        let font = UIFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .semibold)
        let shadow = NSShadow()
        shadow.shadowColor = UIColor.black.withAlphaComponent(0.8)
        shadow.shadowOffset = CGSize(width: 0, height: max(1, fontSize / 22))
        shadow.shadowBlurRadius = max(1, fontSize / 14)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: UIColor.white,
            .strokeColor: UIColor.black,
            .strokeWidth: -4.0,
            .shadow: shadow,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let pad = Int(ceil(fontSize / 8))
        let w = (Int(ceil(size.width)) + pad * 2 + 1) & ~1
        let h = (Int(ceil(size.height)) + pad * 2 + 1) & ~1
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let ok: Bool = rgba.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.translateBy(x: 0, y: CGFloat(h))
            ctx.scaleBy(x: 1, y: -1)
            UIGraphicsPushContext(ctx)
            (text as NSString).draw(at: CGPoint(x: pad, y: pad), withAttributes: attrs)
            UIGraphicsPopContext()
            return true
        }
        guard ok else {
            maskW = 0
            return
        }
        var m = [UInt8](repeating: 0, count: w * h * 2)
        for i in 0..<(w * h) {
            let r = Int(rgba[i * 4]), g = Int(rgba[i * 4 + 1]), b = Int(rgba[i * 4 + 2])
            m[i * 2] = UInt8((r * 77 + g * 150 + b * 29) >> 8)
            m[i * 2 + 1] = rgba[i * 4 + 3]
        }
        mask = m
        maskW = w
        maskH = h
    }
}
