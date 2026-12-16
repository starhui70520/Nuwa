package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.service.AttachmentPolicy
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.MultipartBody
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONArray
import org.json.JSONObject
import java.util.Base64

/**
 * One explicitly requested card import. The pre-scaled JPEG never enters a saved chat, file cache,
 * or retry queue. This is deliberately separate from references carried over from chat history.
 */
internal class CharacterVisionImage(imageJpeg: ByteArray) {
    private val jpeg: ByteArray
    private val file: FileAttachment

    init {
        require(imageJpeg.size in 5..MAX_BYTES) { "识图图片为空或超过 4 MiB，请缩小后再试" }
        jpeg = imageJpeg.copyOf()
        require(jpeg[0] == 0xff.toByte() && jpeg[1] == 0xd8.toByte() && jpeg[2] == 0xff.toByte() &&
            jpeg[jpeg.lastIndex - 1] == 0xff.toByte() && jpeg.last() == 0xd9.toByte()) {
            "未能生成完整的识图 JPEG，请重新选择图片"
        }
        file = FileAttachment(name = "character.jpg", size = jpeg.size.toLong(), isImage = true, mimeType = "image/jpeg")
    }

    fun attach(
        params: StreamChatParams,
        scope: String,
        upload: (Request) -> String,
    ): StreamChatParams {
        require(params.secret.isNotBlank() && params.baseUrl.isNotBlank() && params.model.isNotBlank()) {
            "当前识图渠道尚未获得授权，请检查登录或 API 配置"
        }
        require(params.question.role == "user" && params.question.files.isEmpty() && params.history.isEmpty() &&
            params.compactions.isNullOrEmpty() && params.imageCap == 1 && params.prefixReply == null &&
            !params.searchEnabled && !params.wantsTitle && params.latestReminder == null && params.omitExtendedFor1M)
        require(!params.useAccount || params.protocol == ApiProtocol.ANTHROPIC)
        val usesFiles = params.protocol != ApiProtocol.GEMINI &&
            (params.useAccount || ProviderEndpoints.isDeepSeekHost(params.baseUrl) ||
                AttachmentPolicy.isRankAI(params.protocol, params.baseUrl, params.useAccount))
        val attachment = if (usesFiles) {
            val id = upload(fileRequest(params)).trim()
            if (id.isBlank() || id == "null") throw AiStreamException("当前渠道未返回有效的图片标识")
            file.copy(serverId = id, serverIdScope = scope)
        } else file
        return params.copy(
            question = params.question.copy(files = listOf(attachment)),
            openAIFileStyleOverride = if (usesFiles) OpenAIFileStyle.DEEPSEEK_FLAT else null,
            openAIForceInlineFallback = false,
        )
    }

    /** DeepSeek account/API and RankAI keep their existing, same-channel file protocol. */
    private fun fileRequest(params: StreamChatParams): Request {
        val openAI = params.protocol == ApiProtocol.OPENAI
        val url = if (openAI) ProviderEndpoints.resolveOpenAIEndpoint(params.baseUrl, "files")
            else ProviderEndpoints.resolveAnthropicEndpoint(params.baseUrl, params.useAccount, "files")
        val multipart = MultipartBody.Builder().setType(MultipartBody.FORM)
        if (openAI) multipart.addFormDataPart("purpose", "user_data")
        multipart.addFormDataPart("file", file.name, jpeg.toRequestBody(file.mimeType.toMediaType()))
        return ProviderRequests.fileRequest(url, params.secret, params.useAccount, openAI)
            .header("Accept", "application/json")
            .post(multipart.build())
            .build()
    }

    fun inlineContent(protocol: ApiProtocol, text: String, trace: RequestAttachments.Builder): JSONArray {
        val data = Base64.getEncoder().encodeToString(jpeg)
        val image = when (protocol) {
            ApiProtocol.ANTHROPIC -> JSONObject().put("type", "image").put("source", JSONObject()
                .put("type", "base64").put("media_type", file.mimeType).put("data", data))
            ApiProtocol.OPENAI -> JSONObject().put("type", "image_url").put("image_url",
                JSONObject().put("url", "data:${file.mimeType};base64,$data"))
            ApiProtocol.GEMINI -> JSONObject().put("inlineData",
                JSONObject().put("mimeType", file.mimeType).put("data", data))
        }
        val prompt = JSONObject().put("text", text)
        if (protocol != ApiProtocol.GEMINI) prompt.put("type", "text")
        return JSONArray().put(trace.bind(image, file, current = true, reference = false)).put(prompt)
    }

    companion object {
        const val MAX_BYTES = 4 * 1024 * 1024

        fun safeFailure(error: Exception): AiStreamException {
            val streamError = error as? AiStreamException
            val status = streamError?.httpStatus?.takeIf { it in 400..599 }
                ?: streamError?.gatewayStatus
            val reason = when {
                status == 401 || status == 403 -> "当前识图渠道未获得授权，请检查登录或 API 配置"
                status == 413 -> "当前渠道拒绝了图片大小，请缩小图片后再试"
                status == 429 -> "当前识图渠道额度或频率受限，请稍后再试"
                streamError?.kind == AiFailureKind.InterruptedStream -> "未完整收到识图结果，请重试"
                status != null && status >= 500 -> "当前识图服务暂时不可用，请稍后重试"
                else -> "识图失败，请检查网络及当前模型是否支持图片输入"
            }
            return AiStreamException(reason + (status?.let { "（HTTP $it）" } ?: ""), status ?: 0)
        }
    }
}
