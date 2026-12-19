package com.rankchord.nuwa.nativeapp.data

import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.UserLocation
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * 模块职责：地理位置省市目录数据、旧版 WebView 6 位 GB2260 行政区划码兼容解析器与 `latest_reminder` 环境提示串构造/归一化工具。
 * 调用链与依赖：被位置设置界面、[ProviderRequests.currentText] 与 [AiStreamClient.executeAnthropicStream] 调用。
 * 核心约束：无缝兼容从旧版 WebView 升级继承的数字行政区划码（如 `440300` -> `深圳市`），防止向模型发送原始数字代码；
 * 同时将跨端导入历史中的 `iOS` 平台标识归一化为 `App` 以提升前缀缓存命中率。
 */

/** 国家或地区选项模型。 */
data class LocationRegion(val code: String, val zh: String, val en: String) {
    fun label(locale: AppLocale): String = if (locale == AppLocale.EN_US) en else zh
}

/** 中国省级行政区及其下辖常见城市列表模型。 */
data class LocationProvince(val name: String, val cities: List<String>)

/** 静态地区名录与对话时空环境提醒（`latest_reminder`）格式化器。 */
object LocationCatalog {
    private const val REMINDER_PLATFORM = "App"

    val regions: List<LocationRegion> = listOf(
        LocationRegion("CN", "中国大陆", "China"),
        LocationRegion("HK", "中国香港", "Hong Kong"),
        LocationRegion("TW", "中国台湾", "Taiwan"),
        LocationRegion("US", "美国", "United States"),
        LocationRegion("JP", "日本", "Japan"),
        LocationRegion("SG", "新加坡", "Singapore"),
        LocationRegion("GB", "英国", "United Kingdom"),
        LocationRegion("CA", "加拿大", "Canada"),
        LocationRegion("AU", "澳大利亚", "Australia"),
        LocationRegion("DE", "德国", "Germany"),
        LocationRegion("FR", "法国", "France"),
        LocationRegion("KR", "韩国", "South Korea"),
    )

    val chinaProvinces: List<LocationProvince> = listOf(
        LocationProvince("北京市", listOf("北京市")),
        LocationProvince("上海市", listOf("上海市")),
        LocationProvince("天津市", listOf("天津市")),
        LocationProvince("重庆市", listOf("重庆市")),
        LocationProvince("广东省", listOf("广州市", "深圳市", "珠海市", "佛山市", "东莞市", "中山市", "惠州市")),
        LocationProvince("浙江省", listOf("杭州市", "宁波市", "温州市", "嘉兴市", "绍兴市", "金华市")),
        LocationProvince("江苏省", listOf("南京市", "苏州市", "无锡市", "常州市", "南通市", "徐州市")),
        LocationProvince("四川省", listOf("成都市", "绵阳市", "德阳市", "宜宾市", "乐山市")),
        LocationProvince("湖北省", listOf("武汉市", "宜昌市", "襄阳市", "荆州市")),
        LocationProvince("湖南省", listOf("长沙市", "株洲市", "湘潭市", "衡阳市", "岳阳市")),
        LocationProvince("福建省", listOf("福州市", "厦门市", "泉州市", "漳州市")),
        LocationProvince("山东省", listOf("济南市", "青岛市", "烟台市", "潍坊市", "威海市")),
        LocationProvince("河南省", listOf("郑州市", "洛阳市", "开封市", "南阳市")),
        LocationProvince("河北省", listOf("石家庄市", "唐山市", "保定市", "廊坊市", "秦皇岛市")),
        LocationProvince("陕西省", listOf("西安市", "咸阳市", "宝鸡市", "延安市")),
        LocationProvince("辽宁省", listOf("沈阳市", "大连市", "鞍山市")),
        LocationProvince("吉林省", listOf("长春市", "吉林市")),
        LocationProvince("黑龙江省", listOf("哈尔滨市", "齐齐哈尔市", "大庆市")),
        LocationProvince("安徽省", listOf("合肥市", "芜湖市", "蚌埠市")),
        LocationProvince("江西省", listOf("南昌市", "赣州市", "九江市")),
        LocationProvince("云南省", listOf("昆明市", "大理市", "丽江市")),
        LocationProvince("贵州省", listOf("贵阳市", "遵义市")),
        LocationProvince("广西壮族自治区", listOf("南宁市", "桂林市", "柳州市")),
        LocationProvince("山西省", listOf("太原市", "大同市")),
        LocationProvince("内蒙古自治区", listOf("呼和浩特市", "包头市")),
        LocationProvince("海南省", listOf("海口市", "三亚市")),
        LocationProvince("甘肃省", listOf("兰州市", "天水市")),
        LocationProvince("新疆维吾尔自治区", listOf("乌鲁木齐市")),
        LocationProvince("宁夏回族自治区", listOf("银川市")),
        LocationProvince("青海省", listOf("西宁市")),
        LocationProvince("西藏自治区", listOf("拉萨市")),
    )

    // Resolves legacy WebView 6-digit GB2260 administrative codes (e.g. "310100" -> "上海市", "440300" -> "深圳市")
    // so in-place upgraded sessions never emit raw numeric codes into `latest_reminder`.
    private val legacyProvinceByPrefix: Map<String, String> = mapOf(
        "11" to "北京市", "12" to "天津市", "13" to "河北省", "14" to "山西省", "15" to "内蒙古自治区",
        "21" to "辽宁省", "22" to "吉林省", "23" to "黑龙江省", "31" to "上海市", "32" to "江苏省",
        "33" to "浙江省", "34" to "安徽省", "35" to "福建省", "36" to "江西省", "37" to "山东省",
        "41" to "河南省", "42" to "湖北省", "43" to "湖南省", "44" to "广东省", "45" to "广西壮族自治区",
        "46" to "海南省", "50" to "重庆市", "51" to "四川省", "52" to "贵州省", "53" to "云南省",
        "54" to "西藏自治区", "61" to "陕西省", "62" to "甘肃省", "63" to "青海省", "64" to "宁夏回族自治区",
        "65" to "新疆维吾尔自治区", "71" to "中国台湾", "81" to "中国香港", "82" to "中国澳门",
    )

