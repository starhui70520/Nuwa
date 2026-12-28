package com.rankchord.nuwa.nativeapp

import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.net.Uri
import android.provider.MediaStore
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContract
import androidx.activity.result.contract.ActivityResultContracts

/** Chat images are selected in the photo picker or gallery. Only Files opens DocumentsUI. */
internal object ChatPhotoPicker : ActivityResultContract<Unit, List<Uri>>() {
    private const val MAX_IMAGES = 10
    private val photos = ActivityResultContracts.PickMultipleVisualMedia(MAX_IMAGES)

    override fun createIntent(context: Context, input: Unit): Intent {
        val request = PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly)
        val intent = photos.createIntent(context, request)
        // AndroidX normally falls back to OPEN_DOCUMENT when the device has no photo picker.
        return if (intent.action == Intent.ACTION_OPEN_DOCUMENT) galleryIntent(context) else intent
    }

    @Suppress("DEPRECATION")
    internal fun galleryIntent(context: Context): Intent {
        val pm = context.packageManager
        val pick = Intent(Intent.ACTION_PICK)
            .setDataAndType(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, "image/*")
            .putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
        val handlers = pm.queryIntentActivities(pick, PackageManager.MATCH_DEFAULT_ONLY)
            .map { it.activityInfo }.filter { it.exported }.distinctBy { it.packageName }
        if (handlers.size < 2) return pick

        // Prefer an actual gallery when a cloud drive also advertises image picking.
        val gallery = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_APP_GALLERY)
        val galleries = pm.queryIntentActivities(gallery, 0).mapTo(mutableSetOf()) { it.activityInfo.packageName }
        val installed = handlers.map { it.packageName }
        val system = handlers.filter { it.applicationInfo.flags and ApplicationInfo.FLAG_SYSTEM != 0 }
            .map { it.packageName }
        val chosen = preferredGallery(installed, galleries, system,
            pm.resolveActivity(pick, PackageManager.MATCH_DEFAULT_ONLY)?.activityInfo?.packageName)
        return if (chosen == null) pick else pick.setPackage(chosen)
    }

    internal fun preferredGallery(
        handlers: List<String>,
        galleries: Set<String>,
        system: List<String>,
        default: String?,
    ): String? = default?.takeIf { it in handlers && it in galleries }
        ?: handlers.singleOrNull { it in galleries }
        ?: system.singleOrNull { it in galleries }
        ?: default?.takeIf { it in handlers }
        ?: system.singleOrNull { it in handlers }

    override fun parseResult(resultCode: Int, intent: Intent?): List<Uri> =
        photos.parseResult(resultCode, intent).distinct().take(MAX_IMAGES)
}
