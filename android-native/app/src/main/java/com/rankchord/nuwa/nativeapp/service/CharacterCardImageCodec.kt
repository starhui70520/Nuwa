package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.LoreActivationMode
import com.rankchord.nuwa.nativeapp.model.LoreVisibilityScope
import com.rankchord.nuwa.nativeapp.model.WorldbookEntry
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.EOFException
import java.io.InputStream
import java.nio.charset.StandardCharsets
import java.util.Base64
import java.util.UUID
import java.util.zip.Inflater
import java.util.zip.ZipInputStream

/**
 * 模块职责：业界标准角色卡（SillyTavern / Chub / Character Card Spec V1/V2/V3 PNG、`charx` ZIP、独立 JSON）与 AI 视觉截图提取结果的无损解码器。
 * 调用链与依赖：被 [CharacterCardReader]、[CharacterCreationService.extractCharacterCardFromImage] 与 [StudioPackageCodec] 调用。
 * 核心约束与容错边界：
 * 1. O(1) 像素跳过流式 PNG 扫描（[CharacterCardImageCodec.extractPngCardJson]）：不解码 `IDAT` 位图像素，直接跳过大体积图像块，仅提取 `tEXt`/`zTXt`/`iTXt` 中的 `ccv3`（优先）或 `chara` 块，且单元数据块解压硬上限 4 MiB，保护低内存设备。
 * 2. `.charx` 防 ZIP 炸弹（[CharacterCardImageCodec.parseCharxBytes]）：对归档内所有条目（含未采纳资源）累计核算 64 MiB 解压总预算，并对 `card.json`（4 MiB）与立绘图标（8 MiB）施加独立单文件上限。
 * 3. 完整还原酒馆高阶字段：提取 `extensions.depth_prompt`、系统提示词、历史后指令、对话示例、多开场白及内嵌 `character_book` 世界书，自动替换 `{{char}}` / `<BOT>` 占位符并过滤风格噪音标签生成干净别名。
 */
enum class ImportedCharacterSourceKind(val label: String) {
    PNG_CCV3("PNG 角色卡 (V3)"),
    PNG_CHARA_V2("PNG 角色卡 (V2)"),
    PNG_CHARA_V1("PNG 角色卡 (V1)"),
    CHARX_V3("CHARX 角色卡 (V3)"),
    JSON_CARD("JSON 角色卡"),
    AI_VISION("AI 识图提取"),
}

/** 从各类角色卡容器或 AI 识图中提炼出的标准化角色草稿及内嵌世界书载体。 */
data class ImportedCharacterDraft(
    val name: String,
    val aliases: List<String> = emptyList(),
    val persona: String,
    val openingGreeting: String = "",
    val alternateGreetings: List<String> = emptyList(),
    val embeddedWorldbook: List<WorldbookEntry> = emptyList(),
    val worldbookName: String = "",
    val creatorNotes: String = "",
    val avatarImageBytes: ByteArray? = null,
    val avatarExt: String = "png",
    val sourceKind: ImportedCharacterSourceKind,
)

/** 角色卡导入流程的三态结果：本地/识图解析成功（含立绘路径）、请求用户授权发送普通图片至视觉模型、或失败提示。 */
sealed class CharacterCardImportOutcome {
    data class Success(
        val draft: ImportedCharacterDraft,
        val savedAvatarPath: String?,
        val candidateAvatarPath: String?,
    ) : CharacterCardImportOutcome()

    class AskVision(val host: String, val decide: (Boolean) -> Unit) : CharacterCardImportOutcome()
    data class Failure(val message: String) : CharacterCardImportOutcome()
}

/**
 * Industry-standard Character Card codec (SillyTavern / Chub / Character Card Spec V1 / V2 / V3):
 *
 * 1. Streaming O(1)-RAM PNG chunk scanner: skips pixel `IDAT` payloads without decoding bitmaps,
 *    extracts `tEXt` / `iTXt` / `zTXt` chunks keyed `ccv3` (preferred) or `chara` (fallback),
 *    strictly bounded at 4MB decompressed bytes to guard 4GB low-RAM devices.
 * 2. `.charx` (ZIP V3) card extractor (`card.json` + embedded portrait icon).
 * 3. SillyTavern V1 / V2 / V3 JSON parser (including `extensions.depth_prompt`, `system_prompt`,
 *    `post_history_instructions`, `mes_example`, `alternate_greetings`, and embedded `character_book`).
 * 4. AI Vision JSON response parser for plain text screenshots / metadata-stripped JPEGs.
 */
