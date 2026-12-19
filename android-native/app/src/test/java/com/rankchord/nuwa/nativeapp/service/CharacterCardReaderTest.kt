package com.rankchord.nuwa.nativeapp.service

import java.io.ByteArrayOutputStream
import java.io.DataOutputStream
import java.util.Base64
import java.util.zip.CRC32
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 角色卡本地流式读取器（`CharacterCardReader`）与草稿头像托管（`DraftPortraits`）单元测试。
 *
 * - 模块职责：验证 `CharacterCardReader` 对 JSON、带 BOM JSON、Markdown 代码块包裹 JSON、`.charx` 压缩包与内嵌 `ccv3` PNG 的纯本地解析，
 *   异常/歧义 `.charx` 压缩包的原子拒绝，以及 `DraftPortraits` 在编辑器关闭时仅回收未被选定移交的临时头像文件。
 * - 调用链与依赖：由 `CharacterImportTask` 在角色导入第一阶段调用，下游委托 `CharacterCardImageCodec` 解析元数据并通过 `DraftPortraits` 追踪编辑器生命周期内的立绘文件。
 * - 核心约束：
 *   1. 任何携带有效本地元数据的 JSON / `.charx` / 内嵌 `tEXt` PNG 必须在设备端直接完成解析（`Result.Local`），绝不落入需要联网上传图片的 AI 视觉识别分支。
 *   2. 仅当 `.charx` 明确包含合规尺寸头像资源或输入本身为内嵌角色卡 PNG 时才持久化头像路径，且解析结果释放内存字节数组（`avatarImageBytes == null`）。
 *   3. 头像超限、大小写重复的 `card.json`/`CARD.JSON` 或损坏 JSON 必须整体拒绝；`DraftPortraits.close()` 幂等回收未通过 `handOff` 移交的草稿文件及关闭后迟到追踪的文件。
 */
class CharacterCardReaderTest {
    private val json = """{"spec":"chara_card_v3","data":{"name":"Iris","description":"archivist"}}"""
    private val reader = CharacterCardReader({ "saved" }, { error("Local card unexpectedly reached vision") })

    /** 构造包含指定条目对的内存 `.charx` ZIP 字节数组。 */
    private fun archive(vararg entries: Pair<String, ByteArray>): ByteArray {
        val result = ByteArrayOutputStream()
        ZipOutputStream(result).use { zip ->
            for ((name, contents) in entries) {
                zip.putNextEntry(ZipEntry(name))
                zip.write(contents)
                zip.closeEntry()
            }
        }
        return result.toByteArray()
    }

    /**
     * 验证裸 JSON、BOM 前缀 JSON、Markdown 围栏 JSON 与含图标的 `.charx` 均在本地完成解析，仅显式内嵌图片资源才会触发头像保存且内存字节缓冲被及时清空。
     */
    @Test fun jsonMarkdownAndCharxStayOnDeviceAndOnlyExplicitAssetsBecomePortraits() {
        val packed = archive("card.json" to json.toByteArray(), "assets/icon/main.png" to byteArrayOf(0, 1))
        val inputs = listOf(json, "\uFEFF$json", "```json\n$json\n```").map { it.toByteArray() } + listOf(packed)
        for (input in inputs) {
            val result = (reader.read(input.inputStream()) as CharacterCardReader.Result.Local).outcome
            assertEquals("Iris", result.draft.name)
            assertEquals(if (input === packed) "saved" else null, result.savedAvatarPath)
            assertNull(result.draft.avatarImageBytes)
        }
    }

    /**
     * 验证内嵌 `ccv3` `tEXt` 块的 PNG 角色卡在本地直接提取角色设定并保存原图立绘，绝不触发远端视觉模型回调。
     */
    @Test fun embeddedPngDoesNotFallThroughToTheVisionPath() {
        val result = ByteArrayOutputStream()
        val out = DataOutputStream(result)
        out.write(byteArrayOf(-119, 80, 78, 71, 13, 10, 26, 10))
        val data = ("ccv3\u0000" + Base64.getEncoder().encodeToString(json.toByteArray())).toByteArray()
        out.writeInt(data.size)
        out.writeBytes("tEXt")
        out.write(data)
        out.writeInt(CRC32().apply { update("tEXt".toByteArray()); update(data) }.value.toInt())
        val parsed = (reader.read(result.toByteArray().inputStream()) as CharacterCardReader.Result.Local).outcome
        assertEquals("saved", parsed.savedAvatarPath)
        assertEquals("Iris", parsed.draft.name)
    }

    /**
     * 验证 `.charx` 内头像超出 `MAX_CHARX_AVATAR_BYTES`、包含大小写冲突的重复 `CARD.JSON` 或 `card.json` 字节损坏时，不会发布半成品角色卡。
     */
    @Test fun lateArchiveFaultOrDuplicateMetadataCannotPublishAPartialCard() {
        val entry = "card.json" to json.toByteArray()
        val oversized = ByteArray(CharacterCardImageCodec.MAX_CHARX_AVATAR_BYTES + 1)
        assertNull(CharacterCardImageCodec.parseCharxBytes(archive(entry, "assets/icon/main.jpg" to oversized)))
        assertNull(CharacterCardImageCodec.parseCharxBytes(archive(entry, "CARD.JSON" to entry.second)))
        val malformed = archive("card.json" to byteArrayOf(-1, -1))
        assertTrue(runCatching { reader.read(malformed.inputStream()) }.isFailure)
    }

    /**
     * 验证 `DraftPortraits` 对重复路径去重，关闭编辑器时精准保留已 `handOff` 的选定头像并清理其余草稿文件及关闭后迟到注册的文件。
     */
    @Test fun closingAnEditorReleasesOnlyUnselectedPathsEvenWithLateCallbacks() {
        val retired = mutableListOf<String>()
        val files = DraftPortraits { retired.addAll(it) }
        files.track("/draft-a")
        files.track("/draft-a")
        files.track("/selected")
        files.track("/ignored")
        files.handOff("/selected")
        files.close()
        files.close()
        files.track("/late")
        assertEquals(listOf("/draft-a", "/ignored", "/late"), retired)
    }
}
