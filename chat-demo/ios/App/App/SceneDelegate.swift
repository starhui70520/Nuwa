/// 模块职责：Nuwa iOS 窗口场景委托（UIWindowSceneDelegate），负责初始化主 UIWindow、承载 Capacitor WebView 的
/// `CAPBridgeViewController`、注册本地原生插件实例并转发 Deep Link / Universal Link 场景事件。
/// 调用链与依赖：上游由 `AppDelegate` 的 `configurationForConnecting` 指定创建；下游实例化 `CAPBridgeViewController`、
/// `DeepSeekMigrationPlugin` 并委托 `Capacitor.SceneDelegateProxy` 广播 URL 上下文。
/// 核心约束：必须先访问 `bridgeViewController.view` 触发 `loadView` 完成 `CapacitorBridge` 构建后，
/// 调用 `registerPluginInstance(DeepSeekMigrationPlugin())` 才能生效，否则 `bridge` 为 nil 导致插件丢失。
import UIKit
import Capacitor

/// iOS 主窗口场景代理，承载 Capacitor Web 容器与自定义插件注册。
class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    /// 场景连接入口：创建主窗口、初始化 CapacitorBridge、挂载 `DeepSeekMigrationPlugin` 并转发启动连接选项。
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }

        window = UIWindow(windowScene: windowScene)
        let bridgeViewController = CAPBridgeViewController()
        window?.rootViewController = bridgeViewController
        _ = bridgeViewController.view // 触发 loadView 初始化 CapacitorBridge
        bridgeViewController.bridge?.registerPluginInstance(DeepSeekMigrationPlugin())
        window?.makeKeyAndVisible()

        SceneDelegateProxy.shared.scene(scene, willConnectTo: session, options: connectionOptions)
    }

    /// 转发自定义 URL Scheme 打开请求至 Capacitor `SceneDelegateProxy`。
    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        SceneDelegateProxy.shared.scene(scene, openURLContexts: URLContexts)
    }

    /// 转发 Universal Links / NSUserActivity 续接事件至 Capacitor `SceneDelegateProxy`。
    func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
        SceneDelegateProxy.shared.scene(scene, continue: userActivity)
    }
}