object CharacterCardImageCodec {

    private val PNG_SIGNATURE = byteArrayOf(
        0x89.toByte(), 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A
    )

    internal const val MAX_METADATA_CHUNK_BYTES = 4 * 1024 * 1024 // 4 MB strict ceiling
    internal const val MAX_JSON_CARD_BYTES = 4 * 1024 * 1024
    internal const val MAX_CHARX_AVATAR_BYTES = 8 * 1024 * 1024

    private val META_SKIP_TAGS = setOf(
        "sfw", "nsfw", "chub", "tavern", "sillytavern", "v1", "v2", "v3", "ccv2", "ccv3",
        "card", "character", "rp", "roleplay", "female", "male", "oc", "original",
        "中文", "汉化", "原创", "示例", "角色卡", "酒馆", "纯爱", "剧情", "日常", "现代", "古风",
        "科幻", "奇幻", "玄幻", "恋爱", "乙女", "女性向", "男性向", "全年龄", "清水", "english", "chinese",
    )

    /** 校验字节数组前 8 字节是否为标准 PNG 文件签名（`89 50 4E 47 0D 0A 1A 0A`）。 */
    fun isPngBytes(bytes: ByteArray): Boolean {
        if (bytes.size < PNG_SIGNATURE.size) return false
        for (i in PNG_SIGNATURE.indices) {
            if (bytes[i] != PNG_SIGNATURE[i]) return false
        }
        return true
    }

    /** 校验字节数组前 4 字节是否为标准 ZIP 本地文件头或空归档尾签名（`PK\x03` / `PK\x05`）。 */
    fun isZipBytes(bytes: ByteArray): Boolean {
        return bytes.size >= 4 &&
            bytes[0] == 0x50.toByte() &&
            bytes[1] == 0x4B.toByte() &&
            (bytes[2] == 0x03.toByte() || bytes[2] == 0x05.toByte())
    }

    /**
     * Streams through PNG chunks without loading `IDAT` pixel data into memory.
     * Prefers `ccv3` (Character Card V3) over `chara` (V1/V2) when both exist.
     */
    fun extractPngCardJson(input: InputStream): Pair<String, Boolean>? {
        val sig = ByteArray(8)
        if (!readFullyOrFalse(input, sig)) return null
        if (!isPngBytes(sig)) return null

        var ccv3Json: String? = null
        var charaJson: String? = null
        val header = ByteArray(8)
        val crcBuf = ByteArray(4)

        while (true) {
            if (!readFullyOrFalse(input, header)) break
            val length = ((header[0].toInt() and 0xFF) shl 24) or
                ((header[1].toInt() and 0xFF) shl 16) or
                ((header[2].toInt() and 0xFF) shl 8) or
                (header[3].toInt() and 0xFF)
            if (length < 0) break

            val isText = header[4] == 't'.code.toByte() &&
                header[5] == 'E'.code.toByte() &&
                header[6] == 'X'.code.toByte() &&
                header[7] == 't'.code.toByte()
            val isITxt = header[4] == 'i'.code.toByte() &&
                header[5] == 'T'.code.toByte() &&
                header[6] == 'X'.code.toByte() &&
                header[7] == 't'.code.toByte()
            val isZTxt = header[4] == 'z'.code.toByte() &&
                header[5] == 'T'.code.toByte() &&
                header[6] == 'X'.code.toByte() &&
                header[7] == 't'.code.toByte()
            val isIend = header[4] == 'I'.code.toByte() &&
                header[5] == 'E'.code.toByte() &&
                header[6] == 'N'.code.toByte() &&
                header[7] == 'D'.code.toByte()

            if ((isText || isITxt || isZTxt) && length in 6..MAX_METADATA_CHUNK_BYTES) {
                val payload = ByteArray(length)
                if (!readFullyOrFalse(input, payload)) break
                readFullyOrFalse(input, crcBuf)

                val extracted = when {
                    isText -> parsePngTextChunk(payload)
                    isZTxt -> parsePngZTxtChunk(payload)
                    else -> parsePngITxtChunk(payload)
                }
                if (extracted != null) {
                    val (kw, decodedJson) = extracted
                    when (kw) {
                        "ccv3" -> if (ccv3Json == null) ccv3Json = decodedJson
                        "chara" -> if (charaJson == null) charaJson = decodedJson
                    }
                }
            } else {
                // Skip chunk payload + 4-byte CRC in O(1) RAM (crucial for huge multi-MB IDAT blocks!)
                val toSkip = length.toLong() + 4L
                if (!skipExact(input, toSkip)) break
            }

            if (isIend) break
        }

        if (!ccv3Json.isNullOrBlank()) return ccv3Json to true
        if (!charaJson.isNullOrBlank()) return charaJson to false
        return null
    }

