package com.rankchord.nuwa.nativeapp.service

import java.text.Normalizer

/**
 * 只检索调用方已授权的图片。输入按出现时间升序，位置指代仅在当前会话内有效。
 * 命名、文件名和视觉线索分开计分，不用时间或聊天轮次的弱关联打破同名平局。
 */
internal object ImageRecallRanker {
    data class Entry(
        val key: String,
        val round: Int,
        val ordinal: Int,
        val caption: String,
        val fileName: String,
        val description: String = "",
        val tags: List<String> = emptyList(),
        val inSession: Boolean = true,
        val attachmentIndex: Int = 0,
        val aliases: List<String> = emptyList(),
    )

    data class Result(val keys: List<String>, val ambiguous: Boolean = false)

    private val none = Result(emptyList())
    private val unclear = Result(emptyList(), ambiguous = true)
    private const val NUMBER = """(?:[0-9]{1,9}|[零〇一二两三四五六七八九十百千]{1,8})"""
    private const val ORDINAL = """(?:first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|\d{1,9}(?:st|nd|rd|th))"""
    private const val PHOTO = """(?:image|photo|picture|pic|screenshot|photograph)s?"""
    private val imageCue = Regex(
        """图片|图像|照片|相片|截图|插图|原图|画面|场景|图[里上中]|(?:[这那上前]|最早|最近|最初|最新|最后|刚才|刚刚)一?[张幅]|""" +
            """(?:张|幅|个|的|哪些|几|全部|所有|发过|发来|看过|对比|比较)图|第\s*$NUMBER\s*[张幅]|\b$PHOTO\b|\.(?:jpe?g|webp|png|gif|heic)\b"""
    )
    private val inventory = Regex("""(?:哪些|全部|所有|一共几张)(?:图|照片|相片|截图)|\ball (?:the )?$PHOTO\b""")
    private const val FEATURE = """(?:耳饰|耳环|头饰|发饰|头发|发色|发型|瞳色|眼睛|眼镜|衣服|衣着|穿着|服装|裙子|配饰|外貌|长相|长什么样)"""
    private val appearance = Regex(
        """$FEATURE.{0,16}(?:什么|怎么|哪种|几[个种]|[?吗])|(?:什么颜色|哪种颜色).{0,12}$FEATURE|""" +
            """(?:之前|以前|先前|刚才|上次|记得|那个|那位).{0,24}(?:穿[着了]?[^，。]{0,6}[衫衣裙裤袍]|[银白黑棕金红紫蓝粉长短]发)|""" +
            """\b(?:what|which) (?:colou?r|hairstyle|clothes|outfit)\b|\bwhat .{0,32}(?:wearing|look like)\b"""
    )
    private val memoryCue = Regex(
        """记得|记不记得|回忆|记忆里|(?:之前|以前|上次|先前|刚才).{0,8}(?:发|传|给|看)|\b(?:remember|recall|sent|uploaded)\b"""
    )
    private val noRecall = Regex(
        """(?:生成|画|绘制|制作)(?:一张|一幅|一个)?(?:新)?(?:图|照片)|\b(?:generate|draw|create) (?:an? |new ){0,2}$PHOTO\b|""" +
            """(?:请|只|仅)(?:只|仅|需|用|要|直接){0,3}(?:回复?|回答|说)\s*["“]?收到|\b(?:only|just) (?:say|reply) ["']?received\b"""
    )
    private val roundNumber = Regex("""第\s*($NUMBER)\s*(?:轮|回合)|\b(?:round|turn)\s*#?\s*(\d{1,9})\b|\b($ORDINAL)\s+(?:round|turn)\b""")
    private val position = Regex("""第\s*($NUMBER)\s*(?:张|幅|个图)|\b($ORDINAL)\s+$PHOTO\b|\b$PHOTO\s*#?\s*(\d{1,9})\b""")
    private val reversePosition = Regex("""倒数第\s*($NUMBER)\s*[张幅]|\b($ORDINAL)[ -](?:to[ -])?last\s+$PHOTO\b""")
    private val bareOrdinal = Regex("""\b($ORDINAL)\b(?!\s+(?:round|turn))""")
    private val latest = Regex(
        """上一?[张幅]|前一[张幅]|(?:最近|最新|最后|刚才|刚刚)(?:发(?:来|过)?|上传)?的?(?:(?:那|一)?[张幅]|图|照片|相片|截图)|""" +
            """最后一[张幅]|\b(?:last|previous|latest|most recent)\s+$PHOTO\b"""
    )
    private val first = Regex("""(?:最早|最初|最开始)(?:发过?)?的?(?:(?:那|一)?[张幅]|图|照片|相片|截图)""")
    private val group = Regex(
        """(最近|最后|最新|刚才|前|最早|这|那|上)\s*([两二三四五六七八九2-9])\s*[张幅]|""" +
            """\b(last|first|previous|latest|most recent)\s+(two|three|four|five|[2-9])\s+$PHOTO\b"""
    )
    private val compare = Regex("""对比|比较|区别|不同|差别|分别|异同|\b(?:compare|contrast|differences?|versus|vs)\b""")
    private val separator = Regex("""和|跟|与|、|以及|\b(?:and|with|against|versus|vs)\b""")
    private val name = Regex(
        """(?:命名为?|名叫|名为|叫做?|取名为?|记作|称为|名字是|这(?:张图[片]?|张照片)?是|\b(?:named|called|titled|labelled|labeled)\s+|\bcall (?:this|it)(?: $PHOTO)?\s+)""" +
            """\s*[:：]?\s*["'“‘「『《【]?([^"'”’」』》】,，。.!！?？:：;；\n]{1,64})"""
    )
    private val quotes = Regex("""["“‘「『《【]([^"”’」』》】\n]{1,64})["”’」』》】]""")
    private val titleSuffix = Regex("""的(?:立绘|头像|设定图?|参考图|照片|人物卡|形象|原画|人设图?)$""")
    private val generic = Regex(
        """收到|好的|明白|知道|谢谢|回复|回答|告诉|之前|以前|前面|刚才|刚刚|先前|记得|记不记得|记住|回忆|记忆|曾经|发给|发过|发来|发送|上传|传过|""" +
            """图片|图像|照片|相片|截图|原图|画面|图|内容|文字|数字|号码|编号|写着|写|显示|描述|识别|读出|说说|叫做|叫|名字|对比|比较|分别|区别|不同|差别|""" +
            """[一二三四五六七八九十两0-9]{1,2}位(?:数字|数|码)?|一下|什么|怎么|哪些|多少|哪个|上面|里面|上边|留着|身穿|穿着|""" +
            """[请只仅你我要再帮给的是了啊呢吗呀吧都在有和那这张幅中里它个把下看哪还回]"""
    )
    private val stopWords = (
        "the this that these those image images photo photos picture pictures pic pics screenshot screenshots photograph photographs " +
            "please just only reply answer received thanks remember recall earlier before previously sent uploaded again showed " +
            "can could would will you your our mine what where which who how tell read describe show from with for and are was were " +
            "does did have has had there its about text number numbers code digit digits written compare difference differences between " +
            "named called wearing his her their one look find"
        ).split(' ').toSet()
    private val words = Regex("""[\u3400-\u9fff]+|[a-z0-9]+""")
    private val color = Regex("""([白黑金银灰棕褐红橙黄绿青蓝紫粉])色的?""")
    private val hair = Regex("""([长短])([白黑金银灰棕褐红橙黄绿青蓝紫粉])发""")
    private val hairColor = Regex("""([白黑金银灰棕褐红橙黄绿青蓝紫粉])[长短]发""")
    private val skirt = Regex("""(?:连衣|长|短)?裙子?""")
    private val englishNumbers = listOf("zero", "one", "two", "three", "four", "five")
    private val englishOrdinals = listOf("zero", "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth")

