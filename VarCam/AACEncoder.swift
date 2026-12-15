import AVFoundation

/// Tiếng mic iPhone → AAC-LC mono (mỗi khung 1024 mẫu), giữ nguyên tần số mic (thường 48 kHz).
/// Gọi mọi hàm trên cùng 1 hàng đợi (hàng đợi tiếng của camera).
final class AACEncoder {
    /// Tần số, AudioSpecificConfig — gọi khi định dạng đổi.
    var onFormat: ((RTSPServer.Audio) -> Void)?
    /// Khung AAC thô + thời điểm chụp (đơn vị mẫu).
    var onPacket: (([UInt8], Int64) -> Void)?
    /// Đổi giờ tiếng sang đồng hồ chính của iPhone (CameraEngine.hostTime).
    var toHost: ((CMTime) -> CMTime)?

    private static let rates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000]
    private static let frameSize = 1024

    private var converter: AVAudioConverter?
    private var pcmFormat: AVAudioFormat?
    private var aacFormat: AVAudioFormat?
    private var rate = 0
    private var unsupportedRate = 0
    private var fifo: [Float] = []
    /// Số thứ tự mẫu (theo đồng hồ máy) của fifo[0].
    private var fifoStart: Int64 = 0
    private var tsQueue: [Int64] = []
    /// Khuếch đại phần mềm (chế độ Toàn sân: iOS không tự cân âm lượng nên tiếng nhỏ hơn).
    var gain: Float = 1

    func reset() {
        converter = nil
        rate = 0
        unsupportedRate = 0
        fifo.removeAll()
        tsQueue.removeAll()
    }

    func append(_ sb: CMSampleBuffer) {
        guard let fd = CMSampleBufferGetFormatDescription(sb),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fd) else { return }
        var asbd = asbdPtr.pointee
        let r = Int(asbd.mSampleRate)
        guard r > 0, r != unsupportedRate else { return }
        if r != rate || converter == nil {
            guard setup(rate: r) else {
                unsupportedRate = r
                return
            }
        }
        guard let inFmt = AVAudioFormat(streamDescription: &asbd) else { return }
        let frames = CMSampleBufferGetNumSamples(sb)
        guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: AVAudioFrameCount(frames)) else { return }
        buf.frameLength = AVAudioFrameCount(frames)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sb, at: 0, frameCount: Int32(frames),
                                                           into: buf.mutableAudioBufferList) == noErr else { return }

        let raw = CMSampleBufferGetPresentationTimeStamp(sb)
        let pts = toHost?(raw) ?? raw
        let start = CMTimeConvertScale(pts, timescale: CMTimeScale(rate), method: .default).value
        let expected = fifoStart + Int64(fifo.count)
        if fifo.isEmpty || abs(start - expected) > Int64(rate / 20) {
            // Lần đầu hoặc bị ngắt quãng → lấy lại mốc từ đồng hồ
            fifo.removeAll()
            fifoStart = start
        } else if abs(start - expected) > Int64(rate / 200) {
            // Mạch tiếng trôi dần so với đồng hồ chính → kéo mốc theo từng chút, không để nhảy cóc 50 ms
            fifoStart += (start - expected) / 32
        }
        appendMono(buf, format: inFmt, frames: frames)
        while fifo.count >= AACEncoder.frameSize { encodeChunk() }
    }

    private func setup(rate r: Int) -> Bool {
        converter = nil
        fifo.removeAll()
        tsQueue.removeAll()
        guard let fi = AACEncoder.rates.firstIndex(of: r),
              let pcm = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(r), channels: 1, interleaved: false),
              let aac = AVAudioFormat(settings: [AVFormatIDKey: kAudioFormatMPEG4AAC,
                                                 AVSampleRateKey: Double(r),
                                                 AVNumberOfChannelsKey: 1]),
              let conv = AVAudioConverter(from: pcm, to: aac) else { return false }
        conv.bitRate = 64_000
        converter = conv
        pcmFormat = pcm
        aacFormat = aac
        rate = r
        // AudioSpecificConfig: AAC-LC (2), chỉ số tần số, 1 kênh
        let asc: [UInt8] = [UInt8((2 << 3) | (fi >> 1)), UInt8(((fi & 1) << 7) | (1 << 3))]
        onFormat?(RTSPServer.Audio(rate: r, config: asc))
        return true
    }

    /// Trộn về 1 kênh, dạng Float.
    private func appendMono(_ buf: AVAudioPCMBuffer, format: AVAudioFormat, frames: Int) {
        let ch = Int(format.channelCount)
        guard ch > 0 else { return }
        let inter = format.isInterleaved
        let scale = gain / Float(ch)
        fifo.reserveCapacity(fifo.count + frames)
        switch format.commonFormat {
        case .pcmFormatInt16:
            guard let d = buf.int16ChannelData else { return }
            for i in 0..<frames {
                var sum: Float = 0
                for c in 0..<ch { sum += Float(inter ? d[0][i * ch + c] : d[c][i]) }
                fifo.append(min(max(sum * scale / 32768, -1), 1))
            }
        case .pcmFormatInt32:
            guard let d = buf.int32ChannelData else { return }
            for i in 0..<frames {
                var sum: Float = 0
                for c in 0..<ch { sum += Float(inter ? d[0][i * ch + c] : d[c][i]) }
                fifo.append(min(max(sum * scale / 2_147_483_648, -1), 1))
            }
        case .pcmFormatFloat32:
            guard let d = buf.floatChannelData else { return }
            for i in 0..<frames {
                var sum: Float = 0
                for c in 0..<ch { sum += inter ? d[0][i * ch + c] : d[c][i] }
                fifo.append(min(max(sum * scale, -1), 1))
            }
        default:
            return
        }
    }

    private func encodeChunk() {
        let n = AACEncoder.frameSize
        guard let conv = converter, let pcm = pcmFormat, let aac = aacFormat,
              let chunk = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: AVAudioFrameCount(n)),
              let dst = chunk.floatChannelData?[0] else {
            fifo.removeAll()
            return
        }
        chunk.frameLength = AVAudioFrameCount(n)
        for i in 0..<n { dst[i] = fifo[i] }
        fifo.removeFirst(n)
        tsQueue.append(fifoStart)
        fifoStart += Int64(n)

        let out = AVAudioCompressedBuffer(format: aac, packetCapacity: 4,
                                          maximumPacketSize: max(conv.maximumOutputPacketSize, 2048))
        var given = false
        var error: NSError?
        let status = conv.convert(to: out, error: &error) { _, inStatus in
            if given {
                inStatus.pointee = .noDataNow
                return nil
            }
            given = true
            inStatus.pointee = .haveData
            return chunk
        }
        if status == .error {
            // Bộ mã hoá hỏng → dựng lại ở lần sau
            converter = nil
            return
        }
        if let descs = out.packetDescriptions {
            for i in 0..<Int(out.packetCount) {
                let d = descs[i]
                let size = Int(d.mDataByteSize)
                guard size > 0 else { continue }
                let ptr = out.data.advanced(by: Int(d.mStartOffset)).assumingMemoryBound(to: UInt8.self)
                let bytes = Array(UnsafeBufferPointer(start: ptr, count: size))
                let ts = tsQueue.isEmpty ? fifoStart : tsQueue.removeFirst()
                onPacket?(bytes, ts)
            }
        }
        if tsQueue.count > 8 { tsQueue.removeFirst(tsQueue.count - 8) }
    }
}
