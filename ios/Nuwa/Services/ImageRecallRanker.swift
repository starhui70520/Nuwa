import Foundation

/// Runs exclusively over authorized occurrences. Positions refer to the current visible branch.
/// This is deliberately independent of provider calls, attachment paths and billing.
enum ImageRecallRanker {
    struct Entry {
        let key: Int
        let round: Int
        let ordinal: Int
        let slot: Int
        let caption: String
        let fileName: String
        var description = ""
        var aliases: [String] = []
        var local = true
    }

    struct Result: Equatable {
        var keys: [Int] = []
        var ambiguous = false
    }

    // Shared with document recall so full-width digits and Chinese ordinals agree.
    struct Pattern {
        let regex: NSRegularExpression
        init(_ expression: String) {
            // Compile the static, bounded patterns once. ICU works on iOS 15.
            regex = try! NSRegularExpression(pattern: expression, options: [.caseInsensitive])
        }
        func has(_ text: String) -> Bool {
            regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
        }
        func matches(_ text: String) -> [[String]] {
            regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { match in
                (0..<match.numberOfRanges).map { index in
                    Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
                }
            }
        }
        func replacing(_ text: String, _ replacement: String = " ") -> String {
            regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: replacement)
        }
        func number(in text: String) -> Int? {
            guard let value = matches(text).first?.dropFirst().first(where: { !$0.isEmpty }) else { return nil }
            return ImageRecallRanker.number(value)
        }
    }

    private static let imageCue = Pattern(##"图片|图像|照片|相片|截图|插图|原图|画面|场景|图[里上中]|(?:[这那上前]|最早|最近|最初|最新|最后|刚才|刚刚)一?[张幅]|(?:张|幅|个|的|哪些|几|全部|所有|发过|发来|看过|对比|比较)图|第\s*\##(numberPattern)\s*[张幅]|\b\##(photoPattern)\b|\.(?:jpe?g|webp|png|gif|heic)\b"##)
    private static let inventory = Pattern(##"(?:哪些|全部|所有|一共几张)(?:图|照片|相片|截图)|\ball (?:the )?\##(photoPattern)\b"##)
    private static let appearance = Pattern(##"\##(featurePattern).{0,16}(?:什么|怎么|哪种|几[个种]|[?吗])|(?:什么颜色|哪种颜色).{0,12}\##(featurePattern)|(?:之前|以前|先前|刚才|上次|记得|那个|那位).{0,24}(?:穿[着了]?[^，。]{0,6}[衫衣裙裤袍]|[银白黑棕金红紫蓝粉长短]发)|\b(?:what|which) (?:colou?r|hairstyle|clothes|outfit)\b|\bwhat .{0,32}(?:wearing|look like)\b"##)
    private static let memoryCue = Pattern(##"记得|记不记得|回忆|记忆里|(?:之前|以前|上次|先前|刚才).{0,8}(?:发|传|给|看)|\b(?:remember|recall|sent|uploaded)\b"##)
    private static let noRecall = Pattern(##"(?:生成|画|绘制|制作)(?:一张|一幅|一个)?(?:新)?(?:图|照片)|\b(?:generate|draw|create) (?:an? |new ){0,2}\##(photoPattern)\b|(?:请|只|仅)(?:只|仅|需|用|要|直接){0,3}(?:回复?|回答|说)\s*["“]?收到|\b(?:only|just) (?:say|reply) ["']?received\b"##)
    private static let roundNumber = Pattern(##"第\s*(\##(numberPattern))\s*(?:轮|回合)|\b(?:round|turn)\s*#?\s*(\d{1,9})\b|\b(\##(ordinalPattern))\s+(?:round|turn)\b"##)
    private static let position = Pattern(##"第\s*(\##(numberPattern))\s*(?:张|幅|个图)|\b(\##(ordinalPattern))\s+\##(photoPattern)\b|\b\##(photoPattern)\s*#?\s*(\d{1,9})\b"##)
    private static let reversePosition = Pattern(##"倒数第\s*(\##(numberPattern))\s*[张幅]|\b(\##(ordinalPattern))[ -](?:to[ -])?last\s+\##(photoPattern)\b"##)
    private static let bareOrdinal = Pattern(##"\b(\##(ordinalPattern))\b(?!\s+(?:round|turn))"##)
    private static let latest = Pattern(##"上一?[张幅]|前一[张幅]|(?:最近|最新|最后|刚才|刚刚)(?:发(?:来|过)?|上传)?的?(?:(?:那|一)?[张幅]|图|照片|相片|截图)|最后一[张幅]|\b(?:last|previous|latest|most recent)\s+\##(photoPattern)\b"##)
    private static let first = Pattern(##"(?:最早|最初|最开始)(?:发过?)?的?(?:(?:那|一)?[张幅]|图|照片|相片|截图)"##)
    private static let group = Pattern(##"(最近|最后|最新|刚才|前|最早|这|那|上)\s*([两二三四五六七八九2-9])\s*[张幅]|\b(last|first|previous|latest|most recent)\s+(two|three|four|five|[2-9])\s+\##(photoPattern)\b"##)
    private static let compare = Pattern(##"对比|比较|区别|不同|差别|分别|异同|\b(?:compare|contrast|differences?|versus|vs)\b"##)
    private static let separator = Pattern(##"和|跟|与|、|以及|\b(?:and|with|against|versus|vs)\b"##)
    private static let name = Pattern(##"(?:命名为?|名叫|名为|叫做?|取名为?|记作|称为|名字是|这(?:张图[片]?|张照片)?是|\b(?:named|called|titled|labelled|labeled)\s+|\bcall (?:this|it)(?: \##(photoPattern))?\s+)\s*[:：]?\s*["'“‘「『《【]?([^"'”’」』》】,，。.!！?？:：;；\n]{1,64})"##)
    private static let quotes = Pattern(##"["“‘「『《【]([^"”’」』》】\n]{1,64})["”’」』》】]"##)
    private static let titleSuffix = Pattern(##"的(?:立绘|头像|设定图?|参考图|照片|人物卡|形象|原画|人设图?)$"##)
    private static let generic = Pattern(##"收到|好的|明白|知道|谢谢|回复|回答|告诉|之前|以前|前面|刚才|刚刚|先前|记得|记不记得|记住|回忆|记忆|曾经|发给|发过|发来|发送|上传|传过|图片|图像|照片|相片|截图|原图|画面|图|内容|文字|数字|号码|编号|写着|写|显示|描述|识别|读出|说说|叫做|叫|名字|对比|比较|分别|区别|不同|差别|[一二三四五六七八九十两0-9]{1,2}位(?:数字|数|码)?|一下|什么|怎么|哪些|多少|哪个|上面|里面|上边|留着|身穿|穿着|[请只仅你我要再帮给的是了啊呢吗呀吧都在有和那这张幅中里它个把下看哪还回]"##)
    private static let words = Pattern(##"[\u3400-\u9fff]+|[a-z0-9]+"##)
    private static let color = Pattern(##"([白黑金银灰棕褐红橙黄绿青蓝紫粉])色的?"##)
    private static let hair = Pattern(##"([长短])([白黑金银灰棕褐红橙黄绿青蓝紫粉])发"##)
    private static let hairColor = Pattern(##"([白黑金银灰棕褐红橙黄绿青蓝紫粉])[长短]发"##)
    private static let skirt = Pattern(##"(?:连衣|长|短)?裙子?"##)
    private static let orderedNames = Pattern(##"(?:分别|依次|按顺序)(?:命名为?|名为|名叫|叫做?|是|取名为?)\s*[:：]?\s*|\b(?:named|called|labelled|labeled) in order\s*[:：]?\s*"##)
    private static let nameSeparator = Pattern(##"\s*(?:、|,|，|和|与|及|以及|\band\b)\s*"##)
    private static let orderedSlots = Pattern(##"第\s*(\##(numberPattern))\s*[张幅](?:图片|图|照片)?(?:叫做?|是|名为|命名为?)\s*["“「『《【]?([^"”」』》】,，、。\n；;]{1,64})"##)
    private static let refuseHistory = Pattern(##"(?:不要|别|无需|不用|请勿|禁止|不需要)(?:再)?(?:查看|看|回看|调取|检索|引用|使用|读取|回忆|回顾|找|附带|附上|加载|发送|上传|传送|带上|调用|访问|查阅).{0,16}(?:图|照片|相片)|\b(?:do not|don't|never) (?:use|refer to|include|look at|retrieve|send|upload|attach|load|view) .{0,24}\##(photoPattern)\b"##)
    private static let previousMention = Pattern(##"之前|以前|先前|上次|刚才|老图|旧图|那张|和.{1,15}(?:图|照)|\b(?:prior|previous|earlier|old|before)\b"##)
    private static let newPicture = Pattern(##"现在发|新发|刚上传|这次发|最新上传|这张|这幅|新图|当前图片|\b(?:this|current|new|just uploaded) \##(photoPattern)\b"##)
    private static let numberPattern = ##"(?:[0-9]{1,9}|[零〇一二两三四五六七八九十百千]{1,8})"##
    private static let ordinalPattern = ##"(?:first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|\d{1,9}(?:st|nd|rd|th))"##
    private static let photoPattern = ##"(?:image|photo|picture|pic|screenshot|photograph)s?"##
    private static let featurePattern = ##"(?:耳饰|耳环|头饰|发饰|头发|发色|发型|瞳色|眼睛|眼镜|衣服|衣着|穿着|服装|裙子|配饰|外貌|长相|长什么样)"##
    private static let stopWords = Set("the this that these those image images photo photos picture pictures pic pics screenshot screenshots photograph photographs please just only reply answer received thanks remember recall earlier before previously sent uploaded again showed can could would will you your our mine what where which who how tell read describe show from with for and are was were does did have has had there its about text number numbers code digit digits written compare difference differences between named called wearing his her their one look find".split(separator: " ").map(String.init))

    private static let none = Result()
    private static let unclear = Result(ambiguous: true)
    private static let quantities = ["zero", "one", "two", "three", "four", "five"]
    private static let ordinals = ["zero", "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth"]

    private static func number(_ text: String) -> Int {
        if let n = Int(text.prefix(while: { $0.isNumber })) { return n }
        if let n = quantities.firstIndex(of: text) ?? ordinals.firstIndex(of: text) { return n }
        let digits = Array("零一二三四五六七八九")
        var total = 0, digit = 0
        for ch in text {
            if let unit = ["十": 10, "百": 100, "千": 1_000][String(ch)] {
                total += max(1, digit) * unit
                digit = 0
            } else {
                digit = ch == "两" ? 2 : digits.firstIndex(of: ch) ?? 0
            }
        }
        return total + digit
    }

    static func labelsForBatch(_ text: String, count: Int) -> [String] {
        guard (2...32).contains(count), !text.isEmpty else { return [] }
        let bounded = String(text.prefix(1_536))
        var labels: [String] = []
        if let marker = orderedNames.matches(bounded).first?.first, let end = bounded.range(of: marker)?.upperBound {
            let list = String(bounded[end...].prefix { $0 != "。" && !$0.isNewline })
            labels = quotes.matches(list).map { $0[1] }
            if labels.isEmpty {
                let nameList = list.components(separatedBy: "，请")[0].components(separatedBy: ", please")[0]
                labels = nameSeparator.replacing(nameList, "\n").components(separatedBy: "\n")
            }
        } else {
            let pairs = orderedSlots.matches(bounded).map { (number($0[1]), $0[2]) }.sorted { $0.0 < $1.0 }
            guard pairs.map({ $0.0 }) == Array(1...count) else { return [] }
            labels = pairs.map { $0.1 }
        }
        labels = labels.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard labels.count == count, Set(labels).count == count,
              labels.allSatisfy({ (1...64).contains($0.count) }) else { return [] }
        return labels
    }

    static func declinesHistoryImages(_ text: String) -> Bool { refuseHistory.has(normalize(text)) }
    static func requestsInventory(_ text: String) -> Bool { inventory.has(normalize(text)) }

    static func refersToHistory(_ text: String) -> Bool {
        let q = normalize(text)
        return [memoryCue, compare, latest, first, position, roundNumber, inventory, previousMention].contains { $0.has(q) }
    }

    static func hasImageCue(_ text: String) -> Bool {
        let q = normalize(text)
        return !noRecall.has(q) && !refuseHistory.has(q) && (imageCue.has(q) || appearance.has(q))
    }

    /// Cheap gate for source-session I/O. Numeric positions and round references
    /// are resolved within the current chat. Shared pictures require a name or a
    /// descriptive cue and are never loaded just to answer an unrelated prompt.
    static func mayNeedSharedSources(_ query: String, hasNewPicture: Bool) -> Bool {
        let q = normalize(query)
        guard !q.isEmpty, !noRecall.has(q), !refuseHistory.has(q),
              !hasNewPicture || refersToHistory(q) else { return false }
        if compare.has(q) && separator.has(q) { return true }
        if roundNumber.has(q) || position.has(q) || reversePosition.has(q) || group.has(q)
            || latest.has(q) || first.has(q) { return false }
        return imageCue.has(q) || appearance.has(q) || memoryCue.has(q)
    }

    static func rank(_ query: String, entries: [Entry], recalledRounds: Set<Int> = [],
                     limit: Int = 3, hasNewPicture: Bool = false) -> Result {
        guard limit > 0, !entries.isEmpty else { return none }
        let q = normalize(query)
        guard !q.isEmpty, !noRecall.has(q), !refuseHistory.has(q) else { return none }
        if inventory.has(q), terms(inventory.replacing(q)).isEmpty { return none }
        let round = roundNumber.matches(q).first?.first
        if roundNumber.number(in: q) == 0 { return none }
        let comparing = compare.has(q) || position.matches(q).count >= 2
        let pair = comparing && separator.has(q)
        let namesOnly = !imageCue.has(q) && !appearance.has(q)
        if namesOnly, round != nil, round != q { return none }
        if namesOnly, !memoryCue.has(q), round != q, !pair { return none }

        let local = entries.filter(\.local)
        if pair, let split = separator.matches(q).first?.first, let boundary = q.range(of: split) {
            let left = String(q[..<boundary.lowerBound])
            var right = String(q[boundary.upperBound...])
            if hasNewPicture, newPicture.has(left) != newPicture.has(right) {
                return select(newPicture.has(left) ? right : left, entries, local, recalledRounds, false, true)
            }
            if let round, left.contains(round), !roundNumber.has(right), position.has(left), position.has(right) {
                right = round + " " + right
            }
            let a = select(left, entries, local, [], namesOnly, true)
            let b = select(right, entries, local, [], namesOnly, true)
            if a.ambiguous || b.ambiguous { return unclear }
            guard let x = a.keys.first, let y = b.keys.first else { return none }
            return x == y ? unclear : Result(keys: Array([x, y].prefix(limit)))
        }
        if let match = group.matches(q).first {
            let direction = match[1].isEmpty ? match[3] : match[1]
            let count = number(match[2].isEmpty ? match[4] : match[2])
            let n = roundNumber.number(in: q)
            let pool = local.filter { n == nil || $0.round == n }
            guard count >= 2, count <= pool.count else { return none }
            let slice = ["前", "最早", "first"].contains(direction) ? pool.prefix(count) : pool.suffix(count)
            return Result(keys: slice.prefix(limit).map(\.key))
        }
        return select(q, entries, local, recalledRounds, namesOnly, false)
    }

    private static func select(_ q: String, _ entries: [Entry], _ local: [Entry], _ recalled: Set<Int>,
                               _ namesOnly: Bool, _ comparing: Bool) -> Result {
        func one(_ entry: Entry?) -> Result { entry.map { Result(keys: [$0.key]) } ?? none }
        let n = roundNumber.number(in: q)
        if n == 0 { return none }
        let pool = local.filter { n == nil || $0.round == n }
        if let index = reversePosition.number(in: q) {
            return index > 0 && index <= pool.count ? one(pool[pool.count - index]) : none
        }
        if let index = position.number(in: q) ?? (comparing && !namesOnly ? bareOrdinal.number(in: q) : nil) {
            guard index > 0 else { return none }
            let matches = pool.filter { n == nil ? $0.ordinal == index : $0.slot == index - 1 }
            return matches.count == 1 ? one(matches.first) : none
        }
        if q.contains("上上张") { return one(pool.dropLast().last) }
        if latest.has(q) { return one(pool.last) }
        if first.has(q) { return one(pool.first) }
        if n != nil, pool.count <= 1 { return one(pool.first) }
        let queryTerms = terms(roundNumber.replacing(q))
        if !queryTerms.isEmpty {
            var top = 0
            var best: Entry?
            var tied = false
            for item in (n == nil ? entries : pool) {
                let value = score(q, queryTerms, item, namesOnly, top)
                if value > top { top = value; best = item; tied = false }
                else if value == top, value > 0 { tied = true }
            }
            if tied { return unclear }
            if best != nil || n == nil { return one(best) }
        }
        if comparing || (n == nil && !imageCue.has(q)) { return none }
        let recalledEntries = n == nil ? pool.filter { recalled.contains($0.round) } : []
        let options = recalledEntries.isEmpty ? pool : recalledEntries
        return options.count > 1 ? unclear : one(options.first)
    }

    private static func score(_ q: String, _ query: Set<String>, _ item: Entry, _ namesOnly: Bool, _ top: Int) -> Int {
        let file = (normalize(String(item.fileName.suffix(256)), 256) as NSString).lastPathComponent
        if file.contains("."), file.count > 4, includes(q, file) { return 1_000 }
        let caption = normalize(item.caption, 512)
        var labels = item.aliases.prefix(16).map { normalize($0, 96) }
        labels += name.matches(caption).prefix(4).map { titleSuffix.replacing($0[1], "") }
        labels += quotes.matches(caption).prefix(4).map { $0[1] }
        labels.append(caption)
        var exact = 0
        for value in labels {
            let label = value.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "。.!！")))
            guard (2...64).contains(label.count), includes(q, label) else { continue }
            let labelTerms = terms(label)
            if !labelTerms.isEmpty, !namesOnly || query.isSubset(of: labelTerms) { exact = max(exact, 500 + label.count) }
        }
        if exact > 0 { return exact }
        if namesOnly || top >= 500 { return 0 }
        let stem = (file as NSString).deletingPathExtension
        if (2...64).contains(stem.count), stem.contains(where: \.isLetter), includes(q, stem), !terms(stem).isEmpty {
            return 400 + stem.count
        }
        guard top < 400 else { return 0 }
        var searchable = visual(caption + " " + normalize(item.description))
        if hairColor.has(searchable) { searchable += " " + hairColor.replacing(searchable, "$1发") }
        let matches = query.filter { includes(searchable, $0) }
        if matches.contains(where: { $0.count >= 3 && $0.contains(where: \.isNumber) }) { return 200 + matches.count }
        guard !matches.isEmpty, matches.count * 2 >= query.count else { return 0 }
        if matches.count == 1 && (query.count > 1 || !item.local) { return 0 }
        return matches.count
    }

    private static func terms(_ text: String) -> Set<String> {
        var result = Set<String>()
        for match in words.matches(generic.replacing(visual(text))) {
            let word = match[0]
            if let start = word.unicodeScalars.first, start.value >= 0x3400 {
                for (a, b) in zip(word, word.dropFirst()) {
                    result.insert(String(a) + String(b))
                    if result.count >= 48 { return result }
                }
            } else if (3...64).contains(word.count), !stopWords.contains(word) {
                result.insert(word)
            }
            if result.count >= 48 { break }
        }
        return result
    }

    private static func visual(_ text: String) -> String {
        let normalized = color.replacing(text, "$1").replacingOccurrences(of: "头发", with: "发")
            .replacingOccurrences(of: "衣服", with: "衣")
        return hair.replacing(skirt.replacing(normalized, "裙"), "$2$1发")
    }

    private static func includes(_ text: String, _ term: String) -> Bool {
        func latin(_ ch: Character?) -> Bool {
            guard let ch, ch.isASCII else { return false }
            return ch.isNumber || ch.isLetter
        }
        guard !term.isEmpty else { return false }
        var cursor = text.startIndex
        while cursor < text.endIndex, let match = text.range(of: term, range: cursor..<text.endIndex) {
            let left = match.lowerBound == text.startIndex ? nil : text[text.index(before: match.lowerBound)]
            let right = match.upperBound == text.endIndex ? nil : text[match.upperBound]
            if (!latin(term.first) || !latin(left)) && (!latin(term.last) || !latin(right)) { return true }
            cursor = text.index(after: match.lowerBound)
        }
        return false
    }

    private static func normalize(_ text: String, _ limit: Int = 1_536) -> String {
        let bounded = text.utf8.count > limit && text.count > limit
            ? String(text.prefix(limit / 2)) + " " + String(text.suffix(limit / 2)) : text
        return bounded.precomposedStringWithCompatibilityMapping.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
