package com.rankchord.nuwa.nativeapp.service

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Test
import java.util.UUID

/**
 * 归档会话跨端身份规范化器（`ArchiveSessionIdentity`）单元测试。
 *
 * - 模块职责：验证 `ArchiveSessionIdentity.fromExternal` 对非 UUID 外部旧版会话 ID 的确定性 UUID 映射、
 *   原生标准 UUID 的大小写与首尾空白归一化，以及缺失/非标准短横线 ID 的防碰撞隔离。
 * - 调用链与依赖：被 `DeepSeekArchiveCodec`、`ArchiveSessionReader` 与 `HistoryFileReader` 调用，确保跨端（Web/iOS/Android/DeepSeek 导出）导入同一会话时具备稳定主键。
 * - 核心约束：
 *   1. 非标准外部字符串（含首尾空格与中文）必须映射为跨端一致的固定 UUID 字符串。
 *   2. 严格符合 36 字符标准格式的原生 UUID 仅做 `trim` + 小写归一化，而简写如 `1-1-1-1-1`、空串 `""` 与 `null` 必须各自区分，严禁误折叠为同一 UUID。
 */
class ArchiveSessionIdentityTest {
    /**
     * 验证旧版非 UUID 外部会话标识（如 `scale-10`、含空格与中文标识）生成的跨端互操作派生 UUID 与固定基准值完全一致。
     */
    @Test
    fun interoperableLegacyIds() {
        assertEquals("abfdb13f-a4bf-8f17-aedf-4029d2d85177", ArchiveSessionIdentity.fromExternal("scale-10"))
        assertEquals("b163440f-7345-84a9-88fe-febc3bd2ddd7", ArchiveSessionIdentity.fromExternal("scale-108"))
        assertEquals("4b72ca24-93eb-8768-ae7a-ccbf2b0df627", ArchiveSessionIdentity.fromExternal(" hello 中文 "))
    }

    /**
     * 验证标准原生 UUID（含大写与空白包裹）原样保留小写形式，且空字符串、`null` 及非零填充伪 UUID（`1-1-1-1-1`）互不冲突。
     */
    @Test
    fun preserveNativeIdsAndSeparateMissingIdentities() {
        val native = UUID.randomUUID().toString()
        assertEquals(native, ArchiveSessionIdentity.fromExternal("  " + native.uppercase()))
        assertNotEquals(ArchiveSessionIdentity.fromExternal(""), ArchiveSessionIdentity.fromExternal(null))
        assertNotEquals(ArchiveSessionIdentity.fromExternal("1-1-1-1-1"),
            ArchiveSessionIdentity.fromExternal("00000001-0001-0001-0001-000000000001"))
    }
}
