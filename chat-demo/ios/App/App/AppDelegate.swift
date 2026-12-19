/// 模块职责：Nuwa iOS 应用程序生命周期委托（UIApplicationDelegate），负责应用进程级启动与多窗口 UIScene 会话配置派发。
/// 调用链与依赖：由 UIKit `@UIApplicationMain` 作为进程主入口创建；连接窗口场景时将代理类绑定至 `SceneDelegate`。
/// 核心约束：窗口与 Capacitor Bridge 的实际挂载均由 `SceneDelegate` 负责，此处仅维护应用级生命周期回调与默认 Scene 配置。
import UIKit
import Capacitor

/// iOS 宿主应用主委托，协调应用生命周期事件与 SceneConfiguration 构建。
@UIApplicationMain
class AppDelegate: UIResponder, UIApplicationDelegate {

    var window: UIWindow?

    /// 应用完成冷启动初始化后的定制扩展入口。
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        // Override point for customization after application launch.
        return true
    }

    /// 应用即将由前台活跃态转为非活跃态（如来电、下拉通知中心或即将退后台）。
    func applicationWillResignActive(_ application: UIApplication) {
        // Sent when the application is about to move from active to inactive state. This can occur for certain types of temporary interruptions (such as an incoming phone call or SMS message) or when the user quits the application and it begins the transition to the background state.
        // Use this method to pause ongoing tasks, disable timers, and invalidate graphics rendering callbacks. Games should use this method to pause the game.
    }

    /// 应用已完全退入后台生命周期回调。
    func applicationDidEnterBackground(_ application: UIApplication) {
        // Use this method to release shared resources, save user data, invalidate timers, and store enough application state information to restore your application to its current state in case it is terminated later.
        // If your application supports background execution, this method is called instead of applicationWillTerminate: when the user quits.
    }

    /// 应用即将从后台恢复至前台过渡回调。
    func applicationWillEnterForeground(_ application: UIApplication) {
        // Called as part of the transition from the background to the active state; here you can undo many of the changes made on entering the background.
    }

    /// 应用已进入前台活跃态生命周期回调。
    func applicationDidBecomeActive(_ application: UIApplication) {
        // Restart any tasks that were paused (or not yet started) while the application was inactive. If the application was previously in the background, optionally refresh the user interface.
    }

    /// 应用即将被系统终止时的清理回调。
    func applicationWillTerminate(_ application: UIApplication) {
        // Called when the application is about to terminate. Save data if appropriate. See also applicationDidEnterBackground:.
    }

    /// 为新连接的窗口场景构建默认配置并指定 `SceneDelegate` 作为场景代理。
    func application(_ application: UIApplication,
                     configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: "Default Configuration",
                                          sessionRole: connectingSceneSession.role)
        config.delegateClass = SceneDelegate.self
        return config
    }
}
