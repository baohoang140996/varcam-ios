import Foundation
import UIKit
#if !VARCAM_LITE
import MetricKit
#endif

/// Nhật ký của app, lưu thành file theo ngày (Documents/Logs/varcam-YYYY-MM-DD.log, giữ 7 ngày, ≤ 8 MB/ngày).
/// Ghi: mở/tắt app, cấu hình quay, nhiệt độ + các bước giảm tải, tablet kết nối/ngắt, lỗi camera/mạng, lệnh từ tablet,
/// tình trạng mỗi phút. Lần mở sau biết lần trước app bị tắt bất thường (văng, iOS tắt vì nóng/hết RAM) và ghi lại.
/// Xuất: nút "Xuất nhật ký" (gửi qua Zalo/AirDrop/Mail…), app Tệp (Files → VAR Cam → Logs), hoặc tablet hỏi `GET /log`.
enum AppLog {
    private static let queue = DispatchQueue(label: "varcam.log", qos: .utility)
    private static var handle: FileHandle?
    private static var day = ""
    private static var written: UInt64 = 0
    private static let maxPerDay: UInt64 = 8 * 1024 * 1024
    /// File của ngày đang ghi, mở sẵn cho trình bắt lỗi văng app (chỉ được dùng hàm write() trong lúc đó).
    private static var crashFd: Int32 = -1

