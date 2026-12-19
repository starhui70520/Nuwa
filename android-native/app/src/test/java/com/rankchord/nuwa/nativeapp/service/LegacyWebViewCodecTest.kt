package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.data.LocationCatalog
import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.model.SpeechEngine
import com.rankchord.nuwa.nativeapp.model.ThemeMode
import com.rankchord.nuwa.nativeapp.model.TtsVoice
import com.rankchord.nuwa.nativeapp.model.UserLocation
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 旧版 Capacitor/WebView 配置与历史对话无损编解码器（`LegacyWebViewCodec`）及行政区划目录（`LocationCatalog`）测试套件。
 *
 * - 模块职责：验证 `LegacyWebViewCodec.mergeLegacySettings`（RankChord 登录态毫秒转秒、全部偏好项迁移、原生已有凭据保护、OpenAI 默认模型补齐、上拉新建开关保持）、
 *   `convertLegacySession`（Anthropic 五类协议内容块、附件本地文件名映射、压缩摘要、多分支树、Token 用量与残留流式状态收敛），以及 `LocationCatalog` 省市县代码解析。
 * - 调用链与依赖：服务于 `LegacyWebViewMigrator` 原地升级管线，并与 `LocationCatalog` 协同生成地理位置提醒文案。
 * - 核心约束：
 *   1. 旧版 WebView 存储的毫秒级 `rc-access-expires-at` 必须准确转换为原生秒级时间戳 `rcAccessExpiresAtSec`；当原生端已登录有效凭据时绝不用旧版数据覆盖。
 *   2. 旧版会话中的 `thinking`、`server_tool_use`、`web_search_tool_result`、`web_fetch_tool_result`、`text`（含引用与单文本块零拷贝共享）及分支选择关系必须 100% 无损还原，未完结的 `"streaming"` 状态统一收敛为 `ReplyStatus.STOPPED`。
 *   3. `LocationCatalog` 对未知 6 位区县行政代码必须优雅回退至所属省份名称，严禁在显示名或 `latest_reminder` 中泄露原始 6 位数字编码。
 */
class LegacyWebViewCodecTest {

    /**
     * 验证旧版 `localStorage` 全量字段（含 RankChord 令牌毫秒转秒、用户信息、托管 Key、自定义代理、语言主题字号、TTS/语音引擎、自动压缩与上海行政区划）完整合并到 `AppSettings`。
     */
    @Test
    fun mergeLegacySettings_importsRankChordAuthMsToSecAndAllPreferences() {
        val legacyLs = mapOf(
            "chat-demo:auth-mode" to "rankai-free",
            "chat-demo:rc-access-token" to "rc_acc_123",
            "chat-demo:rc-refresh-token" to "rc_ref_456",
            "chat-demo:rc-access-expires-at" to "1796900000000", // milliseconds in old WebView!
            "chat-demo:rc-session-id" to "sess_rc_1",
            "chat-demo:rc-user" to """{"id":"u_99","username":"writer","nickname":"林深","avatar_url":"https://cdn.example.com/a.jpg","primary_email":"a@b.com"}""",
            "chat-demo:rc-rankai-api-key" to "rk_live_789",
            "chat-demo:rc-rankai-key-id" to "kid_1",
            "chat-demo:rc-daily-quota-mode" to "daily_grant",
            "chat-demo:rc-device-id" to "dev-old-uuid",
            "chat-demo:api-key" to "sk-custom-key",
            "chat-demo:api-base-url" to "https://proxy.example.com/v1",
            "chat-demo:api-model" to "deepseek-reasoner",
            "chat-demo:locale" to "en-US",
            "chat-demo:theme-preference" to "dark",
            "chat-demo:chat-font-size" to "20",
            "chat-demo:tts-voice" to "tide",
            "chat-demo:tts-muted" to "false",
            "chat-demo:speech-engine" to "native",
            "chat-demo:auto-compact-enabled" to "true",
            "chat-demo:thinking" to "true",
            "chat-demo:search" to "true",
            "chat-demo:location" to """{"region":"CN","province":"310000","city":"310100"}""",
        )

        val (merged, changed) = LegacyWebViewCodec.mergeLegacySettings(AppSettings(), legacyLs)

        assertTrue(changed)
        assertEquals(AuthMode.RANKAI_FREE, merged.authMode)
        assertEquals("rc_acc_123", merged.rcAccessToken)
        assertEquals("rc_ref_456", merged.rcRefreshToken)
        // Converted ms -> seconds!
        assertEquals(1796900000L, merged.rcAccessExpiresAtSec)
        assertEquals("u_99", merged.rcUser?.id)
        assertEquals("林深", merged.rcUser?.nickname)
        assertEquals("https://cdn.example.com/a.jpg", merged.rcUser?.avatarUrl)
        assertEquals("rk_live_789", merged.rcRankaiApiKey)
        assertEquals("daily_grant", merged.rcDailyQuotaMode)
        assertEquals("dev-old-uuid", merged.rcDeviceId)
        assertEquals("sk-custom-key", merged.apiKey)
        assertEquals(ApiProtocol.OPENAI, merged.apiProtocol)
        assertEquals("https://proxy.example.com/v1", merged.apiBaseUrl)
        assertEquals("deepseek-reasoner", merged.apiModel)
        assertEquals(AppLocale.EN_US, merged.locale)
        assertEquals(ThemeMode.DARK, merged.themeMode)
        assertEquals(20f, merged.chatFontSize, 0.001f)
        assertEquals(TtsVoice.TIDE, merged.ttsVoice)
        assertFalse(merged.ttsMuted)
        assertEquals(SpeechEngine.NATIVE, merged.speechEngine)
        assertTrue(merged.autoCompactEnabled)
        assertTrue(merged.thinkingEnabled)
        assertTrue(merged.searchEnabled)
        assertEquals("CN", merged.location?.region)
        assertEquals("310000", merged.location?.province)
        assertEquals("310100", merged.location?.city)
        assertEquals("上海市", com.rankchord.nuwa.nativeapp.data.LocationCatalog.displayName(merged.location, AppLocale.ZH_CN))
        assertTrue(com.rankchord.nuwa.nativeapp.data.LocationCatalog.createLatestReminder(AppLocale.ZH_CN, merged.location).contains(",上海市,App,中文"))
        assertTrue(merged.migrationPromptHandled)
    }

