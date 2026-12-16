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

class CharacterCardReaderTest {
    private val json = """{"spec":"chara_card_v3","data":{"name":"Iris","description":"archivist"}}"""
    private val reader = CharacterCardReader({ "saved" }, { error("Local card unexpectedly reached vision") })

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

    @Test fun lateArchiveFaultOrDuplicateMetadataCannotPublishAPartialCard() {
        val entry = "card.json" to json.toByteArray()
        val oversized = ByteArray(CharacterCardImageCodec.MAX_CHARX_AVATAR_BYTES + 1)
        assertNull(CharacterCardImageCodec.parseCharxBytes(archive(entry, "assets/icon/main.jpg" to oversized)))
        assertNull(CharacterCardImageCodec.parseCharxBytes(archive(entry, "CARD.JSON" to entry.second)))
        val malformed = archive("card.json" to byteArrayOf(-1, -1))
        assertTrue(runCatching { reader.read(malformed.inputStream()) }.isFailure)
    }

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
