package com.rankchord.nuwa.nativeapp

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.data.ChatDatabase
import com.rankchord.nuwa.nativeapp.data.KnowledgeDatabase
import com.rankchord.nuwa.nativeapp.model.*
import com.rankchord.nuwa.nativeapp.service.*
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File
import java.util.UUID

/** Exercise the real attachment resolver, live role bindings and chat persistence in private test stores. */
@RunWith(AndroidJUnit4::class)
class ImageMemoryEngineTest {
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val settings = AppSettings(apiKey = "synthetic", apiBaseUrl = "https://offline.invalid/v1",
        apiModel = "fixture", apiProtocol = ApiProtocol.OPENAI)
    private val owner = ImageMemory.owner(settings)
    private val question = ChatMessage(role = "user", content = "请看一下星澜那张图片。")
    private val photo = FileAttachment(id = "f1", name = "card.png", size = 4, isImage = true,
        mimeType = "image/png", localFileName = "first.png")
    private val other = photo.copy(id = "f2", localFileName = "second.png")
    private val q = ChatMessage(role = "user", content = "原会话私有文字", files = listOf(photo))
    private val a = ChatMessage(role = "assistant", content = "白衣，银色长发，蓝眼睛。")
    private val chat = ChatSession(messages = listOf(q,a)).normalizedTree()

    private fun isolated(test: (ChatDatabase, KnowledgeDatabase, ImageMemory, File) -> Unit) {
        val key = "memory-" + UUID.randomUUID()
        val dir = File(context.cacheDir,key)
        val db = ChatDatabase(context, "$key-chat.db")
        val studio = KnowledgeDatabase(context, "$key-studio.db")
        try {
            check(dir.mkdir())
            for (name in listOf("first.png","second.png")) File(dir,name).writeBytes(byteArrayOf(1,2,3,4))
            db.saveSession(chat)
            test(db, studio, ImageMemory(db,studio,AttachmentStore(context).inImportDirectory(dir)), dir)
        } finally {
            db.close()
            studio.close()
            context.deleteDatabase("$key-chat.db")
            context.deleteDatabase("$key-studio.db")
            dir.listFiles()?.forEach { it.delete() }
            dir.delete()
        }
    }

    @Test fun legacyRepliesAreLocalSearchHintsAndMissingOriginalIsReported() = isolated { _,_,memory,dir ->
        val ask = question.copy(content = "那张银发白衣的照片")
        val history = chat.visibleMessages()
        val match = memory.lookup(chat.id,history,null,ask,settings,null)
        assertEquals(listOf(1),match.rounds)
        assertEquals(photo,match.plan!!.hits.single().file)
        assertTrue(File(dir,"first.png").delete())
        val missing = memory.lookup(chat.id,history,null,ask,settings,null)
        assertEquals(ImageNotice.MISSING, missing.notice)
        assertTrue(missing.rounds.isEmpty())
    }

    @Test fun explicitlySharedImageNeverCarriesSourceTextAndChecksLiveRole() = isolated { db,studio,memory,_ ->
        val local = memory.rows(chat.id,chat.visibleMessages(),owner,"actor").single()
        assertTrue(db.imageMemories.save(local,owner,"actor","星澜",ImageVisibility.CHARACTER))
        fun shared(actor: String?, config:AppSettings = settings) =
            memory.lookup("other-chat",emptyList(),null,question,config,actor).plan?.hits.orEmpty()
        assertTrue(shared("actor").isEmpty())
        val binding = SessionCreationBinding(chat.id, SessionRoleMode.CHARACTER_CHAT, characterId="actor")
        studio.saveSessionBinding(binding)
        assertTrue(shared(null).isEmpty())
        assertTrue(shared("different").isEmpty())
        assertTrue(shared("actor",settings.copy(apiKey="unrelated")).isEmpty())
        assertTrue(shared("actor",settings.copy(apiBaseUrl="https://other.invalid/v1")).isEmpty())
        val hit = shared("actor",settings.copy(apiModel="changed-model")).single()
        assertTrue(hit.external)
        assertTrue("星澜" in hit.caption)
        assertFalse(q.content in hit.caption)
        assertFalse(a.content in hit.reply)
        studio.saveSessionBinding(binding.copy(characterId="different"))
        assertTrue(shared("actor").isEmpty())
        assertTrue(shared("different").isEmpty())
    }