    /**
     * 验证当原生端已存在活跃登录凭据与偏好配置时，`mergeLegacySettings` 绝不会用旧版残留的密钥或主题覆盖原生配置。
     */
    @Test
    fun mergeLegacySettings_neverClobbersExistingNativeCredential() {
        val nativeAlreadySignedIn = AppSettings(
            authMode = AuthMode.API_KEY,
            apiKey = "sk-native-fresh",
            apiBaseUrl = "https://native.api/v1",
            themeMode = ThemeMode.LIGHT,
        )
        val legacyLs = mapOf(
            "chat-demo:auth-mode" to "api-key",
            "chat-demo:api-key" to "sk-old-stale",
            "chat-demo:theme-preference" to "dark",
        )
        val (merged, _) = LegacyWebViewCodec.mergeLegacySettings(nativeAlreadySignedIn, legacyLs)
        assertEquals("sk-native-fresh", merged.apiKey)
        assertEquals("https://native.api/v1", merged.apiBaseUrl)
        assertEquals(ThemeMode.LIGHT, merged.themeMode)
    }

    /**
     * 验证旧版仅保存 `api-key` 而未显式指定模型时默认采用 OpenAI 协议与 `deepseek-chat`，从而在开启深度思考时自动映射为 `deepseek-reasoner`。
     */
    @Test
    fun mergeLegacySettings_defaultsOpenAIModelToDeepSeekChatSoThinkingMapsToReasoner() {
        val legacyLs = mapOf(
            "chat-demo:auth-mode" to "api-key",
            "chat-demo:api-key" to "sk-deepseek-direct",
            "chat-demo:thinking" to "true",
        )
        val (merged, changed) = LegacyWebViewCodec.mergeLegacySettings(AppSettings(), legacyLs)
        assertTrue(changed)
        assertEquals(ApiProtocol.OPENAI, merged.apiProtocol)
        assertEquals("deepseek-chat", merged.apiModel)
        assertEquals("deepseek-reasoner", merged.effectiveModel(thinking = true))
    }

    /**
     * 验证 `pullUpNewChatEnabled` 默认开启，且无论用户保持开启或手动关闭，在合并旧版设置后均原样保留不被重置。
     */
    @Test
    fun pullUpNewChatEnabled_defaultsTrueAndPreservedAcrossLegacyMerge() {
        val defaultSettings = AppSettings()
        assertTrue(defaultSettings.pullUpNewChatEnabled)

        val (mergedFromDefault, _) = LegacyWebViewCodec.mergeLegacySettings(
            defaultSettings,
            mapOf("chat-demo:theme-preference" to "dark"),
        )
        assertTrue(mergedFromDefault.pullUpNewChatEnabled)

        val disabledSettings = defaultSettings.copy(pullUpNewChatEnabled = false)
        assertFalse(disabledSettings.pullUpNewChatEnabled)
        val (mergedFromDisabled, _) = LegacyWebViewCodec.mergeLegacySettings(
            disabledSettings,
            mapOf("chat-demo:theme-preference" to "light"),
        )
        assertFalse(mergedFromDisabled.pullUpNewChatEnabled)
    }