    private val orderedNames = Regex(
        """(?:分别|依次|按顺序)(?:命名为?|名为|名叫|叫做?|是|取名为?)\s*[:：]?\s*|\b(?:named|called|labelled|labeled) in order\s*[:：]?\s*""",
        RegexOption.IGNORE_CASE,
    )
    private val nameSeparator = Regex("""\s*(?:、|,|，|和|与|及|以及|\band\b)\s*""", RegexOption.IGNORE_CASE)
    private val orderedSlots = Regex(
        """第\s*($NUMBER)\s*[张幅](?:图片|图|照片)?(?:叫做?|是|名为|命名为?)\s*["“「『《【]?([^"”」』》】,，、。\n；;]{1,64})""",
    )
    private val refuseHistory = Regex(
        """(?:不要|别|无需|不用|请勿|禁止|不需要)(?:再)?(?:查看|看|回看|调取|检索|引用|用|使用|读取|回忆|回顾|找|附带|附上|加载|发送|上传|传送|带上|调用|访问|查阅).{0,16}(?:图|照片|相片|附件)|""" +
            """\b(?:do not|don't|never) (?:use|refer to|include|look at|retrieve|send|upload|attach|load|view) .{0,24}(?:$PHOTO|attachments?)\b""",
        RegexOption.IGNORE_CASE,
    )