    @Test fun batchNamesAndRelativePositionsStayPaired() = isolated { _,_,memory,_ ->
        val multi = q.copy(content="这两张图片分别叫「桃花溪边」和「海岛晚风」，请只回收到。",files=listOf(photo,other))
        val history=listOf(multi,a)
        for (query in listOf("海岛晚风那张图片", "第1轮的第二张图")) {
            val found = memory.lookup(chat.id,history,null,question.copy(content=query),settings,null)
            val hit=found.plan!!.hits.single()
            assertEquals(other.id,hit.file.id)
            assertEquals(2,hit.originalPosition)
            assertEquals("海岛晚风",hit.alias)
            val pair = found.plan.project(emptyList(),history,emptyList()).single() as ProjectedContextItem.Round
            assertEquals(listOf(other),pair.round.question.files)
            assertTrue("原第 2 张" in pair.round.question.content)
        }
    }

    @Test fun disablingAnImageSuppressesLiveReplayAndErasesItsDescription() = isolated { db,_,memory,_ ->
        val history=chat.visibleMessages()
        val local=memory.rows(chat.id,history,owner,null).single()
        assertTrue(db.imageMemories.save(local,owner,null,"星澜",ImageVisibility.USER))
        assertTrue(db.imageMemories.save(local,owner,null,"",ImageVisibility.SESSION,"蓝眼睛"))
        assertTrue(db.imageMemories.save(local,owner,null,"",ImageVisibility.OFF))
        val plan=memory.lookup(chat.id,history,null,question,settings,null).plan!!
        val result=plan.project(listOf(ProjectedContextItem.Round(ContextRound(q,a))),history,emptyList())
        assertTrue((result.single() as ProjectedContextItem.Round).round.question.files.isEmpty())
        val disabled=memory.rows(chat.id,history,owner,null).single()
        assertEquals("",disabled.alias)
        assertEquals("",disabled.description)
        assertTrue(memory.rows("elsewhere",emptyList(),owner,null).isEmpty())
        assertTrue(db.imageMemories.save(disabled,owner,null,"",ImageVisibility.SESSION))
        val noImages = question.copy(content="这次不要引用历史图片")
        val declined=memory.lookup(chat.id,history,null,noImages,settings,null).plan!!
        val projected=declined.project(listOf(ProjectedContextItem.Round(ContextRound(q,a))),history,emptyList())
        assertTrue((projected.single() as ProjectedContextItem.Round).round.question.files.isEmpty())
    }

    @Test fun currentImageWinsUnlessAnEarlierPhotoIsExplicitlyRequested() = isolated { _,_,memory,_ ->
        val recent = question.copy(content = "这张照片上的数字是什么？", files = listOf(other))
        val history = chat.visibleMessages()
        val local = memory.lookup(chat.id,history,null,recent,settings,null)
        val previous = listOf(ProjectedContextItem.Round(ContextRound(q,a)))
        val projected = local.plan!!.project(previous,history,recent.files)
        assertTrue((projected.single() as ProjectedContextItem.Round).round.question.files.isEmpty())
        assertEquals(listOf(other),recent.files)
        val contrast = recent.copy(content="比较我现在发的照片与上一张图的不同")
        val compare = memory.lookup(chat.id,history,null,contrast,settings,null)
        assertEquals(photo.id,compare.plan!!.hits.single().file.id)
    }

    @Test fun changingBranchesTemporarilyRemovesTheSharedSource() = isolated { db,_,memory,_ ->
        val first = ChatMessage(role="user",content="开始。")
        val rootAnswer = ChatMessage(role="assistant",content="好。",parentId=first.id,selectedChildId=q.id)
        val side = ChatMessage(role="user",content="另一条分支",parentId=rootAnswer.id)
        val tree = chat.copy(rootMessageId=first.id,messages=listOf(first.copy(selectedChildId=rootAnswer.id),
            rootAnswer,q.copy(parentId=rootAnswer.id,selectedChildId=a.id),a.copy(parentId=q.id),side))
        db.saveSession(tree)
        val img=memory.rows(tree.id,tree.visibleMessages(),owner,null).single()
        assertTrue(db.imageMemories.save(img,owner,null,"星澜",ImageVisibility.USER))
        fun visible() = memory.lookup("elsewhere",emptyList(),null,question,settings,null).plan?.hits.orEmpty()
        assertEquals(photo.id, visible().single().file.id)
        db.saveSession(tree.copy(messages=tree.messages.map { if(it.id==rootAnswer.id) it.copy(selectedChildId=side.id) else it }))
        assertTrue(visible().isEmpty())
        db.saveSession(tree)
        assertEquals(photo.id, visible().single().file.id)
    }
}
