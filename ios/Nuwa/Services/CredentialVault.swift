import Foundation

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

struct CredentialVault {
    var load: (String) -> String?
    var save: (String, String) -> Bool

    static let device = CredentialVault(load: { KeychainStore.load(account: $0) },
                                        save: { KeychainStore.saveSynchronously($0, account: $1) })

    enum Failure: LocalizedError {
        case unavailable
        var errorDescription: String? { "无法安全保存登录信息，请解锁设备后重试" }
    }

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