    static var dir: URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private static let stamp: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "HH:mm:ss.SSS"; return f
    }()
    private static let dayFmt: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"; return f
    }()

    /// Ghi 1 dòng. Gọi từ luồng nào cũng được.
    static func log(_ tag: String, _ msg: String) {
        let now = Date()
        queue.async {
            let d = dayFmt.string(from: now)
            if d != day { open(d) }
            guard let h = handle else { return }
            if written > maxPerDay { return }
            let line = "\(stamp.string(from: now)) [\(tag)] \(msg)\n"
            let data = Data(line.utf8)
            h.write(data)
            written += UInt64(data.count)
            if written > maxPerDay { h.write(Data("… (đã quá 8 MB trong ngày, ngừng ghi tới hết ngày)\n".utf8)) }
        }
    }

    private static func open(_ d: String) {
        handle?.closeFile(); handle = nil
        if crashFd >= 0 { close(crashFd); crashFd = -1 }
        day = d
        let url = dir.appendingPathComponent("varcam-\(d).log")
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        handle = try? FileHandle(forWritingTo: url)
        written = handle?.seekToEndOfFile() ?? 0
        crashFd = Darwin.open(url.path, O_WRONLY | O_APPEND)
        // Xoá nhật ký cũ hơn 7 ngày
        let old = Date().addingTimeInterval(-7 * 86_400)
        for f in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            if f.lastPathComponent.hasPrefix("varcam-"), let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate, m < old {
                try? FileManager.default.removeItem(at: f)
            }
        }
    }

    // MARK: - Mở app / văng app

    private static let runningKey = "varcam.log.running"

    /// Gọi 1 lần lúc mở app.
    static func start() {
        let d = UserDefaults.standard
        if let prev = d.string(forKey: runningKey) {
            log("app", "⚠ LẦN TRƯỚC APP BỊ TẮT BẤT THƯỜNG (mở lúc \(prev)): văng app, hoặc iOS tắt vì quá nóng / hết bộ nhớ / treo")
        }
        d.set(dayFmt.string(from: Date()) + " " + stamp.string(from: Date()), forKey: runningKey)
        let info = Bundle.main.infoDictionary
        log("app", "▶ mở app VAR Cam \(info?["CFBundleShortVersionString"] ?? "?") (\(AppModel.build)) · \(model()) · iOS \(UIDevice.current.systemVersion)" +
            " · nhiệt \(thermalText(ProcessInfo.processInfo.thermalState))" +
            (ProcessInfo.processInfo.isLowPowerModeEnabled ? " · đang bật Nguồn điện thấp" : ""))
        queue.sync { if day.isEmpty { open(dayFmt.string(from: Date())) } }
        installCrashHandlers()
        #if !VARCAM_LITE
        if #available(iOS 14.0, *) { MXMetricManager.shared.add(Metrics.shared) }
        #endif
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil) { _ in
            log("app", "⚠ iOS báo sắp hết bộ nhớ (\(memoryMB()) MB)")
        }
        NotificationCenter.default.addObserver(forName: Notification.Name.NSProcessInfoPowerStateDidChange, object: nil, queue: nil) { _ in
            log("app", ProcessInfo.processInfo.isLowPowerModeEnabled ? "bật Nguồn điện thấp" : "tắt Nguồn điện thấp")
        }
    }

    /// App rời màn hình / tắt đúng cách (không tính là văng).
    static func cleanExit(_ why: String) {
        UserDefaults.standard.removeObject(forKey: runningKey)
        log("app", "⏸ \(why)")
    }

    /// App mở lại từ nền.
    static func resumed() {
        UserDefaults.standard.set(dayFmt.string(from: Date()) + " " + stamp.string(from: Date()), forKey: runningKey)
        log("app", "▶ mở lại app")
    }

    private static func installCrashHandlers() {
        NSSetUncaughtExceptionHandler { e in
            let s = "\n!!! VĂNG APP (exception): \(e.name.rawValue) \(e.reason ?? "")\n\(e.callStackSymbols.prefix(25).joined(separator: "\n"))\n"
            AppLog.writeRaw(s)
        }
        for sig in [SIGABRT, SIGILL, SIGSEGV, SIGFPE, SIGBUS, SIGTRAP] {
            signal(sig) { s in
                // Trong lúc văng chỉ được gọi write(): ghi 1 dòng cố định rồi để iOS tắt app như bình thường
                let msg: StaticString
                switch s {
                case SIGABRT: msg = "\n!!! VĂNG APP: SIGABRT\n"
                case SIGSEGV: msg = "\n!!! VĂNG APP: SIGSEGV (truy cập bộ nhớ sai)\n"
                case SIGBUS: msg = "\n!!! VĂNG APP: SIGBUS\n"
                case SIGTRAP: msg = "\n!!! VĂNG APP: SIGTRAP (lỗi Swift: nil / tràn số / ngoài mảng)\n"
                case SIGILL: msg = "\n!!! VĂNG APP: SIGILL\n"
                default: msg = "\n!!! VĂNG APP: tín hiệu khác\n"
                }
                if AppLog.crashFdForSignal >= 0 { _ = write(AppLog.crashFdForSignal, msg.utf8Start, msg.utf8CodeUnitCount) }
                signal(s, SIG_DFL)
                raise(s)
            }
        }
    }

    fileprivate static var crashFdForSignal: Int32 { crashFd }

    private static func writeRaw(_ s: String) {
        guard crashFd >= 0 else { return }
        let d = Array(s.utf8)
        _ = d.withUnsafeBytes { write(crashFd, $0.baseAddress, d.count) }
    }

    // MARK: - Xuất

    /// Gộp nhật ký [days] ngày gần nhất (mới nhất ở cuối) + thông tin máy thành 1 file để gửi đi.
    static func exportFile(name: String, status: String, days: Int = 3) -> URL? {
        queue.sync { handle?.synchronizeFile() }
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("varcam-") && $0.pathExtension == "log" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }.suffix(days)
        var out = "VAR Cam — nhật ký xuất lúc \(dayFmt.string(from: Date())) \(stamp.string(from: Date()))\n" +
            "Máy: \(model()) · iOS \(UIDevice.current.systemVersion) · tên trên tablet: \(name) · bản \(AppModel.build)\n" +
            "Bây giờ: \(status)\n\n"
        for f in files {
            out += "===== \(f.lastPathComponent) =====\n"
            out += (try? String(contentsOf: f, encoding: .utf8)) ?? "(không đọc được)\n"
            out += "\n"
        }
        let safe = name.replacingOccurrences(of: "[^A-Za-z0-9]+", with: "-", options: .regularExpression)
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd-HHmm"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("VarCam-nhatky-\(safe)-\(f.string(from: Date())).txt")
        do { try out.write(to: url, atomically: true, encoding: .utf8) } catch { return nil }
        log("app", "xuất nhật ký (\(out.utf8.count / 1024) KB)")
        return url
    }

    /// Phần cuối nhật ký hôm nay (cho tablet hỏi `GET /log`).
    static func tail(maxBytes: Int = 400_000) -> String {
        queue.sync {
            handle?.synchronizeFile()
            let url = dir.appendingPathComponent("varcam-\(day).log")
            guard let data = try? Data(contentsOf: url) else { return "" }
            let d = data.count > maxBytes ? data.suffix(maxBytes) : data
            return String(decoding: d, as: UTF8.self)
        }
    }

    /// Mở bảng chia sẻ của iOS (Zalo, Messenger, AirDrop, Mail, Lưu vào Tệp…) với file nhật ký.
    static func share(name: String, status: String, from source: UIView? = nil) {
        guard let url = exportFile(name: name, status: status) else { return }
        guard var top = UIApplication.shared.windows.first(where: { $0.isKeyWindow })?.rootViewController else { return }
        while let p = top.presentedViewController { top = p }
        let vc = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let pop = vc.popoverPresentationController {
            pop.sourceView = source ?? top.view
            pop.sourceRect = source?.bounds ?? CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
        }
        top.present(vc, animated: true)
    }

    // MARK: - Tiện ích

    static func model() -> String {
        var u = utsname(); uname(&u)
        return withUnsafePointer(to: &u.machine) { $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) } }
    }

    static func memoryMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return r == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : -1
    }

    static func thermalText(_ t: ProcessInfo.ThermalState) -> String {
        switch t {
        case .nominal: return "bình thường"
        case .fair: return "hơi ấm"
        case .serious: return "NÓNG"
        case .critical: return "QUÁ NÓNG"
        @unknown default: return "?"
        }
    }
}

