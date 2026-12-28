package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import org.junit.Assert.*
import org.junit.Test

class DocumentRecallTest {
    private fun file(id: String, ext: String = "txt", size: Long = 530L) =
        FileAttachment(id = id, name = "sample.$ext", size = size, isImage = false, mimeType = "text/plain", localFileName = "$id.$ext")

    private fun history(data: Map<Int, List<FileAttachment>>, count: Int = 20,
                        caption: (Int) -> String = { "普通参考资料" }) =
        (1..count).flatMap { n -> listOf(
            ChatMessage(id = "q$n", role = "user", content = caption(n), files = data[n].orEmpty()),
            ChatMessage(id = "r$n", role = "assistant", content = "收到"),
        ) }

    private fun span(from: Int = 1, through: Int = 12, types: Map<String, String>? = null) =
        CompactionSpan(startMessageId = "q$from", endMessageId = "r$through", title = "测试", summary = "没有答案",
            coveredRounds = through - from + 1, originalTokensEstimate = 5000, summaryTokensEstimate = 3, docTypes = types)

    private fun project(rows: List<ChatMessage>, text: String, spans: List<CompactionSpan> = listOf(span())) =
        ContextCompaction.projectContextItems(rows, spans, documentQuery = text, readRuleText = { ("content-" + it.id).repeat(6) })

    private fun List<ProjectedContextItem>.docs() = flatMap {
        when (it) {
            is ProjectedContextItem.Compaction -> it.carriedFiles
            is ProjectedContextItem.Round -> it.round.question.files
        }
    }.filterNot { it.isImage }.map { it.id }

    private fun List<ProjectedContextItem>.chosen() =
        filterIsInstance<ProjectedContextItem.Round>().filter { it.requestedDocument }.singleOrNull()?.round?.question

    private val groups = (1..2).associateWith { n -> listOf("txt","docx","pdf").map { ext -> file("$n-$ext",ext) } }
    private val captions = listOf("晨雾","海棠","冬雪","竹影","山岚","星河")

    @Test fun firstRoundAndAliasResolveAgainstSixOriginalsPreservingTheDefaultCap() {
        val rows = history(groups) { if (it == 1) "这是「晨雾」的档案。" else "这是「海棠」的档案。" }
        val baseline = project(rows,"继续")
        assertEquals(4,baseline.docs().size)
        assertFalse("1-docx" in baseline.docs())
        for ((query,expected) in listOf(
            "请只看第一轮的 sample.docx，禁止根据同名的第二轮资料猜测。" to "1-docx",
            "第一轮的 Word 文档" to "1-docx", "晨雾的 TXT 原文" to "1-txt",
            "第１轮的 sample.PDF" to "1-pdf", "第二份文档" to "1-docx",
            "第二轮第2份文档" to "2-docx", "请看第六份文档" to "2-pdf",
            "round 1 sample.txt" to "1-txt", "the second document" to "1-docx",
        )) for (spans in listOf(listOf(span()), emptyList())) {
            val result = project(rows,query,spans)
            assertEquals(query,expected,result.chosen()?.files?.single()?.id)
            assertEquals(query,1,result.docs().count { it.endsWith(expected.substringAfter('-')) })
            if (spans.isNotEmpty()) assertTrue(result.docs().size <= 4)
        }
        assertEquals(groups[1],rows[0].files)
        assertEquals(baseline.docs(),project(rows,"继续").docs())
    }

    @Test fun separateSpansAndSameNamedTailCannotDisplaceTheRequestedOccurrence() {
        val files = (0..5).associate { n -> 4 + 75*n to listOf(file("d$n")) }
        val rows = history(files,1000) {
            if (it in files) "本组档案命名为「"+captions[(it-4)/75]+"」。" else "签到"
        }
        val spans = listOf(span(1,193),span(194,350))
        for ((q,want) in mapOf("回看第4轮的图片和 TXT 文档" to "d0","最早发的「晨雾」那份 TXT" to "d0",
                "最新的 TXT" to "d5", "第379轮的星河 TXT" to "d5", "第5份文档" to "d4")) {
            assertEquals(q,listOf(want),project(rows,q,spans).docs())
        }
    }

    @Test fun anUnavailableOrDeclinedTargetNeverSlidesToAnAdjacentFile() {
        for (why in listOf("excluded","refusal","author")) {
            val rows = history(mapOf(1 to listOf(file("x").copy(excludeFromMemory = why == "excluded")),2 to listOf(file("y")))) {
                if (it == 1 && why == "author") "仅限本轮，不要记住" else "档案"
            }.map { if (it.id == "r1" && why == "refusal") it.copy(stopReason = "refusal") else it }
            for (spans in listOf(emptyList(),listOf(span()))) {
                for (q in listOf("第一轮的 sample.txt","第一份文档","第1轮的 missing.txt","别再查看旧文档")) {
                    assertTrue("$q $why",project(rows,q,spans).docs().isEmpty())
                }
                assertEquals("y",project(rows,"第二份文档",spans).chosen()?.files?.single()?.id)
                if (why == "author") assertFalse("x" in project(rows,"继续",spans).docs())
            }
        }
    }

