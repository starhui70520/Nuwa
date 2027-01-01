package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.service.ImageRecallRanker.Entry
import com.rankchord.nuwa.nativeapp.service.ImageRecallRanker.Result
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class ImageRecallRankerTest {
    private val garden = Entry("garden", 4, 1, "这张图叫紫藤花架，请只回收到。", "a.png")
    private val pier = Entry("pier", 8, 2, "把照片命名为「海边栈桥」", "b.png")
    private val tunnel = Entry("tunnel", 8, 3, "隧道出口", "c.png", attachmentIndex = 1)
    private val cabin = Entry("cabin", 20, 4, "Call this image Pine Cabin, just say received.", "d.png")
    private val remote = Entry("other", 4, 1, "异乡灯塔", "e.png", inSession = false)
    private val history = listOf(garden, pier, tunnel, cabin, remote)
    private val none = Result(emptyList())

    private fun find(query: String, entries: List<Entry> = history) = ImageRecallRanker.rank(query, entries)
    private fun keys(vararg keys: String) = Result(keys.toList())

    @Test fun explicitNameBeatsRepeatedBoilerplateAndVisualMentions() {
        val distractors = (1..100).map { i ->
            Entry("noise$i", i + 5, i + 1, "请只回收到。", "img$i.png", "紫藤花架，四位数，收到。")
        }
        val q = "还记得之前的紫藤花架吗？请只回答紫藤花架这张图片上的四位数"
        assertEquals(keys("garden"), find(q, listOf(garden) + distractors))
        assertEquals(keys("garden"), find("还记得紫藤花架吗？"))
        assertEquals(keys("pier"), find("海边栈桥这张图里的字是什么？"))
        assertEquals(keys("cabin"), find("Please read the number on the PINE CABIN picture."))
    }

    @Test fun aTieDoesNotLeakOneOfSeveralSameNameOccurrences() {
        val repeated = garden.copy(key = "later", round = 10, ordinal = 2, description = "四位数，红色")
        val entries = listOf(garden, repeated)
        val q = "请找出之前名为紫藤花架的那张图片，上面写的四位数是什么？"
        assertEquals(Result(emptyList(), ambiguous = true), ImageRecallRanker.rank(q, entries, setOf(10), limit = 1))
        assertEquals(keys("later"), find("第10轮那张紫藤花架的图", entries))
        assertEquals(keys("garden"), find("第一张图", entries))
    }

    @Test fun explicitRoundAndImagePositionStayInTheirOwnCoordinateSystems() {
        assertEquals(keys("cabin"), find("第四张图是什么？"))
        assertEquals(keys("cabin"), find("第４张照片"))
        assertEquals(keys("cabin"), find("the fourth image"))
        assertEquals(keys("garden"), find("第4轮的图片"))
        assertEquals(keys("garden"), find("round #4 photo"))
        assertEquals(keys("tunnel"), find("第八轮的第二张图"))
        assertEquals(keys("tunnel"), find("第8轮里隧道出口那张照片"))
        assertEquals(Result(emptyList(), ambiguous = true), find("第八轮的图片"))
        assertEquals(none, find("第九轮的第一张图"))
        assertEquals(none, find("第零张图"))
        assertEquals(none, find("第0轮的图片", listOf(garden.copy(round = 0))))
        assertEquals(none, find("第2张图", listOf(garden, cabin, remote)))
        assertEquals(none, find("第8轮第一张图", listOf(tunnel, remote)))
    }

    @Test fun recentAndPreviousAreLocalEvenWhenAnotherSessionIsNewer() {
        for (q in listOf("上一张图", "刚才发的那张照片", "刚才那张", "最近一张", "最后一张图", "the previous picture", "latest image")) {
            assertEquals(q, keys("cabin"), find(q))
        }
        assertEquals(keys("tunnel"), find("倒数第二张图"))
        assertEquals(keys("tunnel"), find("上上张图里面有什么？"))
        assertEquals(keys("tunnel"), find("the second-to-last photo"))
        assertEquals(keys("garden"), find("最早的那张照片"))
        assertEquals(none, find("the last image", listOf(remote)))
        assertEquals(none, find("第4轮的图片", listOf(remote)))
        assertEquals(keys("other"), find("以前那张叫异乡灯塔的图还记得吗？"))
    }

    @Test fun comparisonsResolveIndependentlyAndHonorTheRequestedOrder() {
        assertEquals(keys("cabin", "garden"), find("比较第四张和第一张图片"))
        assertEquals(keys("garden", "cabin"), find("Compare the first and fourth images"))
        assertEquals(keys("garden", "pier"), find("对比紫藤花架和海边栈桥这两张图"))
        assertEquals(keys("garden", "pier"), find("对比紫藤花架和海边栈桥"))
        assertEquals(keys("pier", "tunnel"), find("比较第8轮第一张和第二张图片的差别"))
        assertEquals(keys("tunnel", "cabin"), find("最近两张图的区别是什么？"))
        assertEquals(keys("tunnel", "cabin"), find("compare the last two photos"))
        assertEquals(none, find("比较紫藤花架和从未发过的沙漠绿洲两张照片"))
        assertEquals(keys("cabin"), ImageRecallRanker.rank("比较第四张和第一张图片", history, limit = 1))
        assertEquals(none, ImageRecallRanker.rank("第4轮的照片", history, limit = 0))
    }

    @Test fun visualFeaturesCanCoexistAcrossDescriptionAndTags() {
        val white = garden.copy(caption = "", description = "穿白色衣服", tags = listOf("银色长发", "短靴"))
        val black = pier.copy(caption = "", description = "穿黑衣，银色长发")
        val red = tunnel.copy(caption = "", description = "白衣，红色短发")
        val entries = listOf(white, black, red)
        assertEquals(keys("garden"), find("请找那张白衣长银发的照片", entries))
        assertEquals(keys("garden"), find("穿白色衣服、留着银色长发的那张图", entries))

        val english = listOf(
            white.copy(description = "A person with long silver hair", tags = listOf("white clothing")),
            black.copy(description = "A person in black clothing, long silver hair"),
            red.copy(description = "Short hair, white clothing"),
        )
        assertEquals(keys("garden"), find("Which picture shows white clothing and long silver hair?", english))
    }

    @Test fun visualQuestionsCanIdentifyKnownPeopleWithoutTheWordImage() {
        val portrait = garden.copy(caption = "这是月璃的立绘，请只回收到。", description = "女孩穿白色连衣裙，银色长发")
        val other = pier.copy(caption = "这是星夏的立绘", description = "女孩穿黑色长裙，银色长发")
        val entries = listOf(portrait, other)
        assertEquals(keys("garden"), find("月璃的耳饰是什么颜色？", entries))
        assertEquals(keys("garden"), find("之前那个穿白裙子的银发女孩", entries))
        assertEquals(none, find("月璃向星夏眨眨眼，耳饰在灯光下闪闪发亮。", entries))
        assertEquals(none, find("月璃喜欢吃什么？", entries))
        assertEquals(none, find("还记得月璃说过什么吗？", entries))
        assertEquals(none, find("雪珑的耳饰是什么颜色？", entries))
    }

    @Test fun imageInterestAndAnUnambiguousLookupAreDifferentSignals() {
        for (q in listOf("都有哪些图", "全部图片", "上一张", "当时的场景", "画面是什么样的", "月璃的耳饰是什么颜色？")) {
            assertTrue(q, ImageRecallRanker.hasImageCue(q))
        }
        for (q in listOf("还记得月璃吗", "继续", "请只回复收到", "不要看之前的图", "画一张图")) {
            assertTrue(q, !ImageRecallRanker.hasImageCue(q))
        }
        assertEquals(none, find("都有哪些图"))
        assertEquals(none, find("全部图片"))
    }

    @Test fun ocrUsesWholeTokensAndFilenameAndAliasMatchesAreCaseInsensitive() {
        val receipt = garden.copy(description = "OCR ５７９６ AB92", aliases = listOf("Orchid Archive"), fileName = "DSC_0578.JPG")
        val wrong = pier.copy(description = "ID 157960 XAB92Y")
        val entries = listOf(receipt, wrong)
        assertEquals(keys("garden"), find("哪张图片上写着5796？", entries))
        assertEquals(keys("garden"), find("which screenshot contains ab92?", entries))
        assertEquals(none, find("哪张图片上写着5796？", listOf(wrong)))
        assertEquals(none, find("which screenshot contains ab92?", listOf(wrong)))
        assertEquals(keys("garden"), find("please read DSC_0578.jpg", entries))
        assertEquals(keys("garden"), find("Do you remember ORCHID ARCHIVE?", entries))
    }

    @Test fun unrelatedQuestionsAndStaleAcknowledgementsCannotSelectAnImage() {
        for (q in listOf("", "收到", "请只回收到。", "继续", "紫藤花架怎么搭？", "第4轮我们聊了什么？", "比较第4轮和第20轮对话", "不要调取之前的图片", "生成一张图片")) {
            assertEquals(q, none, ImageRecallRanker.rank(q, history, setOf(4)))
        }
        assertEquals(none, find("这张图片请只回收到。", listOf(garden)))
        assertEquals(none, find("请找那张火山喷发的照片", listOf(garden)))
        assertEquals(none, ImageRecallRanker.rank("那张沙漠绿洲照片", history, setOf(4)))
        assertEquals(keys("garden"), ImageRecallRanker.rank("那张图片上的四位数是什么？", history, setOf(4)))
    }

    @Test fun oldOccurrencesRemainSearchableWithLargeHistoriesAndBoundedText() {
        val padding = "无关数据".repeat(10_000)
        val entries = (1..1_500).map { i ->
            Entry("image$i", i + 5, i, "只回复收到。", "IMG_$i.jpg", padding)
        }.toMutableList()
        entries[11] = entries[11].copy(caption = padding + "这幅画叫雨夜归舟，请回收到。")
        assertEquals(keys("image12"), find("记得雨夜归舟吗？", entries))
        assertEquals(keys("image12"), find("第十二张图片", entries))
        assertEquals(keys("image1003"), find("第一千零三张照片", entries))
        assertTrue(find("第999999999张图", entries).keys.isEmpty())
    }

    @Test fun eachImageInABatchKeepsItsOwnExplicitName() {
        val expected = listOf("紫藤花架", "海边栈桥")
        assertEquals(expected, ImageRecallRanker.labelsForBatch("分别叫「紫藤花架」和「海边栈桥」，请只回收到。", 2))
        assertEquals(expected, ImageRecallRanker.labelsForBatch("依次命名为紫藤花架、海边栈桥。", 2))
        assertEquals(expected, ImageRecallRanker.labelsForBatch("第二张叫海边栈桥，第一张叫紫藤花架。", 2))
        assertEquals(emptyList<String>(), ImageRecallRanker.labelsForBatch("这两张都是在紫藤花架拍的。", 2))
        assertEquals(emptyList<String>(), ImageRecallRanker.labelsForBatch("分别叫「紫藤花架」和「海边栈桥」。", 3))
    }

    @Test fun explicitRefusalOfOldPicturesIsSeparateFromRoutineAcknowledgements() {
        for (q in listOf("这次不要看以前的图片", "不用再引用之前的照片", "这次不要查看任何历史图片，请只回答 NA。",
            "请勿回看那张照片", "不要附带旧相片", "Do not upload prior pictures.", "Don't use previous photos.")) {
            assertTrue(q, ImageRecallRanker.declinesHistoryImages(q))
            assertEquals(none, find(q))
        }
        assertTrue(!ImageRecallRanker.declinesHistoryImages("请只回收到。"))
    }
}
