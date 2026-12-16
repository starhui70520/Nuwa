import Foundation

enum StorefrontLookup {
    /// StoreKit exposes ISO 3166 alpha-3. Apple's lookup API expects alpha-2.
    static func country(_ storefront: String?, fallback: String?) -> String? {
        for raw in [storefront, fallback].compactMap({ $0 }) {
            let code = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard (2...3).contains(code.utf8.count), code.utf8.allSatisfy({ (65...90).contains($0) }) else { continue }
            let locale = Locale(identifier: "en_\(code)")
            let region: String?
            if #available(iOS 16.0, *) { region = locale.region?.identifier }
            else { region = locale.regionCode }
            if let region, region.utf8.count == 2 { return region.lowercased() }
        }
        return nil
    }

    static func url(bundleID: String, storefront: String?, region: String?) -> URL? {
        var components = URLComponents(string: "https://itunes.apple.com/lookup")
        var query = [URLQueryItem(name: "bundleId", value: bundleID)]
        if let country = country(storefront, fallback: region) { query.append(URLQueryItem(name: "country", value: country)) }
        components?.queryItems = query
        return components?.url
    }
}