    /** Infer an order only when the author explicitly paired every position with a name. */
    fun labelsForBatch(text: String, count: Int): List<String> {
        if (count !in 2..32 || text.isBlank()) return emptyList()
        val bounded = text.take(1_536)
        val lead = orderedNames.find(bounded)
        if (lead != null) {
            val list = bounded.substring(lead.range.last + 1).substringBefore('。').substringBefore('\n')
            val quoted = quotes.findAll(list).map { it.groupValues[1].trim() }.toList()
            val labels = quoted.ifEmpty {
                nameSeparator.split(list.substringBefore("，请").substringBefore(", please")).map { it.trim() }
            }
            return labels.takeIf {
                it.size == count && it.all { label -> label.length in 1..64 } && it.distinct().size == count
            }.orEmpty()
        }
        val pairs = orderedSlots.findAll(bounded).map { match ->
            number(match.groupValues[1]) to match.groupValues[2].trim()
        }.toList()
        if (pairs.size != count || pairs.map { it.first }.sorted() != (1..count).toList()) return emptyList()
        return pairs.sortedBy { it.first }.map { it.second }.takeIf { it.distinct().size == count }.orEmpty()
    }

    fun declinesHistoryImages(query: String): Boolean = refuseHistory.containsMatchIn(query)

    fun requestsInventory(query: String): Boolean = inventory.containsMatchIn(normalize(query, 1_536))

    /** With a fresh upload, “this picture” points to the new attachment unless history is requested. */
    fun refersToHistory(query: String): Boolean {
        val q = normalize(query, 1_536)
        return memoryCue.containsMatchIn(q) || compare.containsMatchIn(q) || latest.containsMatchIn(q) ||
            first.containsMatchIn(q) || position.containsMatchIn(q) || roundNumber.containsMatchIn(q) ||
            inventory.containsMatchIn(q) || previousMention.containsMatchIn(q)
    }

    private val previousMention = Regex("""之前|以前|先前|上次|刚才|老图|旧图|那张|和.{1,15}(?:图|照)|\b(?:prior|previous|earlier|old|before)\b""")

    /** 上下文装配器也用这个判断保留默认图片。仅凭“记得”之类的对话词不触发。 */
    internal fun hasImageCue(query: String): Boolean {
        val q = normalize(query, 1_536)
        return !noRecall.containsMatchIn(q) && !declinesHistoryImages(query) && (imageCue.containsMatchIn(q) || appearance.containsMatchIn(q))
    }

    private val newPicture = Regex(
        """现在发|新发|刚上传|这次发|最新上传|这张|这幅|新图|当前图片|\b(?:this|current|new|just uploaded) $PHOTO\b"""
    )

