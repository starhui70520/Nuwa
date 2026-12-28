package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import org.junit.Assert.*
import org.junit.Test

class ImageMemoryPlanTest {
    private fun image(n: Int) = FileAttachment(id = "img$n", name = "$n.png", size = 100,
        isImage = true, mimeType = "image/png", localFileName = "$n.png")
    private fun round(n: Int, files: List<FileAttachment> = emptyList(), text: String = "question $n") =
        ContextRound(ChatMessage(id = "u$n", role = "user", content = text, files = files),
            ChatMessage(id = "a$n", role = "assistant", content = "answer $n"))
    private fun hit(n: Int, file: FileAttachment, external: Boolean = false) =
        ImageHit("u$n", file, n, "", external, "question $n", "answer $n")
    private fun plan(hits: List<ImageHit>, blocked: Set<String> = emptySet()) =
        ImageMemoryPlan(hits, blocked, false, false)
    private val span = CompactionSpan(startMessageId = "u1", endMessageId = "a8", title = "memory",
        summary = "summary", coveredRounds = 8, originalTokensEstimate = 1200, summaryTokensEstimate = 4)
    private fun item(round: ContextRound) = ProjectedContextItem.Round(round)
    private fun rounds(items: List<ProjectedContextItem>) =
        items.filterIsInstance<ProjectedContextItem.Round>().map { it.round }

    @Test fun compactedRecallPairsOriginalQuestionAndAnswerWithoutChangingHistory() {
        val f = image(1)
        val original = round(1, listOf(f))
        val history = listOf(original.question, original.reply)
        val projected = plan(listOf(hit(1, f))).project(
            listOf(ProjectedContextItem.Compaction(span, listOf(f))), history, emptyList())
        val recalled = rounds(projected).single()
        assertEquals("u1", recalled.question.id)
        assertEquals("question 1", recalled.question.content)
        assertEquals(listOf(f), recalled.question.files)
        assertEquals("answer 1", recalled.reply.content)
        assertEquals(listOf(original.question, original.reply), history)
        assertTrue((projected.first() as ProjectedContextItem.Compaction).carriedFiles.isEmpty())
    }

    @Test fun retryUsesRefreshedAttachmentMetadata() {
        val old = image(1).copy(serverId = "expired")
        val refreshed = old.copy(serverId = "fresh")
        val history = listOf(round(1, listOf(refreshed)).question)
        val projected = plan(listOf(hit(1, old))).project(
            listOf(ProjectedContextItem.Compaction(span)), history, emptyList())
        assertEquals(listOf(refreshed), rounds(projected).single().question.files)
    }

    @Test fun disabledImageIsNotRecalled() {
        val f = image(1)
        val history = listOf(round(1, listOf(f.copy(excludeFromMemory = true))).question)
        val result = plan(listOf(hit(1, f))).project(listOf(ProjectedContextItem.Compaction(span, listOf(f))),
            history, emptyList())
        assertTrue(rounds(result).isEmpty())
        assertTrue((result.single() as ProjectedContextItem.Compaction).carriedFiles.isEmpty())
    }

    @Test fun sharedHitWorksWithoutHistoryAndUsesUploadedFile() {
        val f = image(1)
        val uploaded = f.copy(serverId = "uploaded")
        val result = plan(listOf(hit(1, f, true))).withExternalFiles(mapOf(f to uploaded))
            .project(emptyList(), emptyList(), emptyList())
        assertEquals(listOf(uploaded), rounds(result).single().question.files)
    }

    @Test fun carriesStayWithinSixIncludingRequestedImages() {
        val files = (1..9).map(::image)
        val history = files.mapIndexed { i, f -> round(i + 1, listOf(f)).question }
        val result = plan(listOf(hit(1, files.first()))).project(
            listOf(ProjectedContextItem.Compaction(span, files)), history, emptyList())
        val all = (result.first() as ProjectedContextItem.Compaction).carriedFiles +
            rounds(result).flatMap { it.question.files }
        assertEquals(6, all.size)
        assertEquals(all.size, all.distinctBy { it.id }.size)
        assertTrue(files.first() in all)
    }

    @Test fun activeEarlyHitSurvivesInlineBudget() {
        val rs = (1..20).map { round(it, listOf(image(it))) }
        val result = rounds(plan(listOf(hit(1, image(1)))).project(rs.map(::item),
            rs.flatMap { listOf(it.question, it.reply) }, emptyList()))
        assertEquals(listOf(image(1)), result.first().question.files)
        val files = result.flatMap { it.question.files }
        assertEquals(16, files.size)
        assertEquals(16, files.distinctBy { it.id }.size)
        assertEquals(20, result.size)
    }

    @Test fun ruleImagesAndDocumentsRemainWithoutDuplicatingActiveHit() {
        val rule = image(1)
        val doc = FileAttachment(id = "doc", name = "rules.txt", size = 20, isImage = false, mimeType = "text/plain")
        val r = round(1, listOf(rule, doc), "Rules: follow this image")
        val result = plan(listOf(hit(1, rule))).project(
            listOf(ProjectedContextItem.Compaction(span, listOf(rule, doc)), item(r)),
            listOf(r.question, r.reply), emptyList())
        assertEquals(1, rounds(result).size)
        assertEquals(listOf(rule, doc), rounds(result).single().question.files)
        assertEquals(listOf(doc), (result.first() as ProjectedContextItem.Compaction).carriedFiles)
    }

    @Test fun focusedQuestionMovesOnlyTheRequestedVisualNearTheCurrentTurn() {
        val turns = (1..30).map { n -> round(n, listOf(image(n))) }
        val wanted = hit(2,image(2)).copy(ordinal = 2)
        val plan = ImageMemoryPlan(listOf(wanted), emptySet(), false, false, focused = true)
        val projected = rounds(plan.project(turns.map(::item), turns.flatMap { listOf(it.question, it.reply) }, emptyList()))
        assertEquals(listOf(image(2)),projected.flatMap { it.question.files })
        assertEquals(listOf(image(2)),projected.last().question.files)
        assertTrue("第2轮" in projected.last().question.content)
        assertEquals("question 2",projected[1].question.content)
        assertEquals("answer 2",projected[1].reply.content)
        assertEquals(30,turns.flatMap { it.question.files }.size)
    }

    @Test fun askingForFirstDoesNotPutSecondImageAheadOfItInASummary() {
        val cards = (1..12).map { n -> round(n, listOf(image(n))) }
        val items = listOf(ProjectedContextItem.Compaction(span, (1..6).map(::image))) + cards.drop(8).map(::item)
        val plan = ImageMemoryPlan(listOf(hit(1,image(1)).copy(ordinal = 1)),emptySet(),false,false,focused = true)
        val projected = plan.project(items, cards.flatMap { listOf(it.question,it.reply) }, listOf(image(99)))
        assertTrue((projected.first() as ProjectedContextItem.Compaction).carriedFiles.isEmpty())
        assertEquals(listOf(image(1)),rounds(projected).flatMap { it.question.files })
        assertTrue("第1张" in rounds(projected).last().question.content)
    }
}
