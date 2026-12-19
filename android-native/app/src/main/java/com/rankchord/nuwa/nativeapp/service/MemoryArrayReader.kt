package com.rankchord.nuwa.nativeapp.service

import org.json.JSONArray

/**
 * 模块职责：从大模型自由文本回复中唯一定位并提取结构化记忆条目 JSON 数组的容错扫描器。
 * 调用链与依赖：由角色长期记忆抽取与记忆槽解析流程调用。
 * 核心约束与容错边界：
 * 1. 输入长度硬上限 512 KiB、方括号嵌套深度上限 32 层，防止畸形模型输出引发长时间扫描或递归爆炸。
 * 2. 忽略正文散文中的普通方括号引用（如 `[1]`）与对象内部嵌套数组：仅采纳首元素为 `{`、严格通过 `JSONArray` 解析且至少含一个带字符串 `content` 字段元素的顶层数组。
 * 3. 无歧义唯一性约束：若同一段模型回复中出现两个及以上合法候选记忆数组，拒绝猜测并返回 `null`。
 */
internal object MemoryArrayReader {
    /**
     * 在模型输出文本 [text] 中查找唯一合法的记忆对象 [JSONArray]；未找到、超限或存在多处歧义时返回 `null`。
     */
    fun find(text: String): JSONArray? {
        if (text.length > 512 * 1024) return null
        var candidate: JSONArray? = null
        var depth = 0
        var start = 0
        var quoted = false
        var escaped = false
        for ((index, c) in text.withIndex()) {
            if (depth == 0) {
                if (c == '[') {
                    start = index
                    depth = 1
                }
                continue
            }
            if (quoted) {
                if (escaped) escaped = false
                else if (c == '\\') escaped = true
                else if (c == '"') quoted = false
                continue
            }
            when (c) {
                '"' -> quoted = true
                '[' -> if (++depth > 32) return null
                ']' -> if (--depth == 0) {
                    val raw = text.substring(start, index + 1)
                    if (raw.drop(1).trimStart().firstOrNull() != '{') continue
                    val array = try { JSONArray(raw) } catch (_: org.json.JSONException) { continue }
                    if ((0 until array.length()).none { array.optJSONObject(it)?.opt("content") is String }) continue
                    if (candidate != null) return null
                    candidate = array
                }
            }
        }
        return candidate.takeIf { depth == 0 }
    }
}