    private val legacyCityByCode: Map<String, String> = mapOf(
        "110100" to "北京市", "120100" to "天津市", "310100" to "上海市", "500100" to "重庆市",
        "130100" to "石家庄市", "130200" to "唐山市", "130300" to "秦皇岛市", "130600" to "保定市", "131000" to "廊坊市",
        "140100" to "太原市", "140200" to "大同市", "150100" to "呼和浩特市", "150200" to "包头市",
        "210100" to "沈阳市", "210200" to "大连市", "210300" to "鞍山市",
        "220100" to "长春市", "220200" to "吉林市", "230100" to "哈尔滨市", "230200" to "齐齐哈尔市", "230600" to "大庆市",
        "320100" to "南京市", "320200" to "无锡市", "320300" to "徐州市", "320400" to "常州市", "320500" to "苏州市", "320600" to "南通市",
        "330100" to "杭州市", "330200" to "宁波市", "330300" to "温州市", "330400" to "嘉兴市", "330600" to "绍兴市", "330700" to "金华市",
        "340100" to "合肥市", "340200" to "芜湖市", "340300" to "蚌埠市",
        "350100" to "福州市", "350200" to "厦门市", "350500" to "泉州市", "350600" to "漳州市",
        "360100" to "南昌市", "360400" to "九江市", "360700" to "赣州市",
        "370100" to "济南市", "370200" to "青岛市", "370600" to "烟台市", "370700" to "潍坊市", "371000" to "威海市",
        "410100" to "郑州市", "410200" to "开封市", "410300" to "洛阳市", "411300" to "南阳市",
        "420100" to "武汉市", "420500" to "宜昌市", "420600" to "襄阳市", "421000" to "荆州市",
        "430100" to "长沙市", "430200" to "株洲市", "430300" to "湘潭市", "430400" to "衡阳市", "430600" to "岳阳市",
        "440100" to "广州市", "440300" to "深圳市", "440400" to "珠海市", "440600" to "佛山市", "441300" to "惠州市", "441900" to "东莞市", "442000" to "中山市",
        "450100" to "南宁市", "450200" to "柳州市", "450300" to "桂林市",
        "460100" to "海口市", "460200" to "三亚市",
        "510100" to "成都市", "510600" to "德阳市", "510700" to "绵阳市", "511100" to "乐山市", "511500" to "宜宾市",
        "520100" to "贵阳市", "520300" to "遵义市",
        "530100" to "昆明市", "530700" to "丽江市", "532900" to "大理白族自治州",
        "540100" to "拉萨市",
        "610100" to "西安市", "610300" to "宝鸡市", "610400" to "咸阳市", "610600" to "延安市",
        "620100" to "兰州市", "620500" to "天水市", "630100" to "西宁市", "640100" to "银川市", "650100" to "乌鲁木齐市",
    )

    private fun resolveChinaPlaceOrLegacyCode(raw: String?): String? {
        val clean = raw?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        if (clean.all { it.isDigit() }) {
            legacyCityByCode[clean]?.let { return it }
            if (clean.length >= 2) {
                legacyProvinceByPrefix[clean.substring(0, 2)]?.let { return it }
            }
            return null
        }
        return clean
    }

    /** 将 [UserLocation] 解析为当前界面语言下的可读地名（自动翻译旧版 GB2260 数字编码）。 */
    fun displayName(location: UserLocation?, locale: AppLocale): String {
        if (location == null) return if (locale == AppLocale.ZH_CN) "未设置" else "Not set"
        if (location.region == "CN" && locale == AppLocale.ZH_CN) {
            resolveChinaPlaceOrLegacyCode(location.city)?.let { return it }
            resolveChinaPlaceOrLegacyCode(location.province)?.let { return it }
        }
        regions.firstOrNull { it.code == location.region }?.let { return it.label(locale) }
        return location.region
    }

    /** 生成五元组格式的时空环境提醒字符串：`yyyy-MM-dd,星期,地名,App,语言`。 */
    fun createLatestReminder(
        locale: AppLocale,
        location: UserLocation?,
        now: Date = Date(),
    ): String {
        val dateStr = SimpleDateFormat("yyyy-MM-dd", Locale.US).format(now)
        val javaLocale = if (locale == AppLocale.EN_US) Locale.US else Locale.SIMPLIFIED_CHINESE
        val weekday = SimpleDateFormat("EEEE", javaLocale).format(now)
        val locName = if (location != null) displayName(location, locale) else ""
        val langName = if (locale == AppLocale.ZH_CN) "中文" else "English"
        return listOf(dateStr, weekday, locName, REMINDER_PLATFORM, langName).joinToString(",")
    }

    /** 将跨端导入记录中的平台字段（如 `iOS`）归一化为统一的 `App` 标识。 */
    fun normalizeLatestReminder(reminder: String): String {
        val fields = reminder.split(",").toMutableList()
        if (fields.size == 5 && fields[3] == "iOS") {
            fields[3] = REMINDER_PLATFORM
            return fields.joinToString(",")
        }
        return reminder
    }
}