    /**
     * 验证包含压缩摘要、双附件映射、Anthropic 五种协议块、缓存计费 Token、思考耗时计算、错误对象以及多回复分支选择的复杂旧版会话 JSON 被无损转换为原生 `ChatSession`。
     */
    @Test
    fun convertLegacySession_convertsAnthropicBlocksAttachmentsCompactionsBranchesAndUsageLosslessly() {
        val legacyJson = """
        {
          "id": "old-sess-001",
          "title": "长安旧档迁移测试",
          "createdAt": 1700000000000,
          "updatedAt": 1700000090000,
          "pinnedAt": 1700000080000,
          "autoCompact": true,
          "rootMessageId": "m-u1",
          "compactions": [
            {
              "id": "cmp-1",
              "startMessageId": "m-u1",
              "endMessageId": "m-a1",
              "title": "第1轮摘要",
              "summary": "沈言查明旧账",
              "keywords": ["玄铁令", "长安"],
              "source": "auto",
              "coveredRounds": 1,
              "originalTokensEstimate": 800,
              "summaryTokensEstimate": 90,
              "createdAt": 1700000050000,
              "updatedAt": 1700000050000
            }
          ],
          "messages": [
            {
              "id": "m-u1",
              "role": "user",
              "content": "请结合设定集与插画续写第一章",
              "createdAt": 1700000001000,
              "selectedChildId": "m-a2",
              "files": [
                {
                  "id": "file-img-01",
                  "serverId": null,
                  "name": "分镜01.jpg",
                  "size": 123456,
                  "isImage": true,
                  "mimeType": "image/jpeg"
                },
                {
                  "id": "file-txt-01",
                  "serverId": "srv_99",
                  "serverIdScope": "anthropic:ds",
                  "name": "世界观总纲.txt",
                  "size": 2097152,
                  "isImage": false,
                  "mimeType": "text/plain"
                }
              ]
            },
            {
              "id": "m-a1",
              "parentId": "m-u1",
              "role": "assistant",
              "createdAt": 1700000010000,
              "model": "deepseek-v4.1-flash",
              "billingSource": "rankai",
              "thinking": true,
              "search": true,
              "prefix": true,
              "status": "done",
              "stopReason": "end_turn",
              "usage": {
                "input_tokens": 1200,
                "cache_creation_input_tokens": 300,
                "cache_read_input_tokens": 500,
                "output_tokens": 450
              },
              "blocks": [
                {
                  "type": "thinking",
                  "thinking": "推演长安雨夜开篇节奏",
                  "signature": "sig_abc",
                  "startedAt": 1700000010000,
                  "endedAt": 1700000013500
                },
                {
                  "type": "server_tool_use",
                  "id": "srvtoolu_s_1",
                  "name": "deepseek_web_search",
                  "kind": "search",
                  "input": { "action": "search", "queries": ["唐代长安西市"] }
                },
                {
                  "type": "web_search_tool_result",
                  "tool_use_id": "srvtoolu_s_1",
                  "kind": "search",
                  "content": [
                    {
                      "type": "web_search_result",
                      "title": "长安西市考",
                      "url": "https://example.com/xishi",
                      "snippet": "唐长安西市为商贸中心",
                      "site_name": "史料库",
                      "site_icon": null,
                      "page_age": "2025-01-01"
                    }
                  ]
                },
                {
                  "type": "web_fetch_tool_result",
                  "tool_use_id": "srvtoolu_rl_1",
                  "kind": "read_link",
                  "signature": "enc_page_sig",
                  "content": {
                    "type": "web_fetch_result",
                    "url": "https://example.com/doc",
                    "published_at": "2025-02-02",
                    "content": {
                      "type": "document",
                      "title": "卷宗详情",
                      "source": { "type": "text", "media_type": "text/plain", "data": "正文片段" }
                    }
                  }
                },
                {
                  "type": "text",
                  "text": "秋雨落满朱雀大街。",
                  "citations": [
                    {
                      "type": "web_search_result_location",
                      "url": "https://example.com/xishi",
                      "title": "长安西市考",
                      "cited_text": "秋雨落满朱雀大街。",
                      "encrypted_index": ""
                    }
                  ]
                }
              ]
            },
            {
              "id": "m-a2",
              "parentId": "m-u1",
              "role": "assistant",
              "createdAt": 1700000020000,
              "status": "streaming",
              "error": { "kind": "network", "message": "网络连接中断" },
              "blocks": [
                { "type": "text", "text": "第二版续写正文" }
              ]
            }
          ]
        }
        """.trimIndent()

        val fileMap = mapOf(
            "file-img-01" to "legacy_file-img-01.jpg",
            "file-txt-01" to "legacy_file-txt-01.bin",
        )
        val converted = LegacyWebViewCodec.convertLegacySession(legacyJson, fileMap)
        assertNotNull(converted)
        val sess = converted!!

        assertEquals("old-sess-001", sess.id)
        assertEquals("长安旧档迁移测试", sess.title)
        assertTrue(sess.isPinned)
        assertEquals(1700000080000L, sess.pinnedAt)
        assertEquals(true, sess.autoCompact)
        assertEquals(1, sess.compactions?.size)
        assertEquals(listOf("玄铁令", "长安"), sess.compactions?.first()?.keywords)

        // Verify attachments linked cleanly to migrated localFileName!
        val u1 = sess.messages[0]
        assertEquals(2, u1.files.size)
        assertEquals("legacy_file-img-01.jpg", u1.files[0].localFileName)
        assertEquals("legacy_file-txt-01.bin", u1.files[1].localFileName)

        // Verify Assistant message #1 (all 5 Anthropic protocol blocks + snake_case usage + computed thinkingSeconds)
        val a1 = sess.messages[1]
        assertEquals("秋雨落满朱雀大街。", a1.content)
        assertEquals("推演长安雨夜开篇节奏", a1.reasoning)
        assertEquals(3.5, a1.thinkingSeconds ?: 0.0, 0.01)
        assertTrue(a1.thinkingEnabled)
        assertTrue(a1.searchEnabled)
        assertEquals(2000, a1.usage?.inputTokens)
        assertEquals(450, a1.usage?.outputTokens)
        assertEquals(500, a1.usage?.cachedInputTokens)
        assertEquals("deepseek-v4.1-flash", a1.model)
        assertEquals("rankai", a1.billingSource)
        assertEquals(5, a1.blocks.size)
        val tb = a1.blocks[0] as ReplyBlock.Thinking
        assertEquals("sig_abc", tb.signature)
        assertEquals(1700000010000L, tb.startedAtMs)
        val stu = a1.blocks[1] as ReplyBlock.ServerToolUse
        assertEquals(listOf("唐代长安西市"), stu.info.queries)
        val wsr = a1.blocks[2] as ReplyBlock.WebSearchResult
        assertEquals("史料库", wsr.items.first().siteName)
        val wfr = a1.blocks[3] as ReplyBlock.WebFetchResult
        assertEquals("enc_page_sig", wfr.signature)
        assertEquals("卷宗详情", wfr.result.title)
        val txt = a1.blocks[4] as ReplyBlock.Text
        assertEquals("秋雨落满朱雀大街。", txt.citations.first().citedText)
        // Verify zero-copy single-block sharing!
        assertTrue(a1.content === txt.text)

        // Verify Assistant message #2 (live status normalized to STOPPED, error object mapped, branch selected!)
        val a2 = sess.messages[2]
        assertEquals(ReplyStatus.STOPPED, a2.status)
        assertEquals("网络连接中断", a2.errorMessage)
        assertEquals(listOf("m-u1", "m-a2"), sess.visibleMessages().map { it.id })
    }