    /**
     * Convenience wrapper that parses a PNG byte array into an [ImportedCharacterDraft]
     * (preserving the original PNG bytes as the character avatar).
     */
    fun parsePngCardBytes(pngBytes: ByteArray): ImportedCharacterDraft? {
        if (!isPngBytes(pngBytes)) return null
        val (rawJson, isCcv3) = extractPngCardJson(ByteArrayInputStream(pngBytes)) ?: return null
        val draft = parseCharacterCardJson(
            rawJson = rawJson,
            fromPng = true,
            fromCcv3Chunk = isCcv3,
        ) ?: return null
        return draft.copy(
            avatarImageBytes = pngBytes,
            avatarExt = "png",
        )
    }

    /**
     * Parses a `.charx` (ZIP-packaged Character Card V3) byte array (`card.json` + portrait icon).
     */
    fun parseCharxBytes(zipBytes: ByteArray): ImportedCharacterDraft? {
        if (!isZipBytes(zipBytes)) return null
        var cardJson: String? = null
        var iconBytes: ByteArray? = null
        var iconExt = "png"

        // Count bytes from every entry, including ignored assets. ZipInputStream.closeEntry()
        // would otherwise inflate unbounded data after the JSON had already been accepted.
        try {
            ZipInputStream(ByteArrayInputStream(zipBytes)).use { zis ->
                var remaining = 64L * 1024L * 1024L
                val buffer = ByteArray(16 * 1024)
                while (true) {
                    val entry = zis.nextEntry ?: break
                    val norm = entry.name.replace('\\', '/').trimStart('/').lowercase()
                    val ext = norm.substringAfterLast('.', "")
                    val json = !entry.isDirectory && norm == "card.json"
                    val portrait = !entry.isDirectory && iconBytes == null && norm.startsWith("assets/") &&
                        (norm.contains("/icon/") || norm.contains("main.")) &&
                        ext in setOf("png", "jpg", "jpeg", "webp")
                    if (json && cardJson != null) return null
                    val target = if (json || portrait) ByteArrayOutputStream() else null
                    val limit = if (json) MAX_JSON_CARD_BYTES else MAX_CHARX_AVATAR_BYTES
                    while (true) {
                        val count = zis.read(buffer)
                        if (count == -1) break
                        if (count <= 0 || count > remaining) return null
                        remaining -= count
                        if (target != null) {
                            if (target.size() + count > limit) return null
                            target.write(buffer, 0, count)
                        }
                    }
                    if (json) {
                        cardJson = StandardCharsets.UTF_8.newDecoder()
                            .decode(java.nio.ByteBuffer.wrap(checkNotNull(target).toByteArray())).toString()
                    } else if (portrait && checkNotNull(target).size() > 0) {
                        iconBytes = target.toByteArray()
                        iconExt = if (ext == "jpeg") "jpg" else ext
                    }
                    zis.closeEntry()
                }
            }
        } catch (_: java.io.IOException) {
            return null
        } catch (_: IllegalArgumentException) {
            return null
        }

        val raw = cardJson ?: return null
        val draft = parseCharacterCardJson(raw, fromPng = false, fromCcv3Chunk = true) ?: return null
        return draft.copy(
            sourceKind = ImportedCharacterSourceKind.CHARX_V3,
            avatarImageBytes = iconBytes,
            avatarExt = iconExt,
        )
    }

