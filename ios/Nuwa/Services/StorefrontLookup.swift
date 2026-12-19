import Foundation

/// 模块职责：将 StoreKit 返回的 ISO 3166-1 alpha-3 三字母商城地区码转换为 Apple iTunes Lookup API 所需的 alpha-2 双字母国家代码，并构造版本检查查询 URL。
/// 调用链与依赖：上游由设置页“检查更新”流程调用；纯 `Foundation` `Locale` 与 `URLComponents` 转换工具。
/// 核心约束：优先解析 StoreKit 当前店面代码，无效或缺失时回退至系统/用户地区码，仅接受 2~3 位纯大写 ASCII 字母输入且必须经 `Locale` 归一化为精确 2 字符代码。
enum StorefrontLookup {
    /// 将 StoreKit alpha-3（如 `"CHN"` / `"USA"`）或备选地区码归一化为小写的 ISO 3166-1 alpha-2 国家代码（如 `"cn"` / `"us"`）。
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

    /// 构造指向 `itunes.apple.com/lookup` 的应用商店元数据查询 `URL`。
    static func url(bundleID: String, storefront: String?, region: String?) -> URL? {
        var components = URLComponents(string: "https://itunes.apple.com/lookup")
        var query = [URLQueryItem(name: "bundleId", value: bundleID)]
        if let country = country(storefront, fallback: region) { query.append(URLQueryItem(name: "country", value: country)) }
        components?.queryItems = query
        return components?.url
    }
}
