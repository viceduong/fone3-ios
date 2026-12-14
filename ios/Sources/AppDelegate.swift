import UIKit

/// There is no storyboard and no SwiftUI: the scene delegate builds the window itself.
///
/// The only job left here is telling UIKit which scene delegate class to use. The plist
/// (`UIApplicationSceneManifest`) names it too, but declaring it in code keeps a
/// hand-edited plist mistake from producing a black screen.
@main
final class AppDelegate: UIResponder, UIApplicationDelegate {

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        true
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(
            name: "Default Configuration",
            sessionRole: connectingSceneSession.role
        )
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}
