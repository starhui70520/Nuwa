/// 模块职责：实现跨标准角色卡编解码器（SillyTavern / Chub / Character Card Spec V1 / V2 / V3），支持 O(1) 额外内存开销的 PNG 文本块扫描（`tEXt` / `zTXt` / `iTXt`，跳过 `IDAT` 像素块）、`.charx`（ZIP V3）解包、内嵌世界书（`character_book`）提取及 AI 视觉识图回退提示词与结果解析。
/// 调用链与依赖：由 `CharacterCardSource` 与 `CharacterCreationService.extractCharacterCardFromImage` 调用，输出 `ImportedCharacterDraft` 及 `WorldbookEntry` 数组供 `CharacterCardImporter` 与 `CharacterStudioStore` 入库。
/// 核心约束与不变量：PNG 块扫描严禁解码图像位图，且单个元数据块解压后严格限制 ≤4 MiB（`maxMetadataChunkBytes`）以防 Zip Bomb；同一 PNG 同时存在 `ccv3` 与 `chara` 块时优先采纳 V3；Apple `COMPRESSION_ZLIB` 仅接受原始 Deflate 流（RFC 1951），解压 PNG `zTXt`/`iTXt`（RFC 1950）前必须校验并剥离 2 字节（含 `FDICT` 时 6 字节）zlib 头部。

import Compression
import Foundation

/// Industry-standard Character Card codec (SillyTavern / Chub / Character Card Spec V1 / V2 / V3) on iOS:
/// 1. O(1)-RAM PNG chunk scanner (`tEXt` / `iTXt` / `zTXt`), skipping `IDAT` pixel payloads without bitmap decode,
///    preferring `ccv3` over `chara`, strictly bounded at 4 MB decompressed metadata.
/// 2. `.charx` (ZIP V3) extractor (`card.json` + embedded portrait icon).
/// 3. SillyTavern V1 / V2 / V3 JSON parser (`extensions.depth_prompt`, `alternate_greetings`, `character_book`).
/// 4. AI Vision fallback JSON parser & deterministic extraction prompts.
enum CharacterCardImageCodec {
    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    static let maxMetadataChunkBytes = 4 * 1024 * 1024
    static let maxJsonCardBytes = 4 * 1024 * 1024
    static let maxCharxAvatarBytes = 8 * 1024 * 1024

    private static let metaSkipTags: Set<String> = [
        "sfw", "nsfw", "chub", "tavern", "sillytavern", "v1", "v2", "v3", "ccv2", "ccv3",
        "card", "character", "rp", "roleplay", "female", "male", "oc", "original",
        "中文", "汉化", "原创", "示例", "角色卡", "酒馆", "纯爱", "剧情", "日常", "现代", "古风",
        "科幻", "奇幻", "玄幻", "恋爱", "乙女", "女性向", "男性向", "全年龄", "清水", "english", "chinese",
    ]