    fun rank(
        query: String, entries: List<Entry>, recalledRounds: Set<Int> = emptySet(),
        limit: Int = 3, hasNewPicture: Boolean = false,
    ): Result {
        if (limit <= 0 || entries.isEmpty()) return none
        val q = normalize(query, 1_536)
        if (q.isEmpty() || noRecall.containsMatchIn(q) || declinesHistoryImages(query)) return none
        if (inventory.containsMatchIn(q) && terms(inventory.replace(q, " ")).isEmpty()) return none
        val round = roundNumber.find(q)
        if (round?.number() == 0) return none
        val comparing = compare.containsMatchIn(q) || position.findAll(q).take(2).count() == 2
        val pair = comparing && separator.containsMatchIn(q)
        val namedOnly = !imageCue.containsMatchIn(q) && !appearance.containsMatchIn(q)
        if (namedOnly && round != null && round.value != q) return none
        if (namedOnly && !memoryCue.containsMatchIn(q) && round?.value != q && !pair) return none

        val local = entries.filter { it.inSession }
        if (pair) {
            // 两个对象分别解析。找不到其中一个时，不用另一个对象的近似结果补位。
            val (left, right) = separator.split(q, limit = 2)
            if (hasNewPicture) {
                val leftIsNew = newPicture.containsMatchIn(left)
                val rightIsNew = newPicture.containsMatchIn(right)
                if (leftIsNew != rightIsNew) {
                    val older = if (leftIsNew) right else left
                    return select(older, entries, local, recalledRounds, nameOnly = false, comparison = true)
                }
            }
            val first = select(left, entries, local, emptySet(), namedOnly, comparison = true)
            val sharedRound = round?.takeIf {
                it.range.last < left.length && roundNumber.find(right) == null &&
                    position.containsMatchIn(left) && position.containsMatchIn(right)
            }
            val rightQuery = if (sharedRound != null) sharedRound.value + " " + right else right
            val second = select(rightQuery, entries, local, emptySet(), namedOnly, comparison = true)
            if (first.ambiguous || second.ambiguous) return unclear
            if (first.keys.isEmpty() || second.keys.isEmpty()) return none
            val keys = (first.keys + second.keys).distinct()
            return if (keys.size < 2) unclear else Result(keys.take(limit))
        }
        group.find(q)?.let { match ->
            val direction = match.groupValues[1].ifEmpty { match.groupValues[3] }
            val count = number(match.groupValues[2].ifEmpty { match.groupValues[4] })
            val pool = if (round == null) local else local.filter { it.round == round.number() }
            if (count !in 2..pool.size) return none
            val latest = direction !in setOf("前", "最早", "first")
            return Result((if (latest) pool.takeLast(count) else pool.take(count)).take(limit).map { it.key })
        }
        return select(q, entries, local, recalledRounds, namedOnly, comparison = false)
    }

    private fun select(
        q: String, entries: List<Entry>, local: List<Entry>, recalledRounds: Set<Int>, nameOnly: Boolean, comparison: Boolean,
    ): Result {
        val round = roundNumber.find(q)?.number()
        if (round == 0) return none
        val pool = if (round == null) local else local.filter { it.round == round }
        val fromEnd = reversePosition.find(q)?.number()
        val order = position.find(q)?.number() ?: if (comparison && !nameOnly) bareOrdinal.find(q)?.number() else null
        when {
            fromEnd != null -> return single(pool.getOrNull(pool.size - fromEnd))
            order != null -> {
                if (order < 1) return none
                if (round == null) return single(pool.singleOrNull { it.ordinal == order })
                // 老数据的附件序号均为零，此时按同一轮内的出现顺序定位。
                if (pool.any { it.attachmentIndex != 0 }) return single(pool.singleOrNull { it.attachmentIndex == order - 1 })
                return single(pool.getOrNull(order - 1))
            }
            "上上张" in q -> return single(pool.getOrNull(pool.size - 2))
            latest.containsMatchIn(q) -> return single(pool.lastOrNull())
            first.containsMatchIn(q) -> return single(pool.firstOrNull())
            round != null && pool.size <= 1 -> return single(pool.singleOrNull())
        }

        val queryTerms = terms(roundNumber.replace(q, " "))
        if (queryTerms.isNotEmpty()) {
            var top = 0
            var best: Entry? = null
            var tied = false
            for (entry in if (round == null) entries else pool) {
                val value = score(q, queryTerms, entry, nameOnly, top)
                if (value > top) {
                    top = value
                    best = entry
                    tied = false
                } else if (value == top && value > 0) {
                    tied = true
                }
            }
            if (tied) return unclear
            if (best != null || round == null) return single(best)
        }
        if (comparison || (round == null && !imageCue.containsMatchIn(q))) return none
        val recalled = if (round == null) pool.filter { it.round in recalledRounds } else emptyList()
        val candidates = recalled.ifEmpty { pool }
        return if (candidates.size > 1) unclear else single(candidates.singleOrNull())
    }

    private fun single(entry: Entry?) = if (entry == null) none else Result(listOf(entry.key))

