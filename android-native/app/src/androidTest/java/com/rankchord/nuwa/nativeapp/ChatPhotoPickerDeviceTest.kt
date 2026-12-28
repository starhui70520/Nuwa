package com.rankchord.nuwa.nativeapp

import android.app.Activity
import android.content.ClipData
import android.content.Intent
import android.net.Uri
import androidx.activity.result.contract.ActivityResultContracts
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class ChatPhotoPickerDeviceTest {
    private val context = InstrumentationRegistry.getInstrumentation().targetContext

    @Test fun photosNeverOpenTheDocumentPickerAndFilesStillDo() {
        val photos = ChatPhotoPicker.createIntent(context, Unit)
        assertNotEquals(Intent.ACTION_OPEN_DOCUMENT, photos.action)
        assertNotEquals(Intent.ACTION_GET_CONTENT, photos.action)
        assertEquals("image/*", photos.type)
        val gallery = ChatPhotoPicker.galleryIntent(context)
        assertEquals(Intent.ACTION_PICK, gallery.action)
        assertEquals("image/*", gallery.type)
        assertTrue(gallery.getBooleanExtra(Intent.EXTRA_ALLOW_MULTIPLE, false))
        val files = ActivityResultContracts.OpenMultipleDocuments().createIntent(context, arrayOf("*/*"))
        assertEquals(Intent.ACTION_OPEN_DOCUMENT, files.action)
        assertTrue(files.getBooleanExtra(Intent.EXTRA_ALLOW_MULTIPLE, false))
    }

    @Test fun aSystemGalleryWinsOverOtherImageHandlers() {
        val both = listOf("cloud", "gallery")
        assertEquals("gallery", ChatPhotoPicker.preferredGallery(both, setOf("gallery"), listOf("gallery"), "resolver"))
        assertEquals("gallery", ChatPhotoPicker.preferredGallery(both, emptySet(), listOf("gallery"), null))
        assertEquals("album", ChatPhotoPicker.preferredGallery(listOf("album","gallery"),
            setOf("album", "gallery"), listOf("gallery"), "album"))
        assertNull(ChatPhotoPicker.preferredGallery(both, setOf("missing"), emptyList(), "resolver"))
    }

    @Test fun acceptsSingleUriOrClipDataDeduplicatesAndIgnoresCancellation() {
        val uris = (1..12).map { Uri.parse("content://photos/$it") }
        val result = Intent().setData(uris.first())
        assertEquals(listOf(uris.first()), ChatPhotoPicker.parseResult(Activity.RESULT_OK, result))
        result.clipData = ClipData.newRawUri("photos", uris.first()).apply {
            uris.forEach { addItem(ClipData.Item(it)) }
        }
        assertEquals(uris.take(10), ChatPhotoPicker.parseResult(Activity.RESULT_OK, result))
        assertTrue(ChatPhotoPicker.parseResult(Activity.RESULT_CANCELED, result).isEmpty())
        assertTrue(ChatPhotoPicker.parseResult(Activity.RESULT_OK, null).isEmpty())
    }
}
