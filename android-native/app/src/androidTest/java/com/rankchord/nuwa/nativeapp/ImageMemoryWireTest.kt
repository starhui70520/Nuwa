package com.rankchord.nuwa.nativeapp

import android.graphics.Bitmap
import android.graphics.Color
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.model.*
import com.rankchord.nuwa.nativeapp.network.AiStreamClient
import com.rankchord.nuwa.nativeapp.network.RequestAttachments
import com.rankchord.nuwa.nativeapp.network.StreamChatParams
import com.rankchord.nuwa.nativeapp.service.AttachmentStore
import com.rankchord.nuwa.nativeapp.service.ImageHit
import com.rankchord.nuwa.nativeapp.service.ImageMemoryPlan
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.runBlocking
import okhttp3.OkHttpClient
import okio.Buffer
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File
import java.util.UUID

/** Real provider encoders, intercepted before any DNS or network call. */
@RunWith(AndroidJUnit4::class)
class ImageMemoryWireTest {
    @Test fun allThreeProtocolsKeepTheRequestedPhotoOnceAndItsCaptionNearby() {
        val ctx = InstrumentationRegistry.getInstrumentation().targetContext
        val directory = File(ctx.cacheDir,"memory-wire-" + UUID.randomUUID())
        check(directory.mkdir())
        try {
            val store = AttachmentStore(ctx).inImportDirectory(directory)
            val history = (1..24).flatMap { n ->
                val picture = File(directory,"photo$n.png")
                val image = Bitmap.createBitmap(64,64,Bitmap.Config.ARGB_8888)
                image.eraseColor(Color.rgb(n * 9,65,147))
                picture.outputStream().use { check(image.compress(Bitmap.CompressFormat.PNG,100,it)) }
                image.recycle()
                val f = FileAttachment(id = "img$n",name = "photo.png",size = picture.length(),isImage = true,
                    mimeType = "image/png",localFileName = picture.name)
                listOf(ChatMessage(id = "u$n",role = "user",content = "原始名称$n",files = listOf(f)),
                    ChatMessage(id = "a$n",role = "assistant",content = "收到"))
            }
            val original = history[6].files.single()
            val plan = ImageMemoryPlan(listOf(ImageHit("u4",original,4,"紫藤花架",false,"原始名称4","收到",ordinal=4)),
                emptySet(),false,false,focused=true)
            val span = CompactionSpan(startMessageId="u1",endMessageId="a16",coveredRounds=16,
                title="历史",summary="讨论了若干张图片。",originalTokensEstimate=800,summaryTokensEstimate=6)
            for (protocol in listOf(ApiProtocol.OPENAI,ApiProtocol.GEMINI,ApiProtocol.ANTHROPIC)) {
                for (compressed in listOf(true,false)) {
                    var wire = ""
                    var trace:RequestAttachments? = null
                    val local = OkHttpClient.Builder().addInterceptor { chain ->
                        val buffer=Buffer()
                        chain.request().body!!.writeTo(buffer)
                        wire=buffer.readUtf8()
                        throw IllegalStateException("offline capture complete")
                    }.build()
                    val client=AiStreamClient(store) { local }
                    val params=StreamChatParams(protocol,"https://wire.invalid/v1","fixture",false,"test-model","",
                        history,if (compressed) listOf(span) else null,ChatMessage(role="user",content="找第四张图片"),
                        onAttachmentsBuilt={trace=it},imageMemory=plan)
                    val result=runCatching { runBlocking { client.streamChat(params).collect() } }
                    assertTrue("$protocol compressed=$compressed: ${result.exceptionOrNull()}",wire.isNotBlank())
                    val sent=checkNotNull(trace)
                    assertEquals(setOf("img4"),sent.includedHistory().map { it.fileId }.toSet())
                    assertEquals(1,sent.imageCount)
                    assertTrue(wire.contains("紫藤花架"))
                    assertTrue(wire.lastIndexOf("原始名称4") > wire.indexOf("原始名称24"))
                    assertEquals(24,history.sumOf { it.files.size })
                }
            }
        } finally {
            directory.listFiles()?.forEach { it.delete() }
            directory.delete()
        }
    }
}
