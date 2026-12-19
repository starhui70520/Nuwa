package com.rankchord.nuwa.nativeapp.service

import java.io.InputStream

/**
 * 模块职责：纯本地离线角色卡文件分派读取器（无网络访问，严格在发送图片到云端前拦截并降级为待确认视觉 JPEG）。
 * 调用链与依赖：在 [CharacterImportTask.run] 的 IO 阶段实例化并调用；下游依赖 [StudioInput.readBytes] 与 [CharacterCardImageCodec]。
 * 核心约束与容错边界：
 * 1. 绝不轻信文件扩展名或 `ContentProvider` 声明的 MIME：统一按二进制魔数依次尝试 PNG 内嵌卡块、CHARX ZIP、UTF-8 JSON 卡解析。
 * 2. 若输入是无内嵌元数据的普通图片（如人设表截图或被社交软件剥离元数据的 JPG/PNG），仅通过注入的 `prepareVision` 在本地解码验证并压缩为受控 JPEG 返回 [Result.Image]，网络外发必须等待上层完成用户显式隐私确认。
 */
internal class CharacterCardReader(
    private val saveAvatar: (ByteArray) -> String,
    private val prepareVision: (ByteArray) -> ByteArray,
) {
    /** 本地角色卡读取分派结果：已直接解析出角色草稿的 [Local] 或需走视觉模型识别的普通图片 [Image]。 */
    sealed interface Result {
        class Local(val outcome: CharacterCardImportOutcome.Success) : Result
        class Image(val jpeg: ByteArray) : Result
    }

    /** 有界读取输入流 [input]（上限 24 MiB）并执行纯本地角色卡解析或视觉 JPEG 预处理。 */
    fun read(input: InputStream): Result {
        val bytes = StudioInput.readBytes(input)
        require(bytes.isNotEmpty()) { "所选文件为空" }
        if (CharacterCardImageCodec.isPngBytes(bytes)) {
            CharacterCardImageCodec.parsePngCardBytes(bytes)?.let { return local(it, bytes) }
        } else if (CharacterCardImageCodec.isZipBytes(bytes)) {
            val draft = requireNotNull(CharacterCardImageCodec.parseCharxBytes(bytes)) { "无法读取 CHARX 角色卡" }
            return local(draft, draft.avatarImageBytes)
        } else if (bytes.size <= CharacterCardImageCodec.MAX_JSON_CARD_BYTES && couldBeJson(bytes)) {
            val draft = requireNotNull(CharacterCardImageCodec.parseCharacterCardJson(bytes.toString(Charsets.UTF_8).removePrefix("\uFEFF"))) {
                "无法识别角色卡 JSON"
            }
            return local(draft, null)
        }
        // Never trust the extension or a provider's MIME. Invalid images must fail locally.
        return Result.Image(prepareVision(bytes))
    }

    private fun couldBeJson(bytes: ByteArray): Boolean {
        var index = if (bytes.size >= 3 && bytes[0] == 0xef.toByte() &&
            bytes[1] == 0xbb.toByte() && bytes[2] == 0xbf.toByte()
        ) 3 else 0
        while (index < bytes.size && bytes[index].toInt().toChar().isWhitespace()) index++
        return index < bytes.size && bytes[index].toInt().toChar() in charArrayOf('{', '[', '`')
    }

    private fun local(draft: ImportedCharacterDraft, image: ByteArray?): Result.Local {
        val path = image?.let { runCatching { saveAvatar(it) }.getOrNull() }
        return Result.Local(CharacterCardImportOutcome.Success(draft.copy(avatarImageBytes = null), path, path))
    }
}