    /// 校验字节流前 8 字节是否为合法 PNG 文件魔数签名。
    static func isPngBytes(_ data: Data) -> Bool {
        guard data.count >= pngSignature.count else { return false }
        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
            for i in 0..<pngSignature.count where base[i] != pngSignature[i] {
                return false
            }
            return true
        }
    }

    /// 校验字节流前 4 字节是否为合法本地文件头或空归档 EOCD 的 PKZIP 魔数签名。
    static func isZipBytes(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        return data[data.startIndex] == 0x50
            && data[data.index(data.startIndex, offsetBy: 1)] == 0x4B
            && (data[data.index(data.startIndex, offsetBy: 2)] == 0x03 || data[data.index(data.startIndex, offsetBy: 2)] == 0x05)
    }

    /// Scans PNG chunks in O(1) extra RAM by skipping pixel `IDAT` blocks without decoding images.
    /// Returns `(decodedJson, isCcv3)` preferring `ccv3` over `chara`.
    static func extractPngCardJson(from data: Data) -> (json: String, isCcv3: Bool)? {
        guard isPngBytes(data) else { return nil }
        var ccv3Json: String?
        var charaJson: String?

        data.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let count = rawBuf.count
            var offset = 8

            while offset + 8 <= count {
                let length = (Int(ptr[offset]) << 24)
                    | (Int(ptr[offset + 1]) << 16)
                    | (Int(ptr[offset + 2]) << 8)
                    | Int(ptr[offset + 3])
                if length < 0 { break }

                let t0 = ptr[offset + 4]
                let t1 = ptr[offset + 5]
                let t2 = ptr[offset + 6]
                let t3 = ptr[offset + 7]

                let dataStart = offset + 8
                let nextOffset = dataStart + length + 4
                if nextOffset > count { break }

                let isText = t0 == 0x74 && t1 == 0x45 && t2 == 0x58 && t3 == 0x74 // tEXt
                let isITxt = t0 == 0x69 && t1 == 0x54 && t2 == 0x58 && t3 == 0x74 // iTXt
                let isZTxt = t0 == 0x7A && t1 == 0x54 && t2 == 0x58 && t3 == 0x74 // zTXt
                let isIend = t0 == 0x49 && t1 == 0x45 && t2 == 0x4E && t3 == 0x44 // IEND

                if (isText || isITxt || isZTxt) && length >= 6 && length <= maxMetadataChunkBytes {
                    let payload = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: ptr + dataStart), count: length, deallocator: .none)
                    let extracted: (String, String)?
                    if isText {
                        extracted = parsePngTextChunk(payload)
                    } else if isZTxt {
                        extracted = parsePngZTxtChunk(payload)
                    } else {
                        extracted = parsePngITxtChunk(payload)
                    }
                    if let (kw, decoded) = extracted {
                        if kw == "ccv3", ccv3Json == nil {
                            ccv3Json = decoded
                        } else if kw == "chara", charaJson == nil {
                            charaJson = decoded
                        }
                    }
                }

                offset = nextOffset
                if isIend { break }
            }
        }

        if let v3 = ccv3Json, !v3.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (v3, true)
        }
        if let v2 = charaJson, !v2.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (v2, false)
        }
        return nil
    }

    /// 从完整 PNG 字节流中直接提取角色卡草稿并将原始 PNG 字节保留为待归一化头像源。
    static func parsePngCardBytes(_ pngData: Data) -> ImportedCharacterDraft? {
        guard isPngBytes(pngData),
              let (rawJson, isCcv3) = extractPngCardJson(from: pngData),
              var draft = parseCharacterCardJson(rawJson, fromPng: true, fromCcv3Chunk: isCcv3)
        else { return nil }
        draft.avatarImageBytes = pngData
        draft.avatarExt = "png"
        return draft
    }

    /// Parses `.charx` (ZIP-packaged Character Card V3): reads `card.json` + optional embedded portrait icon.
    static func parseCharxBytes(_ zipData: Data) -> ImportedCharacterDraft? {
        guard isZipBytes(zipData) else { return nil }
        let entries = readSimpleZipEntries(from: zipData)
        guard !entries.isEmpty else { return nil }

        var cardJson: String?
        var iconBytes: Data?
        var iconExt = "png"

        for entry in entries {
            let norm = entry.name.replacingOccurrences(of: "\\", with: "/")
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                .lowercased()
            if norm == "card.json", cardJson == nil {
                if let raw = extractZipEntry(entry, from: zipData, maxBytes: maxJsonCardBytes),
                   let str = String(data: raw, encoding: .utf8) {
                    cardJson = str
                }
            } else if iconBytes == nil && norm.hasPrefix("assets/") {
                let isPreferred = norm.contains("/icon/") || norm.contains("main.")
                let ext = (norm as NSString).pathExtension
                if isPreferred && ["png", "jpg", "jpeg", "webp"].contains(ext) {
                    if let img = extractZipEntry(entry, from: zipData, maxBytes: maxCharxAvatarBytes), !img.isEmpty {
                        iconBytes = img
                        iconExt = ext == "jpeg" ? "jpg" : ext
                    }
                }
            }
        }

        guard let raw = cardJson,
              var draft = parseCharacterCardJson(raw, fromPng: false, fromCcv3Chunk: true)
        else { return nil }
        draft.sourceKind = .charxV3
        draft.avatarImageBytes = iconBytes
        draft.avatarExt = iconExt
        return draft
    }

    /// 解析兼容 SillyTavern V1 / V2 / V3 及 Nuwa 原生格式的角色卡 JSON 字符串，拼装结构化人设段落、清洗 `{{char}}` / `{{original}}` 占位符并提取内嵌世界书。
    static func parseCharacterCardJson(
        _ rawJson: String,
        fromPng: Bool = false,
        fromCcv3Chunk: Bool = false
    ) -> ImportedCharacterDraft? {
        let cleaned = stripMarkdownCodeFence(rawJson)
        guard cleaned.hasPrefix("{"),
              let data = cleaned.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }

        let spec = (root["spec"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let dataObj = (root["data"] as? [String: Any]) ?? root

        let name = trimmedString(dataObj["name"]).nonEmptyOr(trimmedString(root["name"]))
        guard !name.isEmpty else { return nil }

        let description = trimmedString(dataObj["description"]).nonEmptyOr(trimmedString(root["description"]))
        let personality = trimmedString(dataObj["personality"]).nonEmptyOr(trimmedString(root["personality"]))
        let scenario = trimmedString(dataObj["scenario"]).nonEmptyOr(trimmedString(root["scenario"]))
        let firstMes = trimmedString(dataObj["first_mes"])
            .nonEmptyOr(trimmedString(dataObj["openingGreeting"]))
            .nonEmptyOr(trimmedString(root["first_mes"]))
        let mesExample = trimmedString(dataObj["mes_example"]).nonEmptyOr(trimmedString(root["mes_example"]))
        let systemPrompt = cleanTemplatePlaceholders(trimmedString(dataObj["system_prompt"]))
        let postHistory = cleanTemplatePlaceholders(trimmedString(dataObj["post_history_instructions"]))
        let creatorNotes = trimmedString(dataObj["creator_notes"])
        let nuwaPersona = trimmedString(dataObj["persona"])

        let depthPrompt: String = {
            guard let ext = dataObj["extensions"] as? [String: Any],
                  let dp = ext["depth_prompt"] as? [String: Any],
                  let p = dp["prompt"] as? String else { return "" }
            return cleanTemplatePlaceholders(p)
        }()

        let nickname = trimmedString(dataObj["nickname"])
        let explicitAliases = readStringList(dataObj["aliases"])
        let rawTags = readStringList(dataObj["tags"])
        let filteredTagAliases = rawTags.filter { tag in
            tag.count >= 2 && tag.count <= 12
                && tag.caseInsensitiveCompare(name) != .orderedSame
                && !metaSkipTags.contains(tag.lowercased())
                && !tag.contains(":") && !tag.contains("：")
        }.prefix(4)

        var aliases: [String] = []
        if !nickname.isEmpty && nickname.caseInsensitiveCompare(name) != .orderedSame {
            aliases.append(nickname)
        }
        aliases.append(contentsOf: explicitAliases)
        if aliases.isEmpty {
            aliases.append(contentsOf: filteredTagAliases)
        }
        aliases = deduplicated(aliases).prefix(6).map { $0 }

        let altGreetings = readStringList(dataObj["alternate_greetings"])

        var personaSections: [String] = []
        if !nuwaPersona.isEmpty && description.isEmpty {
            personaSections.append(nuwaPersona)
        } else {
            if !depthPrompt.isEmpty { personaSections.append("【核心人设锚点】\n\(depthPrompt)") }
            if !description.isEmpty { personaSections.append(description) }
            if !personality.isEmpty && !description.contains(personality) {
                personaSections.append("【性格特征】\n\(personality)")
            }
            if !scenario.isEmpty && !description.contains(scenario) {
                personaSections.append("【背景场景】\n\(scenario)")
            }
            if !systemPrompt.isEmpty { personaSections.append("【扮演与语言规范】\n\(systemPrompt)") }
            if !postHistory.isEmpty { personaSections.append("【对话节奏与边界】\n\(postHistory)") }
            if !mesExample.isEmpty && !description.contains(mesExample) {
                personaSections.append("【对话示例】\n\(mesExample)")
            }
        }

        let combinedPersona = personaSections
            .map { replaceCharPlaceholder($0, charName: name) }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let bookObj = dataObj["character_book"] as? [String: Any]
        let worldbookName = trimmedString(bookObj?["name"]).nonEmptyOr("\(name) · 角色世界书")
        let embeddedLore: [WorldbookEntry]
        if let rawEntries = bookObj?["entries"] {
            embeddedLore = parseEmbeddedCharacterBook(rawEntries, now: Int64(Date().timeIntervalSince1970 * 1000))
        } else {
            embeddedLore = []
        }

        let sourceKind: ImportedCharacterSourceKind
        if fromPng && (fromCcv3Chunk || spec == "chara_card_v3") {
            sourceKind = .pngCCV3
        } else if fromPng && (spec == "chara_card_v2" || root["data"] != nil) {
            sourceKind = .pngCharaV2
        } else if fromPng {
            sourceKind = .pngCharaV1
        } else {
            sourceKind = .jsonCard
        }

        return ImportedCharacterDraft(
            name: name,
            aliases: aliases,
            persona: combinedPersona,
            openingGreeting: replaceCharPlaceholder(firstMes, charName: name),
            alternateGreetings: altGreetings.map { replaceCharPlaceholder($0, charName: name) },
            embeddedWorldbook: embeddedLore,
            worldbookName: worldbookName,
            creatorNotes: creatorNotes,
            sourceKind: sourceKind
        )
    }

    /// 从大模型视觉识图输出文本中剥离代码围栏、定位最外层 JSON 对象并映射为 `.aiVision` 来源的角色卡草稿（遇到 `{"unreadable":true}` 返回 `nil`）。
    static func parseAiVisionCardJson(_ rawOutput: String) -> ImportedCharacterDraft? {
        let cleaned = stripMarkdownCodeFence(rawOutput)
        guard let first = cleaned.firstIndex(of: "{"),
              let last = cleaned.lastIndex(of: "}"),
              last > first
        else { return nil }
        let slice = String(cleaned[first...last])
        guard let data = slice.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }

        if (obj["unreadable"] as? Bool) == true { return nil }
        let name = trimmedString(obj["name"])
            .nonEmptyOr(trimmedString(obj["角色名"]))
            .nonEmptyOr(trimmedString(obj["角色名称"]))

        var aliases: [String] = []
        let rawAliases = obj["aliases"] ?? obj["别名"]
        if let arr = rawAliases as? [Any] {
            aliases = readStringList(arr)
        } else if let str = rawAliases as? String {
            aliases = str.components(separatedBy: CharacterSet(charactersIn: "、,，/｜| \n\t"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        aliases = deduplicated(aliases.filter { $0.caseInsensitiveCompare(name) != .orderedSame }).prefix(6).map { $0 }

        let personaMain = trimmedString(obj["persona"])
            .nonEmptyOr(trimmedString(obj["设定"]))
            .nonEmptyOr(trimmedString(obj["角色设定"]))
        let descFallback = [
            trimmedString(obj["description"]),
            trimmedString(obj["personality"]),
            trimmedString(obj["scenario"]),
        ].filter { !$0.isEmpty }.joined(separator: "\n\n")
        let persona = personaMain.nonEmptyOr(descFallback)

        let greeting = trimmedString(obj["openingGreeting"])
            .nonEmptyOr(trimmedString(obj["opening_greeting"]))
            .nonEmptyOr(trimmedString(obj["first_mes"]))
            .nonEmptyOr(trimmedString(obj["开场白"]))

        if name.isEmpty && persona.isEmpty { return nil }

        return ImportedCharacterDraft(
            name: name.nonEmptyOr("未命名角色"),
            aliases: aliases,
            persona: persona,
            openingGreeting: greeting,
            sourceKind: .aiVision
        )
    }

    /// 构造用于从人设长图/截图中无幻觉提取角色姓名、别名、完整设定与开场白的系统提示词与用户指令。
    static func buildVisionExtractionPrompts() -> (system: String, user: String) {
        let system = """
        你是一位专业的角色卡文字整理助手。用户上传了一张包含角色设定信息的图片（可能是人设表截图、小红书/微博分享图、文档截图或聊天记录）。
        请你准确识别图片中的全部文字与角色特征，整理成结构化 JSON：
        1. 忠实保留原图中的姓名、别名/称呼、身份背景、性格特征、说话语气/口癖、外貌特征、人际关系、禁忌/规则与开场白，不要擅自胡编不存在的剧情。
        2. 如果图片完全不包含任何角色设定文字（例如只是一张纯风景照或没有任何文字说明的纯图片），请返回 `{"unreadable":true}`。
        3. 严格只输出一个合法的 JSON 对象，不要输出 Markdown 代码块或任何多余解释，格式如下：
        {"name":"角色名称","aliases":["别名1","别名2"],"persona":"完整整理后的角色设定（可分段列出身份、性格、口癖、外貌、背景与规则）","openingGreeting":"如果图中有开场白/台词则填写，没有则留空字符串"}
        """
        let user = "请识别这张图片中的角色卡/人设信息，按要求只输出合法 JSON。"
        return (system, user)
    }

    // MARK: - Internal PNG Chunk Decoders

    private static func parsePngTextChunk(_ payload: Data) -> (String, String)? {
        guard let nul = payload.firstIndex(of: 0), nul > payload.startIndex, nul < payload.endIndex - 1 else {
            return nil
        }
        guard let kw = String(data: payload[payload.startIndex..<nul], encoding: .isoLatin1)?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              kw == "ccv3" || kw == "chara"
        else { return nil }
        guard let rawText = String(data: payload[payload.index(after: nul)..<payload.endIndex], encoding: .isoLatin1),
              let decoded = decodeMaybeBase64Json(rawText)
        else { return nil }
        return (kw, decoded)
    }

    private static func parsePngZTxtChunk(_ payload: Data) -> (String, String)? {
        guard let nul = payload.firstIndex(of: 0), nul > payload.startIndex,
              payload.distance(from: nul, to: payload.endIndex) > 2
        else { return nil }
        guard let kw = String(data: payload[payload.startIndex..<nul], encoding: .isoLatin1)?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              kw == "ccv3" || kw == "chara"
        else { return nil }
        let methodIdx = payload.index(after: nul)
        guard payload[methodIdx] == 0 else { return nil }
        let compStart = payload.index(after: methodIdx)
        guard let inflated = inflateZlibBounded(Data(payload[compStart..<payload.endIndex]), windowBits: 15, maxBytes: maxMetadataChunkBytes),
              let rawText = String(data: inflated, encoding: .utf8),
              let decoded = decodeMaybeBase64Json(rawText)
        else { return nil }
        return (kw, decoded)
    }

    private static func parsePngITxtChunk(_ payload: Data) -> (String, String)? {
        guard let nul1 = payload.firstIndex(of: 0), nul1 > payload.startIndex,
              payload.distance(from: nul1, to: payload.endIndex) > 3
        else { return nil }
        guard let kw = String(data: payload[payload.startIndex..<nul1], encoding: .isoLatin1)?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              kw == "ccv3" || kw == "chara"
        else { return nil }
        let compFlag = payload[payload.index(nul1, offsetBy: 1)]
        let compMethod = payload[payload.index(nul1, offsetBy: 2)]
        var pos = payload.index(nul1, offsetBy: 3)
        // Skip language tag (null-terminated)
        while pos < payload.endIndex && payload[pos] != 0 { pos = payload.index(after: pos) }
        guard pos < payload.endIndex else { return nil }
        pos = payload.index(after: pos)
        // Skip translated keyword (null-terminated)
        while pos < payload.endIndex && payload[pos] != 0 { pos = payload.index(after: pos) }
        guard pos < payload.endIndex else { return nil }
        pos = payload.index(after: pos)
        guard pos < payload.endIndex else { return nil }

        let rawText: String
        if compFlag == 1 {
            guard compMethod == 0,
                  let inflated = inflateZlibBounded(Data(payload[pos..<payload.endIndex]), windowBits: 15, maxBytes: maxMetadataChunkBytes),
                  let str = String(data: inflated, encoding: .utf8)
            else { return nil }
            rawText = str
        } else {
            guard let str = String(data: payload[pos..<payload.endIndex], encoding: .utf8) else { return nil }
            rawText = str
        }
        guard let decoded = decodeMaybeBase64Json(rawText) else { return nil }
        return (kw, decoded)
    }

    private static func decodeMaybeBase64Json(_ raw: String) -> String? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("\u{FEFF}") { trimmed.removeFirst() }
        if trimmed.isEmpty { return nil }
        if trimmed.hasPrefix("{") { return trimmed }
        var compact = trimmed.filter { !$0.isWhitespace }
        compact = compact.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = compact.count % 4
        if rem > 0 { compact += String(repeating: "=", count: 4 - rem) }
        guard let decoded = Data(base64Encoded: compact, options: .ignoreUnknownCharacters),
              var json = String(data: decoded, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        else { return nil }
        if json.hasPrefix("\u{FEFF}") { json.removeFirst() }
        return json.hasPrefix("{") ? json : nil
    }

    /// 使用 Apple `Compression` 框架执行严格限制最大输出字节数（`maxBytes`）的流式 zlib / raw-deflate 解压，防御恶意压缩炸弹撑爆内存。
    static func inflateZlibBounded(_ compressed: Data, windowBits: Int32, maxBytes: Int) -> Data? {
        guard !compressed.isEmpty, maxBytes > 0 else { return nil }
        // Apple Compression's `COMPRESSION_ZLIB` operates on raw deflate (RFC 1951).
        // For RFC 1950 zlib streams (`windowBits > 0`, used by PNG `zTXt`/`iTXt`), strip the 2-byte header (+ 4-byte FDICT if flagged).
        let rawPayload: Data
        if windowBits > 0 {
            guard compressed.count > 2 else { return nil }
            let cmf = compressed[compressed.startIndex]
            let flg = compressed[compressed.index(after: compressed.startIndex)]
            let cm = cmf & 0x0F
            let headerValid = cm == 8 && ((Int(cmf) * 256 + Int(flg)) % 31 == 0)
            guard headerValid else { return nil }
            let headerLen = (flg & 0x20) != 0 ? 6 : 2
            guard compressed.count > headerLen else { return nil }
            let start = compressed.index(compressed.startIndex, offsetBy: headerLen)
            rawPayload = Data(compressed[start..<compressed.endIndex])
        } else {
            rawPayload = compressed
        }

        let dummy = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { dummy.deallocate() }
        var stream = compression_stream(
            dst_ptr: dummy,
            dst_size: 0,
            src_ptr: UnsafePointer(dummy),
            src_size: 0,
            state: nil
        )
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            return nil
        }
        defer { compression_stream_destroy(&stream) }

        var output = Data()
        output.reserveCapacity(min(maxBytes, rawPayload.count * 4))
        let chunkSize = 8192
        let outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { outBuf.deallocate() }

        let ok: Bool = rawPayload.withUnsafeBytes { rawIn in
            guard let inBase = rawIn.bindMemory(to: UInt8.self).baseAddress else { return false }
            stream.src_ptr = inBase
            stream.src_size = rawPayload.count

            while true {
                stream.dst_ptr = outBuf
                stream.dst_size = chunkSize
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunkSize - stream.dst_size
                if produced > 0 {
                    let allowed = min(produced, maxBytes - output.count)
                    if allowed > 0 {
                        output.append(outBuf, count: allowed)
                    }
                }
                if status == COMPRESSION_STATUS_END || output.count >= maxBytes {
                    return true
                }
                if status != COMPRESSION_STATUS_OK {
                    return false
                }
                if produced == 0 && stream.src_size == 0 {
                    return !output.isEmpty
                }
            }
        }
        return ok && !output.isEmpty ? output : nil
    }

    // MARK: - Minimal Bounded ZIP Reader for `.charx`

    private struct SimpleZipEntry {
        let name: String
        let compressionMethod: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    private static func readSimpleZipEntries(from rawData: Data) -> [SimpleZipEntry] {
        let data = rawData.startIndex == 0 ? rawData : Data(rawData)
        let count = data.count
        guard count >= 22 else { return [] }
        // Locate End of Central Directory (PK\x05\x06) within last 65KB
        let searchMin = max(0, count - 65557)
        var eocdOffset = -1
        for i in stride(from: count - 22, through: searchMin, by: -1) {
            if data[i] == 0x50 && data[i + 1] == 0x4B && data[i + 2] == 0x05 && data[i + 3] == 0x06 {
                eocdOffset = i
                break
            }
        }
        guard eocdOffset >= 0 else { return [] }
        let cdCount = Int(readUInt16LE(data, at: eocdOffset + 10))
        let cdSize = Int(readUInt32LE(data, at: eocdOffset + 12))
        let cdOffset = Int(readUInt32LE(data, at: eocdOffset + 16))
        guard cdOffset >= 0, cdOffset + cdSize <= count else { return [] }

        var entries: [SimpleZipEntry] = []
        var pos = cdOffset
        for _ in 0..<min(cdCount, 4096) {
            guard pos + 46 <= count,
                  data[pos] == 0x50 && data[pos + 1] == 0x4B && data[pos + 2] == 0x01 && data[pos + 3] == 0x02
            else { break }
            let method = readUInt16LE(data, at: pos + 10)
            let compSize = Int(readUInt32LE(data, at: pos + 20))
            let uncompSize = Int(readUInt32LE(data, at: pos + 24))
            let nameLen = Int(readUInt16LE(data, at: pos + 28))
            let extraLen = Int(readUInt16LE(data, at: pos + 30))
            let commentLen = Int(readUInt16LE(data, at: pos + 32))
            let localOff = Int(readUInt32LE(data, at: pos + 42))
            let nameStart = pos + 46
            guard nameStart + nameLen <= count else { break }
            let name = String(data: data[nameStart..<(nameStart + nameLen)], encoding: .utf8) ?? ""
            if !name.hasSuffix("/") {
                entries.append(
                    SimpleZipEntry(
                        name: name,
                        compressionMethod: method,
                        compressedSize: compSize,
                        uncompressedSize: uncompSize,
                        localHeaderOffset: localOff
                    )
                )
            }
            pos = nameStart + nameLen + extraLen + commentLen
        }
        return entries
    }

    private static func extractZipEntry(_ entry: SimpleZipEntry, from rawData: Data, maxBytes: Int) -> Data? {
        let data = rawData.startIndex == 0 ? rawData : Data(rawData)
        let off = entry.localHeaderOffset
        guard off >= 0, off + 30 <= data.count,
              data[off] == 0x50 && data[off + 1] == 0x4B && data[off + 2] == 0x03 && data[off + 3] == 0x04
        else { return nil }
        let nameLen = Int(readUInt16LE(data, at: off + 26))
        let extraLen = Int(readUInt16LE(data, at: off + 28))
        let payloadStart = off + 30 + nameLen + extraLen
        let payloadEnd = payloadStart + entry.compressedSize
        guard payloadStart >= 0, payloadEnd <= data.count, entry.compressedSize >= 0 else { return nil }
        let slice = Data(data[payloadStart..<payloadEnd])
        if entry.compressionMethod == 0 {
            return slice.count <= maxBytes ? slice : Data(slice.prefix(maxBytes))
        }
        if entry.compressionMethod == 8 {
            return inflateZlibBounded(slice, windowBits: -15, maxBytes: maxBytes)
        }
        return nil
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    // MARK: - Embedded Character Book & String Helpers

    /// 解析角色卡 JSON 内嵌的 `character_book.entries`（兼容数组或键值字典两种酒馆格式）并转换为标准 `WorldbookEntry` 列表。
    private static func parseEmbeddedCharacterBook(_ rawEntries: Any, now: Int64) -> [WorldbookEntry] {
        var items: [[String: Any]] = []
        if let arr = rawEntries as? [Any] {
            items = arr.compactMap { $0 as? [String: Any] }
        } else if let dict = rawEntries as? [String: Any] {
            for k in dict.keys.sorted() {
                if let obj = dict[k] as? [String: Any] { items.append(obj) }
            }
        }
        var out: [WorldbookEntry] = []
        for (idx, obj) in items.enumerated() {
            let content = trimmedString(obj["content"])
            if content.isEmpty { continue }
            let title = trimmedString(obj["comment"]).nonEmptyOr(trimmedString(obj["name"])).nonEmptyOr("内嵌设定 \(idx + 1)")
            let kws = deduplicated(
                readStringList(obj["keys"]) + readStringList(obj["key"]) + readStringList(obj["secondary_keys"])
            )
            let isConstant = (obj["constant"] as? Bool) ?? false
            let enabled: Bool
            if let e = obj["enabled"] as? Bool {
                enabled = e
            } else {
                enabled = !((obj["disable"] as? Bool) ?? false)
            }
            let rawPrio = (obj["priority"] as? Int) ?? (obj["insertion_order"] as? Int) ?? 60
            let priority = min(100, max(0, rawPrio))
            out.append(
                WorldbookEntry(
                    id: UUID().uuidString,
                    groupId: "",
                    title: title,
                    category: "设定",
                    content: content,
                    keywords: kws,
                    activationMode: (isConstant || kws.isEmpty) ? .always : .keyword,
                    visibilityScope: .allCharacters,
                    priority: priority,
                    enabled: enabled,
                    createdAt: now + Int64(idx),
                    updatedAt: now + Int64(idx)
                )
            )
        }
        return out
    }

    private static func cleanTemplatePlaceholders(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["{{original}}", "{{ORIGINAL}}"] {
            if s.hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return s
    }

    private static func replaceCharPlaceholder(_ text: String, charName: String) -> String {
        guard !text.isEmpty, !charName.isEmpty else { return text }
        return text
            .replacingOccurrences(of: "{{char}}", with: charName, options: .caseInsensitive)
            .replacingOccurrences(of: "<BOT>", with: charName, options: .caseInsensitive)
    }

    private static func stripMarkdownCodeFence(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("\u{FEFF}") { s.removeFirst() }
        guard s.hasPrefix("```") else { return s }
        let body: String
        if let nl = s.firstIndex(of: "\n") {
            body = String(s[s.index(after: nl)...])
        } else {
            body = String(s.dropFirst(3))
        }
        if let endRange = body.range(of: "```", options: .backwards) {
            return String(body[..<endRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return body.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func trimmedString(_ any: Any?) -> String {
        (any as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func readStringList(_ any: Any?) -> [String] {
        guard let arr = any as? [Any] else { return [] }
        return arr.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func deduplicated(_ list: [String]) -> [String] {
        var seen = Set<String>()
        return list.filter { seen.insert($0).inserted }
    }
}

private extension String {
    func nonEmptyOr(_ fallback: String) -> String {
        isEmpty ? fallback : self
    }
}
