import Foundation

// iOS 12 không có Combine/SwiftUI. Hai khai báo dưới đây thay cho ObservableObject và @Published
// để AppModel dùng chung code với bản thường: mỗi lần trạng thái đổi → báo giao diện vẽ lại (gộp trong 1 vòng main).

protocol ObservableObject: AnyObject {}

enum LiteBus {
    static let changed = Notification.Name("varcam.lite.changed")
    private static var pending = false

    static func post() {
        if Thread.isMainThread { schedule() } else { DispatchQueue.main.async { schedule() } }
    }

    private static func schedule() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async {
            pending = false
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }
}

@propertyWrapper
struct Published<Value> {
    private var value: Value

    init(wrappedValue: Value) { value = wrappedValue }

    var wrappedValue: Value {
        get { value }
        set {
            value = newValue
            LiteBus.post()
        }
    }
}