    /**
     * Parses raw SillyTavern V1 / V2 / V3 JSON (or single-character Nuwa JSON) into [ImportedCharacterDraft].
     */
    fun parseCharacterCardJson(
        rawJson: String,
        fromPng: Boolean = false,
        fromCcv3Chunk: Boolean = false,
    ): ImportedCharacterDraft? {
        val cleaned = stripMarkdownCodeFence(rawJson)
        if (!cleaned.startsWith("{")) return null

        return runCatching {
            val root = JSONObject(cleaned)
            val spec = root.textOr("spec", "").trim().lowercase()
            val dataObj = root.optJSONObject("data") ?: root

            val name = dataObj.textOr("name", "").trim().ifEmpty { root.textOr("name", "").trim() }
            if (name.isEmpty()) return null

            val description = dataObj.textOr("description", "").trim().ifEmpty { root.textOr("description", "").trim() }
            val personality = dataObj.textOr("personality", "").trim().ifEmpty { root.textOr("personality", "").trim() }
            val scenario = dataObj.textOr("scenario", "").trim().ifEmpty { root.textOr("scenario", "").trim() }
            val firstMes = dataObj.textOr("first_mes", "").trim()
                .ifEmpty { dataObj.textOr("openingGreeting", "").trim() }
                .ifEmpty { root.textOr("first_mes", "").trim() }
            val mesExample = dataObj.textOr("mes_example", "").trim().ifEmpty { root.textOr("mes_example", "").trim() }
            val systemPrompt = cleanTemplatePlaceholders(dataObj.textOr("system_prompt", ""))
            val postHistory = cleanTemplatePlaceholders(dataObj.textOr("post_history_instructions", ""))
            val creatorNotes = dataObj.textOr("creator_notes", "").trim()
            val nuwaPersona = dataObj.textOr("persona", "").trim()

            // Many high-quality Chinese V2/V3 cards store key behavior PList / identity anchors in `extensions.depth_prompt.prompt`
            val depthPrompt = dataObj.optJSONObject("extensions")
                ?.optJSONObject("depth_prompt")
                ?.textOr("prompt", "")
                ?.let { cleanTemplatePlaceholders(it) }
                .orEmpty()

            val nickname = dataObj.textOr("nickname", "").trim()
            val explicitAliases = readStringList(dataObj.optJSONArray("aliases"))
            val rawTags = readStringList(dataObj.optJSONArray("tags"))
            val filteredTagAliases = rawTags
                .filter { tag ->
                    tag.length in 2..12 &&
                        !tag.equals(name, ignoreCase = true) &&
                        tag.lowercase() !in META_SKIP_TAGS &&
                        !tag.contains(':') && !tag.contains('：')
                }
                .take(4)
            val aliases = buildList {
                if (nickname.isNotEmpty() && !nickname.equals(name, ignoreCase = true)) add(nickname)
                addAll(explicitAliases)
                if (isEmpty()) addAll(filteredTagAliases)
            }.distinct().take(6)

            val altGreetings = readStringList(dataObj.optJSONArray("alternate_greetings"))

            val personaSections = mutableListOf<String>()
            if (nuwaPersona.isNotEmpty() && description.isEmpty()) {
                personaSections.add(nuwaPersona)
            } else {
                if (depthPrompt.isNotEmpty()) {
                    personaSections.add("【核心人设锚点】\n$depthPrompt")
                }
                if (description.isNotEmpty()) {
                    personaSections.add(description)
                }
                if (personality.isNotEmpty() && !description.contains(personality)) {
                    personaSections.add("【性格特征】\n$personality")
                }
                if (scenario.isNotEmpty() && !description.contains(scenario)) {
                    personaSections.add("【背景场景】\n$scenario")
                }
                if (systemPrompt.isNotEmpty()) {
                    personaSections.add("【扮演与语言规范】\n$systemPrompt")
                }
                if (postHistory.isNotEmpty()) {
                    personaSections.add("【对话节奏与边界】\n$postHistory")
                }
                if (mesExample.isNotEmpty() && !description.contains(mesExample)) {
                    personaSections.add("【对话示例】\n$mesExample")
                }
            }

            val combinedPersona = personaSections
                .map { replaceCharPlaceholder(it, name) }
                .filter { it.isNotBlank() }
                .joinToString("\n\n")
                .trim()

            // Parse optional embedded `character_book` (V2 & V3 standard)
            val bookObj = dataObj.optJSONObject("character_book")
            val worldbookName = bookObj?.textOr("name", "")?.trim().orEmpty()
                .ifEmpty { "${name} · 角色世界书" }
            val embeddedLore = if (bookObj != null && bookObj.has("entries")) {
                parseEmbeddedCharacterBook(bookObj.get("entries"), System.currentTimeMillis())
            } else {
                emptyList()
            }

            val sourceKind = when {
                fromPng && (fromCcv3Chunk || spec == "chara_card_v3") -> ImportedCharacterSourceKind.PNG_CCV3
                fromPng && (spec == "chara_card_v2" || root.has("data")) -> ImportedCharacterSourceKind.PNG_CHARA_V2
                fromPng -> ImportedCharacterSourceKind.PNG_CHARA_V1
                else -> ImportedCharacterSourceKind.JSON_CARD
            }

            ImportedCharacterDraft(
                name = name,
                aliases = aliases,
                persona = combinedPersona,
                openingGreeting = replaceCharPlaceholder(firstMes, name),
                alternateGreetings = altGreetings.map { replaceCharPlaceholder(it, name) },
                embeddedWorldbook = embeddedLore,
                worldbookName = worldbookName,
                creatorNotes = creatorNotes,
                sourceKind = sourceKind,
            )
        }.getOrNull()
    }

