package com.rankchord.nuwa.nativeapp.service

import org.json.JSONArray
import org.json.JSONObject

/**
 * 模块职责：`org.json` 安全字符串读取扩展，修复 Android 内置 `JSONObject.optString` 将 `JSONObject.NULL` 误转为字面量 `"null"` 的陷阱。
 * 调用链与依赖：被 `service/` 包内所有归档、迁移、角色卡及压缩摘要 JSON 解析模块广泛调用。
 * 核心约束与容错边界：仅当键缺失或显式为 JSON `null` 时返回 [fallback]；若用户真实发送了文本内容 `"null"`，则原样保留绝不误杀。
 */
internal fun JSONObject.textOr(key: String, fallback: String = ""): String =
    if (isNull(key)) fallback else optString(key, fallback)

/** 安全读取 [JSONArray] 指定下标处的字符串，若元素为 JSON `null` 或越界则返回 [fallback]。 */
internal fun JSONArray.textOr(index: Int, fallback: String = ""): String =
    if (isNull(index)) fallback else optString(index, fallback)
