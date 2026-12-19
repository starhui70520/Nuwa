package com.rankchord.nuwa.nativeapp.service

import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Process
import android.provider.OpenableColumns
import com.rankchord.nuwa.nativeapp.model.IncomingFileRequest

/**
 * 模块职责：导出型 Activity 接收外部应用 `ACTION_VIEW` / `ACTION_SEND` 传入 `content://` URI 的跨进程权限来源审计与元数据脱敏提取器。
 * 调用链与依赖：由外部文件分享/打开入口在展示用户确认弹窗前调用；返回轻量级 [IncomingFileRequest]，依赖 [AttachmentStore.mimeFromExtension] 兜底推断 MIME。
 * 核心约束与容错边界：
 * 1. 防 Confused-Deputy（代理人混淆）攻击：[accepts] 强制要求 `content` Scheme、规范化无 `@` Authority、显式拒绝本应用自身的 `FileProvider` 与同 UID 内部 Provider，且校验调用方确实授予了 `FLAG_GRANT_READ_URI_PERMISSION`，防止恶意外部 Intent 诱导应用读取并泄露自身私有沙盒文件。
 * 2. 零正文预读与文件名净化：[describe] 仅查询 `OpenableColumns` 元数据，绝不在用户确认前打开字节流或触发预上传；文件名剥离路径分隔符、ISO 控制字符与 Unicode 双向覆盖符（BiDi Override `\u202A..\u202E` / `\u2066..\u2069`，防扩展名欺骗）并限制在 256 字符以内。
 */
internal object IncomingDocuments {
    /**
     * 校验外部传入的 [uri] 是否来自跨应用合法授权的外部 `ContentProvider`。
     */
    fun accepts(context: Context, uri: Uri): Boolean {
        if (uri.scheme != "content") return false
        val authority = uri.authority ?: return false
        if (authority.isBlank() || authority != uri.encodedAuthority || '@' in authority ||
            authority.equals("${context.packageName}.fileprovider", ignoreCase = true)
        ) return false
        return runCatching {
            val provider = context.packageManager.resolveContentProvider(authority, 0)
            provider?.applicationInfo?.uid != Process.myUid() && context.checkUriPermission(
                uri, Process.myPid(), Process.myUid(), Intent.FLAG_GRANT_READ_URI_PERMISSION,
            ) == PackageManager.PERMISSION_GRANTED
        }.getOrDefault(false)
    }

    /**
     * 仅通过 `ContentResolver.query` 读取并净化外部文件的展示名称、声明体积与 MIME 类型，不触碰文件字节内容。
     */
    fun describe(context: Context, uri: Uri): IncomingFileRequest {
        val resolver = context.contentResolver
        var name: String? = null
        var size = -1L
        val columns = arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        resolver.query(uri, columns, null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) {
                val n = cursor.getColumnIndex(columns[0])
                val s = cursor.getColumnIndex(columns[1])
                if (n >= 0 && !cursor.isNull(n)) name = cursor.getString(n)
                if (s >= 0 && !cursor.isNull(s)) size = cursor.getLong(s)
            }
        }
        val display = name.orEmpty().substringAfterLast('/').substringAfterLast('\\')
            .filterNot { it.isISOControl() || it in '\u202a'..'\u202e' || it in '\u2066'..'\u2069' }
            .trim().takeLast(256).ifBlank { "shared_file" }
        return IncomingFileRequest(
            fileName = display,
            fileSize = size,
            mimeType = resolver.getType(uri) ?: AttachmentStore.mimeFromExtension(display),
        )
    }
}