    private fun score(q: String, queryTerms: Set<String>, entry: Entry, nameOnly: Boolean, top: Int): Int {
        val file = normalize(entry.fileName.takeLast(256), 256).substringAfterLast('/').substringAfterLast('\\')
        if ('.' in file && file.length > 4 && q.includes(file)) return 1_000
        val caption = normalize(entry.caption, 512)
        var exact = 0
        fun label(value: String) {
            val candidate = value.trim().trimEnd('。', '.', '!', '！')
            if (candidate.length !in 2..64 || !q.includes(candidate)) return
            val labelTerms = terms(candidate)
            // “还记得某人说过什么吗”可能纯属剧情。没有视觉指代时，只接受对名称本身的追问。
            if (labelTerms.isEmpty() || (nameOnly && !labelTerms.containsAll(queryTerms))) return
            exact = maxOf(exact, 500 + candidate.length)
        }
        for (alias in entry.aliases.take(16)) label(normalize(alias, 96))
        name.findAll(caption).take(4).forEach { label(titleSuffix.replace(it.groupValues[1], "")) }
        quotes.findAll(caption).take(4).forEach { label(it.groupValues[1]) }
        label(caption)
        if (exact != 0) return exact
        if (nameOnly || top >= 500) return 0
        val stem = file.substringBeforeLast('.')
        if (stem.length in 2..64 && stem.any { it.isLetter() } && q.includes(stem) && terms(stem).isNotEmpty()) return 400 + stem.length
        if (top >= 400) return 0

        val text = visual(buildString {
            append(caption)
            append(' ').append(normalize(entry.description, 1_536))
            for (tag in entry.tags.take(24)) append(' ').append(normalize(tag, 64))
        })
        val searchable = if (hairColor.containsMatchIn(text)) text + " " + hairColor.replace(text, "$1发") else text
        var matches = 0
        var code = false
        for (term in queryTerms) {
            if (searchable.includes(term)) {
                matches++
                if (term.length >= 3 && term.any { it.isDigit() }) code = true
            }
        }
        if (code) return 200 + matches
        if (matches == 0 || matches * 2 < queryTerms.size) return 0
        if (matches == 1 && (queryTerms.size > 1 || !entry.inSession)) return 0
        return matches
    }

    // 中文用相邻双字，英文和 OCR 编号按完整词匹配。只展开有界查询，不为历史正文创建词表。
    private fun terms(text: String): Set<String> {
        val result = linkedSetOf<String>()
        val cleaned = generic.replace(visual(text), " ")
        for (word in words.findAll(cleaned)) {
            val token = word.value
            if (token.first() >= '\u3400') {
                for (i in 0 until token.lastIndex) {
                    result.add(token.substring(i, i + 2))
                    if (result.size >= 48) return result
                }
            } else if (token.length in 3..64 && token !in stopWords) {
                result.add(token)
            }
            if (result.size >= 48) break
        }
        return result
    }

    private fun visual(text: String): String {
        if ('色' !in text && '发' !in text && '裙' !in text && "衣服" !in text) return text
        val normalized = color.replace(text, "$1").replace("头发", "发").replace("衣服", "衣")
        return hair.replace(skirt.replace(normalized, "裙"), "$2$1发")
    }

    private fun String.includes(term: String): Boolean {
        var index = indexOf(term)
        while (index >= 0) {
            if ((!term.first().latin() || getOrNull(index - 1)?.latin() != true) &&
                (!term.last().latin() || getOrNull(index + term.length)?.latin() != true)
            ) return true
            index = indexOf(term, index + 1)
        }
        return false
    }

    private fun Char.latin() = this in 'a'..'z' || this in '0'..'9'
    private fun normalize(text: String, limit: Int): String {
        val bounded = if (text.length <= limit) text else text.take(limit / 2) + " " + text.takeLast(limit / 2)
        return Normalizer.normalize(bounded, Normalizer.Form.NFKC).lowercase().trim()
    }

    private fun MatchResult.number() = number(groupValues.drop(1).first { it.isNotEmpty() })
    internal fun number(text: String): Int {
        text.takeWhile { it.isDigit() }.toIntOrNull()?.let { return it }
        if (text in englishNumbers) return englishNumbers.indexOf(text)
        if (text in englishOrdinals) return englishOrdinals.indexOf(text)
        var total = 0
        var digit = 0
        for (ch in text.replace('两', '二').replace('〇', '零')) {
            val unit = when (ch) {
                '十' -> 10
                '百' -> 100
                '千' -> 1_000
                else -> 0
            }
            if (unit != 0) {
                total += maxOf(1, digit) * unit
                digit = 0
            } else {
                digit = "零一二三四五六七八九".indexOf(ch)
            }
        }
        return total + digit
    }
}
