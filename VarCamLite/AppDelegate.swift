import UIKit

/// VarCam Lite: cùng lõi quay + phát hình với VarCam, giao diện UIKit để chạy được trên iOS 12 (iPhone 5s / 6 / 6 Plus).
@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let w = TouchWindow(frame: UIScreen.main.bounds)
        w.backgroundColor = .black
        w.rootViewController = LiteViewController()
        w.makeKeyAndVisible()
        window = w
        return true
    }
}

/// Cửa sổ báo mỗi lần chạm cho AppModel (tính lại giờ tự tắt màn hình).
final class TouchWindow: UIWindow {
    override func sendEvent(_ event: UIEvent) {
        if event.type == .touches { AppModel.current?.poke() }
        super.sendEvent(event)
    }
}