    @Test fun aMissingAliasNeverUsesAnotherBranchAndAnAmbiguousNameIsNotAGuess() {
        val rows = history(groups) { "档案「落日」" }
        for (query in listOf("晨雾 TXT","「晨雾」的 TXT","请找 sample.txt")) {
            val result = project(rows,query)
            assertNull(query,result.chosen())
            assertTrue(query,result.docs().none { it.endsWith("-txt") })
        }
    }

    @Test fun explicitRequestCanRecoverAnAutoClassifiedOneOffAndDoesNotRaiseDefaultSizeLimits() {
        for (size in listOf(40960L, 40961L, 81920L, 81921L, 163840L)) {
            val rows = history(mapOf(4 to listOf(file("target",size = size))))
            val spans = listOf(span(types=mapOf("target" to "one_off")))
            val auto = project(rows,"继续",spans)
            assertEquals(size.toString(),size <= 40960L,"target" in auto.docs())
            assertEquals("target",project(rows,"第4轮的 TXT",spans).chosen()?.files?.single()?.id)
        }
    }

    @Test fun aReplacementByIdentifierDoesNotAlsoEraseANamesake() {
        val rows = history(mapOf(1 to listOf(file("former")),2 to listOf(file("parallel")),3 to listOf(file("new"))))
        val spans = listOf(span(types=mapOf("former" to "rule_or_persona", "parallel" to "rule_or_persona",
            "new" to "rule_replace:former")))
        val projection = project(rows,"第一轮的 sample.txt",spans)
        val text = projection.filterIsInstance<ProjectedContextItem.Compaction>().joinToString { it.span.summary }
        assertFalse("former" in projection.docs())
        assertFalse("content-former" in text)
        assertTrue("content-parallel" in text)
        assertTrue("content-new" in text)
        val shortRules = ContextCompaction.projectContextItems(rows, spans, documentQuery = "第一轮的 sample.txt",
            readRuleText = { "content-" + it.id })
        assertFalse("former" in shortRules.docs())
        val declined = project(rows,"不要查看历史文档",spans)
        assertFalse(declined.filterIsInstance<ProjectedContextItem.Compaction>().any { "content-" in it.span.summary })
    }

    @Test fun currentUploadWinsUnlessBothOldAndNewAreRequested() {
        val older = file("historical")
        val fresh = file("new")
        val rows = history(mapOf(1 to listOf(older)))
        fun projected(query: String, compacted: Boolean) = ContextCompaction.projectContextItems(rows,
            if (compacted) listOf(span()) else emptyList(), documentQuery=query, currentFiles=listOf(fresh))
        for (compacted in listOf(true, false)) {
            for (q in listOf("", "请总结刚上传的 sample.txt", "把这份文档翻译一下")) {
                assertTrue(projected(q,compacted).docs().isEmpty())
            }
            assertEquals(listOf("historical"), projected("请对比上次的 sample.txt 和这次的附件",compacted).docs())
        }
    }

    @Test fun missingChineseFilenamesAndQuotedFieldNamesAreNotInterchangeable() {
        val rows = history(mapOf(1 to listOf(file("contract","pdf").copy(name = "合同.pdf"))))
        assertTrue(project(rows,"请查第一轮的预算.pdf").docs().isEmpty())
        assertEquals("contract",project(rows,"第一份文档里的「验证码」是什么").chosen()?.files?.single()?.id)
        assertEquals("contract",project(rows,"第一轮的合同.pdf里写了什么").chosen()?.files?.single()?.id)
    }

    @Test fun positionsCanCountBackwardsAndMultipleReferencesNeverCollapseToTheFirst() {
        val rows = history((1..6).associateWith { listOf(file("d$it")) })
        assertEquals("d5",project(rows,"请找倒数第二份文档").chosen()?.files?.single()?.id)
        assertNull(project(rows,"请对比第一份和第六份文档").chosen())
        assertNull(project(rows,"请对比第一轮和第六轮的文档").chosen())
        assertEquals("2-pdf",project(history(groups),"第二份 PDF").chosen()?.files?.single()?.id)
    }

    @Test fun refusalCoversMediaEvenAtTheEndOfLongMessages() {
        val picture = file("photo","png").copy(isImage = true)
        val rows = history(mapOf(1 to listOf(picture,file("text")))) { "补充信息".repeat(1500) + "仅限本轮，不要保存" }
        val only = ContextCompaction.contextRounds(rows).first().question
        assertTrue(only.files.isEmpty())
        assertEquals(2,rows.first().files.size)
        for (q in listOf("别用第一轮的图片和文档","不要发送旧附件","Do not send previous attachments.")) {
            val long = "补充信息".repeat(1500) + q
            assertTrue(q,ImageRecallRanker.declinesHistoryImages(long))
            assertTrue(q,DocumentRecall.declines(long))
            assertTrue(project(history(groups),long).docs().isEmpty())
        }
    }

