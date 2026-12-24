import UIKit

extension Notification.Name {
    static let dctmOpenPDFURL = Notification.Name("dctmOpenPDFURL")
}

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    private var pendingOpenURL: URL?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let window = UIWindow(frame: UIScreen.main.bounds)
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            // Hosted unit tests do not need the WKWebView shell running.
            window.rootViewController = UIViewController()
        } else {
            window.rootViewController = WebViewController()
        }
        window.makeKeyAndVisible()
        self.window = window
        return true
    }

    /// Handle PDF files opened from Files / other apps.
    func application(_ app: UIApplication, open url: URL, options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool {
        guard url.isFileURL else { return false }
        pendingOpenURL = url
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .dctmOpenPDFURL, object: url)
        }
        return true
    }

    func consumePendingOpenURL() -> URL? {
        let url = pendingOpenURL
        pendingOpenURL = nil
        return url
    }
}
