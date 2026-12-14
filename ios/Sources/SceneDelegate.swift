import UIKit

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {

    var window: UIWindow?

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }

        let list = DeviceListViewController()
        let navigation = UINavigationController(rootViewController: list)

        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = navigation
        // The stream is the point of the app; a light chrome flashing between screens is
        // worse than pinning the whole app to dark.
        window.overrideUserInterfaceStyle = .dark
        window.backgroundColor = .black
        self.window = window
        window.makeKeyAndVisible()
    }
}