    /**
     * Parses structured JSON output returned by an AI Vision model when extracting a character sheet
     * from a plain screenshot / metadata-stripped image.
     */
    fun parseAiVisionCardJson(rawOutput: String): ImportedCharacterDraft? {
        val cleaned = stripMarkdownCodeFence(rawOutput)
        val firstBrace = cleaned.indexOf('{')
        val lastBrace = cleaned.lastIndexOf('}')
        if (firstBrace < 0 || lastBrace <= firstBrace) return null
        val jsonSlice = cleaned.substring(firstBrace, lastBrace + 1)

        return runCatching {
            val obj = JSONObject(jsonSlice)
            if (obj.optBoolean("unreadable", false)) return null
            val name = obj.textOr("name", obj.textOr("角色名", obj.textOr("角色名称", ""))).trim()
            val aliasesRaw = obj.opt("aliases") ?: obj.opt("别名")
            val aliases = when (aliasesRaw) {
                is JSONArray -> readStringList(aliasesRaw)
                is String -> aliasesRaw.split(Regex("""[、,，/｜|\s]+""")).map { it.trim() }.filter { it.isNotEmpty() }
                else -> emptyList()
            }.filter { !it.equals(name, ignoreCase = true) }.distinct().take(6)

            val personaMain = obj.textOr("persona", obj.textOr("设定", obj.textOr("角色设定", ""))).trim()
            val descFallback = listOf(
                obj.textOr("description", "").trim(),
                obj.textOr("personality", "").trim(),
                obj.textOr("scenario", "").trim(),
            ).filter { it.isNotEmpty() }.joinToString("\n\n")
            val persona = personaMain.ifEmpty { descFallback }

            val greeting = obj.textOr(
                "openingGreeting",
                obj.textOr("opening_greeting", obj.textOr("first_mes", obj.textOr("开场白", "")))
            ).trim()

            if (name.isEmpty() && persona.isEmpty()) return null

            ImportedCharacterDraft(
                name = name.ifEmpty { "未命名角色" },
                aliases = aliases,
                persona = persona,
                openingGreeting = greeting,
                sourceKind = ImportedCharacterSourceKind.AI_VISION,
            )
        }.getOrNull()
    }

    /**
     * Builds a deterministic system + user prompt for Tier-2 AI Vision fallback on plain text screenshots.
     */
    fun buildVisionExtractionPrompts(): Pair<String, String> {
        val system = """
            你是一位专业的角色卡文字整理助手。用户上传了一张包含角色设定信息的图片（可能是人设表截图、小红书/微博分享图、文档截图或聊天记录）。
            请你准确识别图片中的全部文字与角色特征，整理成结构化 JSON：
            1. 忠实保留原图中的姓名、别名/称呼、身份背景、性格特征、说话语气/口癖、外貌特征、人际关系、禁忌/规则与开场白，不要擅自胡编不存在的剧情。
            2. 如果图片完全不包含任何角色设定文字（例如只是一张纯风景照或没有任何文字说明的纯图片），请返回 `{"unreadable":true}`。
            3. 严格只输出一个合法的 JSON 对象，不要输出 Markdown 代码块或任何多余解释，格式如下：
            {"name":"角色名称","aliases":["别名1","别名2"],"persona":"完整整理后的角色设定（可分段列出身份、性格、口癖、外貌、背景与规则）","openingGreeting":"如果图中有开场白/台词则填写，没有则留空字符串"}
        """.trimIndent()
        val user = "请识别这张图片中的角色卡/人设信息，按要求只输出合法 JSON。"
        return system to user
    }

    // MARK: - Internal PNG Chunk Decoders

