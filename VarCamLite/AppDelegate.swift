import UIKit

/// VarCam Lite: cùng lõi quay + phát hình với VarCam, giao diện UIKit để chạy được trên iOS 12 (iPhone 5s / 6 / 6 Plus).
@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let w = UIWindow(frame: UIScreen.main.bounds)
        w.backgroundColor = .black
        w.rootViewController = LiteViewController()
        w.makeKeyAndVisible()
        window = w
        return true
    }
}
