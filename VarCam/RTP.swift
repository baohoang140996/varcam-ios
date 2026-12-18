import Foundation

/// Đóng gói RTP (RFC 3550) cho H.264 (RFC 6184) và AAC (RFC 3640, AAC-hbr),
/// gửi xen trong kết nối RTSP/TCP (RFC 2326 §10.12: '$' + kênh + độ dài).
enum RTP {
    /// Kích thước payload tối đa của 1 gói (giữ dưới MTU Wi-Fi để tablet ráp lại dễ).
    static let maxPayload = 1400

    /// Đóng gói thẳng 1 NAL vào [out] (không qua mảng tạm cho từng gói — 20 Mbps là ~1800 gói mỗi giây):
    /// NAL nhỏ gửi nguyên, NAL lớn tách FU-A. [lastNal] = NAL cuối của khung → gói cuối mang cờ kết thúc khung.
    static func appendH264(_ out: inout [UInt8], nal: [UInt8], lastNal: Bool, channel: UInt8,
                           seq: inout UInt16, ts: UInt32, ssrc: UInt32) {
        guard !nal.isEmpty else { return }
        nal.withUnsafeBufferPointer { n in
            if n.count <= maxPayload {
                appendHeader(&out, channel: channel, pt: 96, marker: lastNal, seq: seq, ts: ts, ssrc: ssrc, size: n.count)
                out.append(contentsOf: n)
                seq &+= 1
                return
            }
            let indicator = (n[0] & 0xE0) | 28
            let type = n[0] & 0x1F
            var offset = 1
            while offset < n.count {
                let len = min(maxPayload - 2, n.count - offset)
                let end = offset + len >= n.count
                appendHeader(&out, channel: channel, pt: 96, marker: lastNal && end, seq: seq, ts: ts, ssrc: ssrc, size: len + 2)
                out.append(indicator)
                out.append((offset == 1 ? 0x80 : 0) | (end ? 0x40 : 0) | type)
                out.append(contentsOf: UnsafeBufferPointer(rebasing: n[offset..<(offset + len)]))
                seq &+= 1
                offset += len
            }
        }
    }

    /// 1 khung AAC → payload RFC 3640 (AU-headers-length 16 bit + AU-header size<<3).
    static func aacPayload(_ au: [UInt8]) -> [UInt8] {
        var p = [UInt8]()
        p.reserveCapacity(au.count + 4)
        p.append(0x00)
        p.append(0x10)
        let size = UInt16(truncatingIfNeeded: au.count << 3)
        p.append(UInt8(size >> 8))
        p.append(UInt8(size & 0xFF))
        p.append(contentsOf: au)
        return p
    }

    /// Thêm 1 gói RTP (kèm khung xen '$') vào [out].
    static func appendInterleaved(_ out: inout [UInt8], channel: UInt8, pt: UInt8, marker: Bool,
                                  seq: UInt16, ts: UInt32, ssrc: UInt32, payload: [UInt8]) {
        appendHeader(&out, channel: channel, pt: pt, marker: marker, seq: seq, ts: ts, ssrc: ssrc, size: payload.count)
        out.append(contentsOf: payload)
    }

    private static func appendHeader(_ out: inout [UInt8], channel: UInt8, pt: UInt8, marker: Bool,
                                     seq: UInt16, ts: UInt32, ssrc: UInt32, size: Int) {
        let len = 12 + size
        out.append(0x24)
        out.append(channel)
        out.append(UInt8((len >> 8) & 0xFF))
        out.append(UInt8(len & 0xFF))
        out.append(0x80)
        out.append((marker ? 0x80 : 0) | (pt & 0x7F))
        out.append(UInt8(seq >> 8))
        out.append(UInt8(seq & 0xFF))
        out.append(UInt8((ts >> 24) & 0xFF))
        out.append(UInt8((ts >> 16) & 0xFF))
        out.append(UInt8((ts >> 8) & 0xFF))
        out.append(UInt8(ts & 0xFF))
        out.append(UInt8((ssrc >> 24) & 0xFF))
        out.append(UInt8((ssrc >> 16) & 0xFF))
        out.append(UInt8((ssrc >> 8) & 0xFF))
        out.append(UInt8(ssrc & 0xFF))
    }
}
