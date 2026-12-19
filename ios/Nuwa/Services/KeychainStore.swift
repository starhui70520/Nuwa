import Foundation
import Security

/// 模块职责：封装 iOS 系统 Keychain（`kSecClassGenericPassword`）凭据存取服务，负责 API Key、账号 Token 等敏感字符串的落盘与读取。
/// 调用链与依赖：上游由 `SettingsStore`、`RankChordAccountService` 等状态存储调用；下游依赖 Apple `Security` 框架（`SecItemCopyMatching` / `SecItemUpdate` / `SecItemAdd` / `SecItemDelete`）。
/// 核心约束：
/// 1. 所有 Keychain I/O 均串行化在私有 `ioQueue`（`.utility` QoS）上执行，防止并发读写竞态。
/// 2. 统一采用 `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` 访问级别，保证设备首次解锁后后台续流可用且禁止跨设备备份迁移。
/// 3. 写入空字符串时自动语义化为删除对应 `account` 条目。
enum KeychainStore {
    /// Keychain 服务命名空间常量，隔离本应用凭据。
    private static let service = "com.rankchord.nuwa"
    /// 串行化所有 Keychain 增删改查操作的后台队列。
    private static let ioQueue = DispatchQueue(label: "com.rankchord.nuwa.keychain", qos: .utility)

    /// 异步写入或清除指定账号键下的敏感字符串（不阻塞主线程 UI）。
    /// - Parameters:
    ///   - value: 待保存明文；若为空字符串则触发删除。
    ///   - account: Keychain `kSecAttrAccount` 键名。
    static func save(_ value: String, account: String) {
        let copy = value
        ioQueue.async {
            writeSync(copy, account: account)
        }
    }

    /// 同步写入或清除指定账号键下的敏感字符串，返回操作是否成功。
    /// - Parameters:
    ///   - value: 待保存明文；若为空字符串则触发删除。
    ///   - account: Keychain `kSecAttrAccount` 键名。
    /// - Returns: Keychain 写入或删除成功（含目标本不存在）时返回 `true`。
    static func saveSynchronously(_ value: String, account: String) -> Bool {
        ioQueue.sync { writeSync(value, account: account) }
    }

    /// 在 `ioQueue` 内执行实际的 Keychain 更新/插入/删除逻辑：先尝试 `SecItemUpdate`，未命中时回退至 `SecItemAdd`。
    @discardableResult
    private static func writeSync(_ value: String, account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        guard !value.isEmpty else {
            let status = SecItemDelete(query as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let data = Data(value.utf8)
        let updateAttrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, updateAttrs as CFDictionary)
        if status == errSecItemNotFound {
            var insert = query
            insert[kSecValueData as String] = data
            insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return SecItemAdd(insert as CFDictionary, nil) == errSecSuccess
        }
        return status == errSecSuccess
    }

    /// 同步读取指定账号键下的 UTF-8 凭据字符串；未命中或解码失败时返回 `nil`。
    static func load(account: String) -> String? {
        ioQueue.sync {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]
            var result: AnyObject?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            guard status == errSecSuccess, let data = result as? Data else {
                return nil
            }
            return String(data: data, encoding: .utf8)
        }
    }
}