    /**
     * 验证 `LocationCatalog` 对直辖市、主要城市、未知区县码省级回退及英文环境的显示名称解析，确保绝不向提示词泄露原始 6 位行政区划数字。
     */
    @Test
    fun locationCatalog_resolvesMunicipalitiesMajorCitiesCountyFallbacksAndEnglishLocale() {
        val cases = listOf(
            UserLocation(region = "CN", province = "110000", city = "110100") to "北京市",
            UserLocation(region = "CN", province = "120000", city = "120100") to "天津市",
            UserLocation(region = "CN", province = "310000", city = "310100") to "上海市",
            UserLocation(region = "CN", province = "500000", city = "500100") to "重庆市",
            UserLocation(region = "CN", province = "440000", city = "440300") to "深圳市",
            UserLocation(region = "CN", province = "330000", city = "330100") to "杭州市",
            // Unknown 6-digit county code falls back cleanly to province without leaking raw digits
            UserLocation(region = "CN", province = "440000", city = "440305") to "广东省",
        )
        for ((loc, expectedZh) in cases) {
            val actual = LocationCatalog.displayName(loc, AppLocale.ZH_CN)
            assertEquals(expectedZh, actual)
            assertTrue("Must never leak raw 6-digit code in '$actual'", !Regex("""\d{6}""").containsMatchIn(actual))
            val reminder = LocationCatalog.createLatestReminder(AppLocale.ZH_CN, loc)
            assertTrue("latest_reminder must contain ',$expectedZh,App,中文' without 6-digit code: $reminder", reminder.contains(",$expectedZh,App,中文") && !Regex("""\d{6}""").containsMatchIn(reminder))
        }
        val enDisplay = LocationCatalog.displayName(UserLocation(region = "CN", province = "310000", city = "310100"), AppLocale.EN_US)
        assertEquals("China", enDisplay)
    }
}
