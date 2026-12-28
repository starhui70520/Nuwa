import Foundation

/// 模块职责：管理用户地理位置模型、国家/省市静态目录以及注入对话上下文的 `latestReminder` 环境提示串生成与归一化。
/// 调用链与依赖：上游由 `SettingsStore`、`SettingsView` 位置选择器及聊天请求构建器调用；依赖 `AppLocale` 与 `Foundation` 日期格式化器。
/// 核心约束：
/// 1. 静态共享的 `isoDateFormatter` 非线程安全，格式化调用必须通过 `reminderDateLock`（`NSLock`）互斥保护。
/// 2. 注入模型的平台字段统一归一化为 `"App"`（`normalizeLatestReminder` 负责将历史遗留的 `"iOS"` 第 4 字段重写为 `"App"` 以对齐跨端缓存前缀）。

/// 用户手动配置的位置信息（持久化于 `SettingsStore`）。
struct UserLocation: Codable, Equatable {
    var region: String // ISO code e.g. "CN", "US", "JP", "GB"
    var province: String?
    var city: String?
}

/// 中国大陆省级行政区及其下属城市目录项。
struct LocationProvince: Identifiable, Hashable {
    var id: String { name }
    let name: String
    let cities: [String]
}

/// 国家/地区目录、位置展示名称解析及系统环境提示串（`YYYY-MM-DD,星期,位置,App,语言`）构造器。
enum LocationCatalog {
    private static let reminderPlatform = "App"

    static let regions: [(code: String, zh: String, en: String)] = [
        ("CN", "中国大陆", "China"),
        ("HK", "中国香港", "Hong Kong"),
        ("TW", "中国台湾", "Taiwan"),
        ("US", "美国", "United States"),
        ("JP", "日本", "Japan"),
        ("SG", "新加坡", "Singapore"),
        ("GB", "英国", "United Kingdom"),
        ("CA", "加拿大", "Canada"),
        ("AU", "澳大利亚", "Australia"),
        ("DE", "德国", "Germany"),
        ("FR", "法国", "France"),
        ("KR", "韩国", "South Korea"),
    ]

    static let chinaProvinces: [LocationProvince] = [
        LocationProvince(name: "北京市", cities: ["北京市"]),
        LocationProvince(name: "上海市", cities: ["上海市"]),
        LocationProvince(name: "天津市", cities: ["天津市"]),
        LocationProvince(name: "重庆市", cities: ["重庆市"]),
        LocationProvince(name: "广东省", cities: ["广州市", "深圳市", "珠海市", "佛山市", "东莞市", "中山市", "惠州市"]),
        LocationProvince(name: "浙江省", cities: ["杭州市", "宁波市", "温州市", "嘉兴市", "绍兴市", "金华市"]),
        LocationProvince(name: "江苏省", cities: ["南京市", "苏州市", "无锡市", "常州市", "南通市", "徐州市"]),
        LocationProvince(name: "四川省", cities: ["成都市", "绵阳市", "德阳市", "宜宾市", "乐山市"]),
        LocationProvince(name: "湖北省", cities: ["武汉市", "宜昌市", "襄阳市", "荆州市"]),
        LocationProvince(name: "湖南省", cities: ["长沙市", "株洲市", "湘潭市", "衡阳市", "岳阳市"]),
        LocationProvince(name: "福建省", cities: ["福州市", "厦门市", "泉州市", "漳州市"]),
        LocationProvince(name: "山东省", cities: ["济南市", "青岛市", "烟台市", "潍坊市", "威海市"]),
        LocationProvince(name: "河南省", cities: ["郑州市", "洛阳市", "开封市", "南阳市"]),
        LocationProvince(name: "河北省", cities: ["石家庄市", "唐山市", "保定市", "廊坊市", "秦皇岛市"]),
        LocationProvince(name: "陕西省", cities: ["西安市", "咸阳市", "宝鸡市", "延安市"]),
        LocationProvince(name: "辽宁省", cities: ["沈阳市", "大连市", "鞍山市"]),
        LocationProvince(name: "吉林省", cities: ["长春市", "吉林市"]),
        LocationProvince(name: "黑龙江省", cities: ["哈尔滨市", "齐齐哈尔市", "大庆市"]),
        LocationProvince(name: "安徽省", cities: ["合肥市", "芜湖市", "蚌埠市"]),
        LocationProvince(name: "江西省", cities: ["南昌市", "赣州市", "九江市"]),
        LocationProvince(name: "云南省", cities: ["昆明市", "大理市", "丽江市"]),
        LocationProvince(name: "贵州省", cities: ["贵阳市", "遵义市"]),
        LocationProvince(name: "广西壮族自治区", cities: ["南宁市", "桂林市", "柳州市"]),
        LocationProvince(name: "山西省", cities: ["太原市", "大同市"]),
        LocationProvince(name: "内蒙古自治区", cities: ["呼和浩特市", "包头市"]),
        LocationProvince(name: "海南省", cities: ["海口市", "三亚市"]),
        LocationProvince(name: "甘肃省", cities: ["兰州市", "天水市"]),
        LocationProvince(name: "新疆维吾尔自治区", cities: ["乌鲁木齐市"]),
        LocationProvince(name: "宁夏回族自治区", cities: ["银川市"]),
        LocationProvince(name: "青海省", cities: ["西宁市"]),
        LocationProvince(name: "西藏自治区", cities: ["拉萨市"]),
    ]

    /// 根据当前语言环境格式化用户位置展示文本（中文环境下中国大陆优先展示城市/省份，未配置时返回“未设置”/“Not set”）。
    static func displayName(for location: UserLocation?, locale: AppLocale) -> String {
        guard let location else { return locale == .zhCN ? "未设置" : "Not set" }
        if location.region == "CN" && locale == .zhCN {
            if let city = location.city, !city.isEmpty {
                return city
            }
            if let prov = location.province, !prov.isEmpty {
                return prov
            }
        }
        if let found = regions.first(where: { $0.code == location.region }) {
            return locale == .zhCN ? found.zh : found.en
        }
        return location.region
    }

    private static let reminderDateLock = NSLock()
    private static let isoDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.calendar = Calendar(identifier: .gregorian)
        df.dateFormat = "yyyy-MM-dd"
        return df
    }()

    private static let weekdayFormatters = Dictionary(uniqueKeysWithValues: AppLocale.allCases.map { locale in
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: locale.rawValue)
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "EEEE"
        return (locale.rawValue, formatter)
    })

    /// 生成五元组逗号分隔的环境提示串：`日期,星期,地区名,App,语言`。
    static func createLatestReminder(locale: AppLocale, location: UserLocation?, now: Date = Date()) -> String {
        reminderDateLock.lock()
        let dateStr = isoDateFormatter.string(from: now)
        let weekday = weekdayFormatters[locale.rawValue]?.string(from: now) ?? ""
        reminderDateLock.unlock()

        let locName = location != nil ? displayName(for: location, locale: locale) : ""
        let langName = locale == .zhCN ? "中文" : "English"
        return [dateStr, weekday, locName, reminderPlatform, langName].joined(separator: ",")
    }

    /// 将旧版五元组环境提示串中的 `"iOS"` 平台标识归一化为 `"App"`。
    static func normalizeLatestReminder(_ reminder: String) -> String {
        var fields = reminder.split(separator: ",", omittingEmptySubsequences: false)
        guard fields.count == 5, fields[3] == "iOS" else { return reminder }
        fields[3] = Substring(reminderPlatform)
        return fields.joined(separator: ",")
    }
}
