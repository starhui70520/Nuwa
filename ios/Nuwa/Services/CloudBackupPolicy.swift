import Foundation

enum CloudBackupPolicy {
    static var configuredContainer: String? {
        identifier(Bundle.main.object(forInfoDictionaryKey: "NuwaICloudContainerIdentifier") as? String)
    }

    static func identifier(_ raw: String?) -> String? {
        guard let value = raw, value.hasPrefix("iCloud."), value.count > 7,
              value.range(of: #"^iCloud\.[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*$"#, options: .regularExpression) != nil
        else { return nil }
        return value
    }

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