#if !VARCAM_LITE
/// Báo cáo của iOS về lần văng / treo / tắt vì nóng trước đó (iOS gửi lúc mở app lần sau) → ghi vào nhật ký.
@available(iOS 14.0, *)
private final class Metrics: NSObject, MXMetricManagerSubscriber {
    static let shared = Metrics()
    func didReceive(_ payloads: [MXMetricPayload]) {
        for p in payloads {
            if let e = p.applicationExitMetrics {
                let f = e.foregroundExitData, b = e.backgroundExitData
                let crashes: Int = f.cumulativeBadAccessExitCount + f.cumulativeIllegalInstructionExitCount + f.cumulativeAbnormalExitCount
                var t = "thống kê thoát app (24 h): bình thường \(f.cumulativeNormalAppExitCount), văng \(crashes)"
                t += ", treo \(f.cumulativeAppWatchdogExitCount), hết RAM \(f.cumulativeMemoryResourceLimitExitCount)"
                t += " · khi chạy nền: tắt vì RAM \(b.cumulativeMemoryPressureExitCount), treo \(b.cumulativeAppWatchdogExitCount)"
                AppLog.log("ios", t)
            }
        }
    }
    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for p in payloads {
            for c in p.crashDiagnostics ?? [] {
                AppLog.log("ios", "BÁO CÁO VĂNG APP: \(c.exceptionType.map { "loại \($0)" } ?? "") \(c.signal.map { "tín hiệu \($0)" } ?? "") \(c.terminationReason ?? "")\n" +
                    String(decoding: c.callStackTree.jsonRepresentation().prefix(20_000), as: UTF8.self))
            }
            for h in p.hangDiagnostics ?? [] {
                AppLog.log("ios", "BÁO CÁO TREO APP \(h.hangDuration)\n" + String(decoding: h.callStackTree.jsonRepresentation().prefix(10_000), as: UTF8.self))
            }
        }
    }
}
#endif
