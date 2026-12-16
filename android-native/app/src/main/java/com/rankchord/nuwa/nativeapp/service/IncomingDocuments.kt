package com.rankchord.nuwa.nativeapp.service

import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Process
import android.provider.OpenableColumns
import com.rankchord.nuwa.nativeapp.model.IncomingFileRequest

/** Trusted picker/camera results do not use this exported Activity entry point. */
internal object IncomingDocuments {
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

    /** Only name, type and declared length. Never open or pre-upload file contents here. */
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