    @Test fun verbatimAnchorsKeepRequestedPositionAndHonorShortReplacements() {
        val rows = history(mapOf(1 to listOf(file("a")),2 to listOf(file("b"))))
        val titles = listOf(span(types=mapOf("a" to "rule_or_persona", "b" to "rule_or_persona")))
        val prompt = "第二轮的 sample.txt"
        val projected = project(rows,prompt,titles)
        val text = projected.filterIsInstance<ProjectedContextItem.Compaction>().joinToString { it.span.summary }
        assertTrue("content-a" in text)
        assertTrue("content-b" in text)
        assertTrue(text.indexOf("原对话第2轮") in (text.indexOf("content-a")+1) until text.indexOf("content-b"))
        val post = ContextCompaction.buildAnchoredRuleSpan(rows,titles,{ "text-" + it.id.repeat(80) },
            documentQuery = prompt, isTailFileDelivered = { true })
        assertTrue("原对话第2轮" in post!!.summary)
        val oldAndNew = listOf(span(types = mapOf("a" to "rule_or_persona", "b" to "rule_replace:a")))
        val reader = { f: FileAttachment -> if (f.id == "a") "outdated ".repeat(15) else "use new" }
        val replaced = ContextCompaction.projectContextItems(rows,oldAndNew,readRuleText=reader,
            documentQuery = "请看第一轮的 sample.txt")
        assertTrue(replaced.filterIsInstance<ProjectedContextItem.Compaction>().none { "outdated" in it.span.summary })
        assertFalse("a" in replaced.docs())
        assertNull(ContextCompaction.buildAnchoredRuleSpan(rows,oldAndNew,reader) { true })
        assertEquals(listOf("b"),ContextCompaction.projectContextItems(rows,oldAndNew,readRuleText=reader).docs())
    }

    @Test fun singleOrdinalNeverConfusesTheOriginalOrderWithTheCarriedSubset() {
        val rows = history(groups)
        val types = groups.values.flatten().associate { it.id to "reference" }
        for (spans in listOf(listOf(span(types=types)), listOf(span()), emptyList())) {
            assertEquals(listOf("1-docx"),project(rows,"按我发送文档的顺序，第二份文档里的项目核验码是什么？",spans).docs())
            assertEquals(listOf("2-docx"),project(rows,"原始顺序的倒数第二份文档",spans).docs())
            assertEquals(listOf("2-pdf"),project(rows,"第二份 PDF",spans).docs())
            assertEquals(project(rows,"继续",spans).docs(),project(rows,"对比第1份和第6份文档",spans).docs())
        }
    }

    @Test fun selectingOneDocumentLeavesStandingRulesAndPicturesAlone() {
        val picture = file("photo","png").copy(isImage=true)
        val data = groups + mapOf(
            3 to listOf(file("named").copy(name="rules.txt"),picture),
            4 to listOf(file("typed").copy(name="standing.txt")),
            17 to listOf(file("tail").copy(name="tail.txt")),
            18 to listOf(file("ordinary").copy(name="old.txt")),
        )
        val rows = history(data) { if (it==17) "请遵守文风和设定" else "普通档案" }
        val spans = listOf(span(types=mapOf("typed" to "rule_or_persona")))
        val items = ContextCompaction.projectContextItems(rows,spans,documentQuery="按顺序看第二份文档")
        assertEquals(setOf("1-docx","named","typed","tail"),items.docs().toSet())
        assertTrue(items.filterIsInstance<ProjectedContextItem.Compaction>().any { it.carriedFiles.contains(picture) })
        val anchored = project(rows,"第二份文档",spans)
        assertTrue(anchored.filterIsInstance<ProjectedContextItem.Compaction>().any { "content-typed" in it.span.summary })
        assertEquals("1-docx",anchored.chosen()?.files?.single()?.id)
    }

    @Test fun onlyReadingOneFileIsDifferentFromOnlyFormattingTheAnswer() {
        val rows = history(groups)
        for (spans in listOf(listOf(span()), emptyList())) {
            val only = "请只看第一轮的 sample.docx，它的项目核验码是什么？只回答第一轮 Word 的核验码，找不到回复 NA，禁止根据同名的第二轮资料猜测。"
            assertEquals(listOf("1-docx"),project(rows,only,spans).docs())
            assertEquals(listOf("1-docx"),project(rows,"仅查阅第一轮的 Word 文档",spans).docs())
            assertTrue(project(rows,"第一轮的 Word 文档里有什么？只回复数字",spans).docs().size > 1)
            assertTrue(project(rows,"请只看第一轮的 TXT 和 PDF",spans).docs().size > 1)
            assertTrue(project(rows,"请比较第一份文档和上次的 PDF",spans).docs().size > 1)
        }
    }
}