    private fun parsePngTextChunk(payload: ByteArray): Pair<String, String>? {
        val nul = payload.indexOf(0.toByte())
        if (nul <= 0 || nul >= payload.size - 1) return null
        val keyword = String(payload, 0, nul, StandardCharsets.ISO_8859_1).trim().lowercase()
        if (keyword != "ccv3" && keyword != "chara") return null
        val rawText = String(payload, nul + 1, payload.size - nul - 1, StandardCharsets.ISO_8859_1)
        val decoded = decodeMaybeBase64Json(rawText) ?: return null
        return keyword to decoded
    }

    private fun parsePngZTxtChunk(payload: ByteArray): Pair<String, String>? {
        val nul = payload.indexOf(0.toByte())
        if (nul <= 0 || nul + 2 >= payload.size) return null
        val keyword = String(payload, 0, nul, StandardCharsets.ISO_8859_1).trim().lowercase()
        if (keyword != "ccv3" && keyword != "chara") return null
        val compressionMethod = payload[nul + 1].toInt() and 0xFF
        if (compressionMethod != 0) return null
        val inflated = inflateZlibBounded(payload, nul + 2, payload.size - (nul + 2), MAX_METADATA_CHUNK_BYTES) ?: return null
        val rawText = inflated.toString(StandardCharsets.UTF_8)
        val decoded = decodeMaybeBase64Json(rawText) ?: return null
        return keyword to decoded
    }

    private fun parsePngITxtChunk(payload: ByteArray): Pair<String, String>? {
        val nul1 = payload.indexOf(0.toByte())
        if (nul1 <= 0 || nul1 + 3 >= payload.size) return null
        val keyword = String(payload, 0, nul1, StandardCharsets.ISO_8859_1).trim().lowercase()
        if (keyword != "ccv3" && keyword != "chara") return null
        val compFlag = payload[nul1 + 1].toInt() and 0xFF
        val compMethod = payload[nul1 + 2].toInt() and 0xFF
        var pos = nul1 + 3
        // Skip language tag (null-terminated)
        while (pos < payload.size && payload[pos] != 0.toByte()) pos++
        if (pos >= payload.size) return null
        pos++
        // Skip translated keyword (null-terminated)
        while (pos < payload.size && payload[pos] != 0.toByte()) pos++
        if (pos >= payload.size) return null
        pos++
        if (pos >= payload.size) return null

        val rawText = if (compFlag == 1) {
            if (compMethod != 0) return null
            val inflated = inflateZlibBounded(payload, pos, payload.size - pos, MAX_METADATA_CHUNK_BYTES) ?: return null
            inflated.toString(StandardCharsets.UTF_8)
        } else {
            String(payload, pos, payload.size - pos, StandardCharsets.UTF_8)
        }
        val decoded = decodeMaybeBase64Json(rawText) ?: return null
        return keyword to decoded
    }

    private fun decodeMaybeBase64Json(raw: String): String? {
        val trimmed = raw.trim().removePrefix("\uFEFF")
        if (trimmed.isEmpty()) return null
        if (trimmed.startsWith("{")) return trimmed
        // Strip whitespace/line breaks inside Base64 payload before decoding
        val compact = buildString(trimmed.length) {
            for (ch in trimmed) {
                if (!ch.isWhitespace()) append(ch)
            }
        }
        val decodedBytes = runCatching { Base64.getDecoder().decode(compact) }
            .recoverCatching { Base64.getUrlDecoder().decode(compact) }
            .recoverCatching { Base64.getMimeDecoder().decode(trimmed) }
            .getOrNull()
            ?: return null
        val json = decodedBytes.toString(StandardCharsets.UTF_8).trim().removePrefix("\uFEFF")
        return if (json.startsWith("{")) json else null
    }

    /** 带字节上限 [maxBytes] 的安全 Zlib 解压器（在 `finally` 中确保调用 `Inflater.end()` 释放原生内存）。 */
    private fun inflateZlibBounded(data: ByteArray, offset: Int, length: Int, maxBytes: Int): ByteArray? {
        if (length <= 0 || offset < 0 || offset + length > data.size) return null
        val inflater = Inflater()
        return try {
            inflater.setInput(data, offset, length)
            val out = ByteArrayOutputStream(minOf(maxBytes, length * 4))
            val buf = ByteArray(8192)
            var total = 0
            while (!inflater.finished() && !inflater.needsInput()) {
                val n = inflater.inflate(buf)
                if (n <= 0) break
                val allowed = minOf(n, maxBytes - total)
                if (allowed > 0) {
                    out.write(buf, 0, allowed)
                    total += allowed
                }
                if (total >= maxBytes) break
            }
            out.toByteArray()
        } catch (_: Exception) {
            null
        } finally {
            inflater.end()
        }
    }

