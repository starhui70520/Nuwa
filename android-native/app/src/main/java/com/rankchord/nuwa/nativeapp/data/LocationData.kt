package com.rankchord.nuwa.nativeapp.data

import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.UserLocation
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

data class LocationRegion(val code: String, val zh: String, val en: String) {
    fun label(locale: AppLocale): String = if (locale == AppLocale.EN_US) en else zh
}

data class LocationProvince(val name: String, val cities: List<String>)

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

    fun displayName(location: UserLocation?, locale: AppLocale): String {
        if (location == null) return if (locale == AppLocale.ZH_CN) "未设置" else "Not set"
        if (location.region == "CN" && locale == AppLocale.ZH_CN) {
            location.city?.takeIf { it.isNotBlank() }?.let { return it }
            location.province?.takeIf { it.isNotBlank() }?.let { return it }
        }
        regions.firstOrNull { it.code == location.region }?.let { return it.label(locale) }
        return location.region
    }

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

    fun normalizeLatestReminder(reminder: String): String {
        val fields = reminder.split(",").toMutableList()
        if (fields.size == 5 && fields[3] == "iOS") {
            fields[3] = REMINDER_PLATFORM
            return fields.joinToString(",")
        }
        return reminder
    }
}
