import UIKit

/// UIKit SceneDelegate hosting the Pure-Metal `IOSMetalCanvasViewController`, managing 0Hz background
/// Metal suspension and `superspace://pair?...` deep-link URL activation.
final class IOSSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var rootCanvasController: IOSMetalCanvasViewController?

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }

        let canvasVC = IOSMetalCanvasViewController(launchOptions: .parse())
        self.rootCanvasController = canvasVC

        let win = UIWindow(windowScene: windowScene)
        win.backgroundColor = UIColor(red: 0.028, green: 0.030, blue: 0.036, alpha: 1.0)
        win.rootViewController = canvasVC
        win.makeKeyAndVisible()
        self.window = win

        if let incomingURL = connectionOptions.urlContexts.first?.url {
            canvasVC.handleIncomingURL(incomingURL)
        }
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        guard let url = URLContexts.first?.url else { return }
        rootCanvasController?.handleIncomingURL(url)
    }

    func sceneWillEnterForeground(_ scene: UIScene) {
        rootCanvasController?.handleWillEnterForeground()
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        rootCanvasController?.handleDidBecomeActive()
    }

    func sceneWillResignActive(_ scene: UIScene) {
        rootCanvasController?.handleWillResignActive()
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        rootCanvasController?.suspendMetalLoop()
    }
}
