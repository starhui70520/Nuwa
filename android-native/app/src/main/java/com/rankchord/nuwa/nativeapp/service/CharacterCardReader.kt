package com.rankchord.nuwa.nativeapp.service

import java.io.InputStream

/** No network access. A plain image only yields a size-limited JPEG for a separate decision. */
internal class CharacterCardReader(
    private val saveAvatar: (ByteArray) -> String,
    private val prepareVision: (ByteArray) -> ByteArray,
) {
    sealed interface Result {
        class Local(val outcome: CharacterCardImportOutcome.Success) : Result
        class Image(val jpeg: ByteArray) : Result
    }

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
