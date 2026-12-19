/// 模块职责：定义模型服务商连接配置档案（`ProviderProfile`）、RankChord 账号原子会话快照（`RankChordSession`）以及可注入底层钥匙串后端的泛型强类型凭据保险箱（`CredentialVault`）。
/// 调用链与依赖：由 `SettingsStore` 与 `RankChordAccountService` 调用，生产环境默认绑定 `KeychainStore`（`CredentialVault.device`）。
/// 核心约束与不变量：RankChord 的旋转双令牌（`access`/`refresh`）、用户资料与托管 API Key 必须绑定在同一个钥匙串条目内原子序列化写入，写入失败时保持旧已提交账号完好；`readRecord` 必须严格区分“旧版从未写入过合并记录（`present == false`）”与“记录存在但解码失败（`present == true, value == nil`）”，后者严禁回退读取旧版散装遗留 Key 以防凭据错配复活。

import Foundation

/// 自定义或预设 API 服务商的协议、端点、模型与密钥组合档案。
struct ProviderProfile: Codable, Equatable {
    var api: ApiProtocol
    var baseURL: String
    var model: String
    var key: String
}

/// One Keychain item binds the rotating token pair, profile and managed key to each other.
/// A failed write leaves the previously committed account intact.
struct RankChordSession: Codable, Equatable {
    var access = ""
    var refresh = ""
    var expiresAt: TimeInterval = 0
    var sessionId = ""
    var user: RankChordAccountUser?
    var managedKey = ""
    var managedKeyId = ""
    var quotaMode = "unlimited"

    var signedIn: Bool {
        !((user?.id ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            && (!refresh.isEmpty || !access.isEmpty)
    }
}

/// 封装钥匙串同步读写闭包的轻量级类型安全凭据存取器。
struct CredentialVault {
    var load: (String) -> String?
    var save: (String, String) -> Bool

    static let device = CredentialVault(load: { KeychainStore.load(account: $0) },
                                        save: { KeychainStore.saveSynchronously($0, account: $1) })

    enum Failure: LocalizedError {
        case unavailable
        var errorDescription: String? { "无法安全保存登录信息，请解锁设备后重试" }
    }

    /// 将可编码凭据结构序列化为 UTF-8 JSON 并同步提交至指定钥匙串账户名，设备未解锁或写入失败时抛出 `Failure.unavailable`。
    func commit<T: Encodable>(_ value: T, account: String) throws {
        let encoded = try JSONEncoder().encode(value)
        guard save(String(decoding: encoded, as: UTF8.self), account) else { throw Failure.unavailable }
    }

    /// Distinguish an older installation with no combined record from a present
    /// but unreadable record. The latter must not resurrect a different legacy key.
    func readRecord<T: Decodable>(_ type: T.Type, account: String) -> (present: Bool, value: T?) {
        guard let value = load(account), !value.isEmpty else { return (false, nil) }
        return (true, try? JSONDecoder().decode(type, from: Data(value.utf8)))
    }

    func restore<T: Decodable>(_ type: T.Type, account: String) -> T? {
        readRecord(type, account: account).value
    }
}
