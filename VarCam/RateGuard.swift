import Foundation

/**
 Giữ bitrate gửi đi đúng mức đã đặt. Chip mã hoá có lúc chạy sai mức dù app đặt đúng (đo trên iPhone 8, đặt 14 Mbps):
 - 19/12: chạy liền ~10 phút thì tụt dần còn 3,5 Mbps → dựng phiên mới là về đủ.
 - 20/12: nghỉ 30 phút (không ai xem) rồi chạy lại phiên cũ → gửi 28 Mbps, vượt cả mức trần.

 Vượt mức (> 1,25 lần trong 2 nhịp 3 giây liền): dựng phiên mới; vẫn vượt thì hạ con số YÊU CẦU chip cho tới khi số gửi THẬT về mức đặt.
 Vượt nhẹ (> 1,08 lần trong 20 giây): chỉ hạ con số yêu cầu.
 Tụt (< 65% trong 20 giây): dựng phiên mới. Cảnh tối / đứng yên vốn ít dữ liệu → vẫn thấp thì 10 phút sau mới thử lại.
 */
struct RateGuard {
    enum Action: Equatable { case none, refreshLow, refreshHigh, rescale }

    static let highStep: Double = 3
    static let lowWindow: Double = 20
    static let ceiling: Double = 1.25
    static let floor: Double = 0.65
    static let drift: Double = 1.08

    /// Nhân với mức đặt ra con số yêu cầu chip (1 = đúng mức đặt).
    private(set) var scale: Double = 1
    /// Mbps thật đo lúc ra quyết định gần nhất (để ghi nhật ký).
    private(set) var lastRate: Double = 0

    private var last: Double?
    private var fastStart = 0.0, fastBytes = 0, highCount = 0
    private var slowStart = 0.0, slowBytes = 0
    private var freshForHigh = false, checkLow = false, lowAfter = -Double.infinity

    /// Đo lại từ đầu. [action] = vừa dựng phiên mới vì lý do này (còn phải xem có hết lỗi không).
    mutating func restart(after action: Action = .none) {
        last = nil
        highCount = 0
        scale = 1
        freshForHigh = action == .refreshHigh
        checkLow = action == .refreshLow
        if action == .none { lowAfter = -Double.infinity }
    }

    /// Cộng một khung vừa mã hoá. [now] giây, [target] bit/giây đã đặt.
    mutating func add(now: Double, bytes: Int, target: Double) -> Action {
        guard let l = last, now >= l, now - l <= 1 else {
            // Khung đầu / vừa ngừng mã hoá / giờ nhảy
            last = now
            fastStart = now; fastBytes = 0; highCount = 0
            slowStart = now; slowBytes = 0
            return .none
        }
        last = now
        fastBytes += bytes
        slowBytes += bytes

        if now - fastStart >= Self.highStep {
            let rate = Double(fastBytes) * 8 / (now - fastStart)
            fastStart = now; fastBytes = 0
            highCount = rate > target * Self.ceiling ? highCount + 1 : 0
            if highCount >= 2 {
                highCount = 0
                lastRate = rate
                slowStart = now; slowBytes = 0
                if !freshForHigh { return .refreshHigh }
                let next = max(0.2, scale * target / rate)
                guard next < scale else { return .none }
                scale = next
                return .rescale
            }
        }

        if now - slowStart >= Self.lowWindow {
            let rate = Double(slowBytes) * 8 / (now - slowStart)
            slowStart = now; slowBytes = 0
            if rate > target * Self.drift {
                // Vượt nhẹ nhưng kéo dài
                scale = max(0.2, scale * target / rate)
                lastRate = rate
                return .rescale
            }
            if scale < 1, rate < target * 0.93 {
                // Chip đã hết chạy vượt → trả dần con số yêu cầu về mức đặt
                scale = min(1, scale * 1.2)
                lastRate = rate
                return .rescale
            }
            let low = rate < target * Self.floor
            if checkLow {
                checkLow = false
                if low { lowAfter = now + 600; return .none }
            }
            if low, now >= lowAfter { lastRate = rate; return .refreshLow }
        }
        return .none
    }
}
