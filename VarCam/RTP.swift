import Foundation

/// Đóng gói RTP (RFC 3550) cho H.264 (RFC 6184) và AAC (RFC 3640, AAC-hbr),
/// gửi xen trong kết nối RTSP/TCP (RFC 2326 §10.12: '$' + kênh + độ dài).
enum RTP {
    /// Kích thước payload tối đa của 1 gói (giữ dưới MTU Wi-Fi để tablet ráp lại dễ).
    static let maxPayload = 1400

    /// Chia 1 NAL thành các payload: NAL nhỏ gửi nguyên, NAL lớn tách FU-A.
    static func h264Payloads(_ nal: [UInt8], into out: inout [[UInt8]]) {
        guard !nal.isEmpty else { return }
        if nal.count <= maxPayload {
            out.append(nal)
            return
        }
        let header = nal[0]
        let indicator = (header & 0xE0) | 28
        let type = header & 0x1F
        var offset = 1
        var first = true
        while offset < nal.count {
            let len = min(maxPayload - 2, nal.count - offset)
            let last = offset + len >= nal.count
            var p = [UInt8]()
            p.reserveCapacity(len + 2)
            p.append(indicator)
            p.append((first ? 0x80 : 0) | (last ? 0x40 : 0) | type)
            p.append(contentsOf: nal[offset..<(offset + len)])
            out.append(p)
            offset += len
            first = false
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
        let len = 12 + payload.count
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
        out.append(contentsOf: payload)
    }
}