    private fun parseEmbeddedCharacterBook(rawEntries: Any?, now: Long): List<WorldbookEntry> {
        val out = mutableListOf<WorldbookEntry>()
        val items = mutableListOf<JSONObject>()
        when (rawEntries) {
            is JSONArray -> {
                for (i in 0 until rawEntries.length()) {
                    rawEntries.optJSONObject(i)?.let { items.add(it) }
                }
            }
            is JSONObject -> {
                val keys = rawEntries.keys()
                while (keys.hasNext()) {
                    rawEntries.optJSONObject(keys.next())?.let { items.add(it) }
                }
            }
        }
        for ((idx, obj) in items.withIndex()) {
            val content = obj.textOr("content", "").trim()
            if (content.isEmpty()) continue
            val title = obj.textOr("comment", obj.textOr("name", "")).trim()
                .ifEmpty { "内嵌设定 ${idx + 1}" }
            val kws = (readStringList(obj.optJSONArray("keys")) +
                readStringList(obj.optJSONArray("key")) +
                readStringList(obj.optJSONArray("secondary_keys"))).distinct()
            val isConstant = obj.optBoolean("constant", false)
            val enabled = if (obj.has("enabled")) obj.optBoolean("enabled", true)
            else !obj.optBoolean("disable", false)
            val priority = obj.optInt("priority", obj.optInt("insertion_order", 60)).coerceIn(0, 100)
            out.add(
                WorldbookEntry(
                    id = UUID.randomUUID().toString(),
                    groupId = "",
                    title = title,
                    category = "设定",
                    content = content,
                    keywords = kws,
                    activationMode = if (isConstant || kws.isEmpty()) LoreActivationMode.ALWAYS else LoreActivationMode.KEYWORD,
                    visibilityScope = LoreVisibilityScope.ALL_CHARACTERS,
                    priority = priority,
                    enabled = enabled,
                    createdAt = now + idx,
                    updatedAt = now + idx,
                )
            )
        }
        return out
    }

    private fun cleanTemplatePlaceholders(raw: String): String {
        return raw.trim()
            .removePrefix("{{original}}")
            .removePrefix("{{ORIGINAL}}")
            .trim()
    }

    private fun replaceCharPlaceholder(text: String, charName: String): String {
        if (text.isEmpty() || charName.isEmpty()) return text
        return text
            .replace("{{char}}", charName, ignoreCase = true)
            .replace("<BOT>", charName, ignoreCase = true)
    }

    private fun stripMarkdownCodeFence(raw: String): String {
        val s = raw.trim().removePrefix("\uFEFF")
        if (!s.startsWith("```")) return s
        val firstNewline = s.indexOf('\n')
        val body = if (firstNewline >= 0) s.substring(firstNewline + 1) else s.removePrefix("```")
        val endFence = body.lastIndexOf("```")
        return (if (endFence >= 0) body.substring(0, endFence) else body).trim()
    }

    private fun readStringList(arr: JSONArray?): List<String> {
        if (arr == null) return emptyList()
        val out = ArrayList<String>(arr.length())
        for (i in 0 until arr.length()) {
            val s = arr.textOr(i, "").trim()
            if (s.isNotEmpty()) out.add(s)
        }
        return out
    }

    private fun readFullyOrFalse(input: InputStream, buf: ByteArray): Boolean {
        var off = 0
        while (off < buf.size) {
            val n = input.read(buf, off, buf.size - off)
            if (n < 0) return false
            off += n
        }
        return true
    }

    private fun skipExact(input: InputStream, count: Long): Boolean {
        var remaining = count
        val scratch = ByteArray(4096)
        while (remaining > 0L) {
            val skipped = try {
                input.skip(remaining)
            } catch (_: EOFException) {
                return false
            }
            if (skipped > 0L) {
                remaining -= skipped
            } else {
                val n = input.read(scratch, 0, minOf(scratch.size.toLong(), remaining).toInt())
                if (n < 0) return false
                remaining -= n
            }
        }
        return true
    }
}
