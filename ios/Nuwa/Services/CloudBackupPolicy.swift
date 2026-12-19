/// 模块职责：解析并校验应用 Info.plist 配置的 iCloud Ubiquity 容器标识符，以及在非主线程按系统 iCloud 登录态解析云端备份根目录 URL（`CloudBackupPolicy`）。
/// 调用链与依赖：供 iCloud 云备份/恢复服务在后台队列调用。
/// 核心约束与不变量：容器标识符必须严格符合 `iCloud.<反向域名>` 正则白名单；由于 `FileManager.url(forUbiquityContainerIdentifier:)` 首次挂载可能触发跨进程 IPC 阻塞，严禁在 UI 主线程调用 `container()`。

import Foundation

/// iCloud 云备份容器标识校验与后台目录解析策略。
enum CloudBackupPolicy {
    /// 从主 Bundle `Info.plist` 读取并校验 `NuwaICloudContainerIdentifier` 配置项。
    static var configuredContainer: String? {
        identifier(Bundle.main.object(forInfoDictionaryKey: "NuwaICloudContainerIdentifier") as? String)
    }

    /// 校验字符串是否为合法的 `iCloud.*` 容器标识符格式。
    static func identifier(_ raw: String?) -> String? {
        guard let value = raw, value.hasPrefix("iCloud."), value.count > 7,
              value.range(of: #"^iCloud\.[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*$"#, options: .regularExpression) != nil
        else { return nil }
        return value
    }

    /// 仅在设备已登录 iCloud（`signedIn == true`）且容器 ID 合法时通过 `lookup` 解析容器 URL。
    static func resolve(_ value: String?, signedIn: Bool, lookup: (String) -> URL?) -> URL? {
        guard signedIn, let identifier = identifier(value) else { return nil }
        return lookup(identifier)
    }

    /// Resolving a ubiquity container can block. Only perform it off the UI thread.
    static func container() -> URL? {
        #if os(iOS)
        let manager = FileManager.default
        return resolve(configuredContainer, signedIn: manager.ubiquityIdentityToken != nil) {
            manager.url(forUbiquityContainerIdentifier: $0)
        }
        #else
        return nil
        #endif
    }
}
