import SwiftUI
import ImageIO
import UIKit

struct ReplyProcessView: View {
    let reply: ReplyPresentation
    let fontSize: Double
    let locale: AppLocale
    let expandedOverride: Bool?
    var alwaysExpandThinking: Bool = false
    var isClassicUi: Bool = false
    let onToggleExpanded: (Bool) -> Void
    let showResults: ([WebSearchResultItem]) -> Void
    let onCopyCode: (String) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum DisplayMode: Equatable {
        case collapsed
        case preview
        case expanded
    }

    private var hasThoughtSteps: Bool {
        reply.steps.contains { step in
            switch step.body {
            case .thought(let text), .preamble(let text):
                return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .search, .pages:
                return false
            }
        }
    }

    /// DeepSeek-style 3-state thinking presentation:
    /// - `expandedOverride == true`: full thinking steps expanded (persists after completion)
    /// - `expandedOverride == false`: fully collapsed
    /// - `expandedOverride == nil`: live fixed-height fading preview while `reply.processing`,
    ///   then auto-collapses smoothly once the answer begins streaming.
    private var displayMode: DisplayMode {
        if let expandedOverride {
            return expandedOverride ? .expanded : .collapsed
        }
        if alwaysExpandThinking || isClassicUi {
            return .expanded
        }
        if reply.processing {
            return hasThoughtSteps ? .preview : .expanded
        }
        return .collapsed
    }

    private var isFullyExpanded: Bool { displayMode == .expanded }

    private var previewThoughtExcerpt: String {
        let joined = reply.steps.compactMap { step -> String? in
            switch step.body {
            case .thought(let text), .preamble(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            case .search, .pages:
                return nil
            }
        }.joined(separator: "\n\n")
        // Keep the live 144pt preview ultra-lightweight even for 20k-char reasoning traces.
        if joined.count > 1800 {
            return "…" + String(joined.suffix(1800))
        }
        return joined
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if reply.hasDisclosure {
                Button {
                    onToggleExpanded(!isFullyExpanded)
                } label: {
                    HStack(spacing: 6) {
                        if isClassicUi {
                            Image(systemName: "brain")
                                .font(.system(size: max(14, min(17, CGFloat(fontSize) * 0.96)), weight: .medium))
                                .foregroundStyle(reply.processing ? Color.nuwaBrandText : Color.nuwaLabelSecondary)
                                .frame(width: 16)
                        } else {
                            NuwaThinkingSparklesView(
                                size: max(16, min(20, CGFloat(fontSize) * 1.12)),
                                animating: reply.processing,
                                muted: reply.stopped
                            )
                        }
                        ActivityText(title: title, active: reply.processing)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.nuwaLabelTertiary)
                            .rotationEffect(.degrees(isFullyExpanded ? 90 : 0))
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: isFullyExpanded)
                    }
                    .font(.system(size: fontSize * 0.9375, weight: .medium))
                    .frame(minHeight: 34)
                    .contentShape(Rectangle())
                }
                .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.97))
                .accessibilityIdentifier("nuwa.reply.thinkingToggle")
                .accessibilityValue(
                    isFullyExpanded
                        ? (locale == .enUS ? "Expanded" : "已展开")
                        : (displayMode == .preview
                            ? (locale == .enUS ? "Preview" : "实时预览")
                            : (locale == .enUS ? "Collapsed" : "已收起"))
                )
            }
            if !reply.hasDisclosure || displayMode == .expanded {
                ForEach(reply.steps) { step in
                    stepRow(step)
                        .overlay(alignment: .topLeading) {
                            if step.id != reply.steps.last?.id {
                                Rectangle().fill(Color.nuwaControlBorder)
                                    .frame(width: 1).padding(.leading, 7.5).padding(.top, 25)
                                    .accessibilityHidden(true)
                            }
                        }
                }
            } else if displayMode == .preview {
                // Show active search/page steps cleanly above the fixed-height thinking preview window.
                ForEach(reply.steps) { step in
                    if case .search = step.body {
                        stepRow(step)
                    } else if case .pages = step.body {
                        stepRow(step)
                    }
                }
                liveThinkingPreviewWindow
            } else {
                // Collapsed disclosure: keep top web search summary visible so "已搜索到 X 个网页" never vanishes.
                ForEach(reply.steps) { step in
                    if case .search = step.body {
                        stepRow(step)
                    }
                }
            }
        }
    }

    /// DeepSeek-style fixed-height live thinking preview window:
    /// locks cell height to 144pt during reasoning stream to completely eliminate vertical list jitter,
    /// auto-scrolls smoothly to latest lines, and fades softly at both top and bottom edges.
    private var liveThinkingPreviewWindow: some View {
        let excerpt = previewThoughtExcerpt
        return Button {
            onToggleExpanded(true)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Capsule()
                    .fill(Color.nuwaControlBorder)
                    .frame(width: 2)
                    .padding(.vertical, 6)

                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 0) {
                            Spacer(minLength: 20)
                            Text(excerpt)
                                .font(.system(size: fontSize * 0.875))
                                .foregroundStyle(Color.nuwaLabelSecondary)
                                .lineSpacing(4)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .multilineTextAlignment(.leading)
                            Color.clear
                                .frame(height: 18)
                                .id("thinking-preview-bottom")
                        }
                    }
                    .disabled(true)
                    .onAppear {
                        proxy.scrollTo("thinking-preview-bottom", anchor: .bottom)
                    }
                    .nuwaOnChange(of: excerpt.utf8.count) { _ in
                        var tx = Transaction(animation: nil)
                        tx.disablesAnimations = true
                        withTransaction(tx) {
                            proxy.scrollTo("thinking-preview-bottom", anchor: .bottom)
                        }
                    }
                }
                .overlay(alignment: .top) {
                    LinearGradient(
                        colors: [Color.nuwaChatBackground, Color.nuwaChatBackground.opacity(0)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 28)
                    .allowsHitTesting(false)
                }
                .overlay(alignment: .bottom) {
                    LinearGradient(
                        colors: [Color.nuwaChatBackground.opacity(0), Color.nuwaChatBackground],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 24)
                    .allowsHitTesting(false)
                }
            }
            .frame(height: 144)
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipped()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("nuwa.reply.thinkingPreview")
        .accessibilityLabel(L10n.t("thinkingPreviewExpandHint", locale: locale))
    }

    private var title: String {
        if !reply.processing {
            if reply.answer.isEmpty { return L10n.t("messageThinkStopped", locale: locale) }
            guard let seconds = reply.thinkingSeconds, seconds.isFinite, seconds < Double(Int.max) else {
                return L10n.t("thinking", locale: locale)
            }
            return L10n.count(Int(max(1, seconds.rounded())), singular: "messageThinkDuration", plural: "messageThinkDurationPlural", locale: locale)
        }
        switch reply.steps.last?.body {
        case .search(let search) where search.status == .active:
            return L10n.t(search.images ? "imageSearching" : "searchingNow", locale: locale)
        case .pages(_, let pages) where pages.contains(where: { $0.status == .active }):
            return L10n.t("readingLink", locale: locale)
        default:
            return L10n.t("thinkingNow", locale: locale)
        }
    }

    @ViewBuilder
    private func stepRow(_ step: ReplyPresentation.Step) -> some View {
        switch step.body {
        case .thought(let text), .preamble(let text):
            let active = reply.processing && step.id == reply.steps.last?.id
            HStack(alignment: .top, spacing: 6) {
                Circle().fill(active ? Color.nuwaBrandText : .nuwaLabelTertiary)
                    .frame(width: 5, height: 5).frame(width: 16, height: 21)
                MarkdownMessageView(
                    text: text,
                    fontSize: fontSize * 0.875,
                    isStreaming: active,
                    isClassicUi: isClassicUi,
                    onCopyCode: onCopyCode
                )
                    .equatable()
            }
            .padding(.vertical, 4)
        case .search(let search):
            SearchStepRow(search: search, stopped: reply.stopped, fontSize: fontSize * 0.875, locale: locale, showResults: showResults)
        case .pages(let action, let pages):
            PageStepRow(action: action, pages: pages, fontSize: fontSize * 0.875, locale: locale, showResults: showResults)
        }
    }
}

private struct ActivityText: View {
    let title: String
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.nuwaVisualTier) private var visualTier
    @State private var pulsing = false

    var body: some View {
        if visualTier == .smooth {
            Text(title)
                .foregroundStyle(active ? Color.nuwaLabelPrimary : Color.nuwaLabelSecondary)
                .opacity(active && !reduceMotion && pulsing ? 0.52 : 1.0)
                .animation(
                    active && !reduceMotion
                        ? .easeInOut(duration: 0.85).repeatForever(autoreverses: true)
                        : .default,
                    value: pulsing
                )
                .onAppear {
                    if active && !reduceMotion { pulsing = true }
                }
                .nuwaOnChange(of: active) { isNowActive in
                    pulsing = isNowActive && !reduceMotion
                }
        } else {
            Text(title)
                .foregroundStyle(Color.nuwaLabelSecondary)
                .overlay {
                    if active && !reduceMotion {
                        TimelineView(.animation(minimumInterval: 1 / 24)) { tick in
                            let phase = tick.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2) / 2
                            LinearGradient(colors: [.clear, .nuwaLabelPrimary, .clear],
                                           startPoint: UnitPoint(x: phase * 2 - 0.65, y: 0.5),
                                           endPoint: UnitPoint(x: phase * 2, y: 0.5))
                        }
                        .mask(Text(title))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                }
        }
    }
}

private struct SearchStepRow: View {
    let search: ReplyPresentation.Search
    let stopped: Bool
    let fontSize: Double
    let locale: AppLocale
    let showResults: ([WebSearchResultItem]) -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: search.status == .failed ? "exclamationmark.triangle" : "magnifyingglass")
                .frame(width: 16)
            switch search.status {
            case .active:
                ActiveSearchQuery(queries: search.queries, images: search.images, locale: locale)
            case .failed:
                Text(L10n.t(stopped ? "searchStopped" : "toolSearchFail", locale: locale))
            case .done where search.results.isEmpty:
                Text(L10n.t(search.deep ? "toolSearchNoResult" : "messageSearchNoResult", locale: locale))
            case .done:
                Button {
                    showResults(search.results)
                } label: {
                    HStack(spacing: 6) {
                        Text(L10n.count(search.results.count,
                                        singular: search.deep ? "toolSearch1Result" : "messageSearchResult",
                                        plural: search.deep ? "toolSearchResults" : "messageSearchResults", locale: locale))
                        SourceThumbnails(items: search.results)
                    }
                    .frame(minHeight: 34)
                    .contentShape(Rectangle())
                }
                .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.97))
            }
        }
        .font(.system(size: fontSize))
        .foregroundStyle(Color.nuwaLabelSecondary)
        .frame(minHeight: 34)
    }
}

private struct ActiveSearchQuery: View {
    let queries: [String]
    let images: Bool
    let locale: AppLocale
    @State private var index = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if queries.isEmpty {
            ActivityText(title: L10n.t(images ? "imageSearching" : "messageSearching", locale: locale), active: true)
        } else {
            HStack(spacing: 6) {
                Text(L10n.t("toolSearchIntro", locale: locale)).fixedSize()
                Text(queries[index % queries.count]).lineLimit(1)
                    .id(index)
                    .transition(.opacity)
            }
            .task(id: queries) {
                index = 0
                guard queries.count > 1 else { return }
                while !Task.isCancelled {
                    do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
                    withAnimation(reduceMotion ? nil : .easeIn(duration: 0.22)) {
                        index = (index + 1) % queries.count
                    }
                }
            }
        }
    }
}

private struct PageStepRow: View {
    let action: ReplyPresentation.PageAction
    let pages: [ReplyPresentation.Page]
    let fontSize: Double
    let locale: AppLocale
    let showResults: ([WebSearchResultItem]) -> Void

    private var label: String {
        switch action {
        case .open:
            if pages.allSatisfy({ $0.status == .failed }) { return L10n.t("toolOpenFail", locale: locale) }
            return L10n.count(pages.count, singular: "toolOpenOneIntro", plural: "toolOpensIntro", locale: locale)
        case .find: return L10n.t(pages.allSatisfy { $0.status == .failed } ? "toolFindFail" : "toolFindIntro", locale: locale)
        case .read: return locale == .enUS ? "Reading" : "正在阅读"
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: action == .find ? "text.magnifyingglass" : action == .read ? "link" : "globe")
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 4) {
                ActivityText(title: label, active: action == .read)
                ForEach(action == .open ? Array(pages.prefix(5)) : pages) { page in
                    if !page.label.isEmpty {
                        if action != .find, page.status != .failed, let url = webURL(page.url) {
                            Link(destination: url) {
                                Label(page.label, systemImage: "arrow.up.right").lineLimit(1)
                            }
                        } else {
                            Text(page.label).lineLimit(1)
                        }
                    }
                }
                if action == .open && pages.count > 5 {
                    Button(L10n.t("toolOpenViewAll", locale: locale)) {
                        var seen = Set<String>()
                        showResults(pages.compactMap { page in
                            guard let url = page.url, seen.insert(url).inserted else { return nil }
                            return WebSearchResultItem(url: url, title: page.label, snippet: nil, siteName: nil, siteIcon: nil, pageAge: nil)
                        })
                    }
                }
            }
        }
        .font(.system(size: fontSize))
        .foregroundStyle(Color.nuwaLabelSecondary)
        .padding(.vertical, 5)
    }
}

private func webURL(_ value: String?) -> URL? {
    guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
    let normalized = raw.hasPrefix("//") ? "https:\(raw)" : raw
    let direct = URL(string: normalized) ?? normalized.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init(string:))
    guard let url = direct, let scheme = url.scheme?.lowercased(),
          ["https", "http"].contains(scheme), url.host != nil else { return nil }
    return url
}

private enum NuwaFaviconDecoder {
    private static let secondLevelTLDs: Set<String> = [
        "com.cn", "net.cn", "org.cn", "gov.cn", "edu.cn", "co.uk", "co.jp", "com.hk", "com.tw", "com.au",
    ]

    static func deriveApexHost(_ host: String) -> String? {
        var clean = host.lowercased()
        if clean.hasPrefix("www.") { clean.removeFirst(4) }
        let parts = clean.split(separator: ".").map(String.init).filter { !$0.isEmpty }
        guard parts.count > 2 else { return nil }
        let lastTwo = "\(parts[parts.count - 2]).\(parts[parts.count - 1])"
        let keepCount = (secondLevelTLDs.contains(lastTwo) && parts.count >= 3) ? 3 : 2
        guard parts.count > keepCount else { return nil }
        return parts.suffix(keepCount).joined(separator: ".")
    }

    static func candidateURLs(for item: WebSearchResultItem) -> [URL] {
        var out: [URL] = []
        var seen = Set<String>()
        func add(_ raw: String) {
            guard let u = webURL(raw), u.scheme?.lowercased() == "https" else { return }
            if seen.insert(u.absoluteString).inserted {
                out.append(u)
            }
        }
        if let rawIcon = item.siteIcon?.trimmingCharacters(in: .whitespacesAndNewlines), !rawIcon.isEmpty {
            let normalized = rawIcon.hasPrefix("//") ? "https:\(rawIcon)" : rawIcon
            if normalized.lowercased().hasPrefix("http://") {
                add("https://" + normalized.dropFirst(7))
            } else if normalized.lowercased().hasPrefix("https://") {
                add(normalized)
            }
        }
        if let page = webURL(item.url), let host = page.host?.lowercased(), !host.isEmpty {
            add("https://\(host)/favicon.ico")
            if let apex = deriveApexHost(host) {
                add("https://www.\(apex)/favicon.ico")
                add("https://\(apex)/favicon.ico")
            }
            add("https://favicon.im/\(host)")
            if let apex = deriveApexHost(host) {
                add("https://favicon.im/\(apex)")
            }
            add("https://\(host)/favicon.png")
        }
        return out
    }

    static func decodeDataURI(_ raw: String?) -> UIImage? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.lowercased().hasPrefix("data:image/"),
              let comma = raw.firstIndex(of: ",") else { return nil }
        let header = raw[..<comma].lowercased()
        guard header.contains(";base64") else { return nil }
        let b64 = String(raw[raw.index(after: comma)...])
        guard let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters) else { return nil }
        return decodeImage(data: data)
    }

    static func decodeImage(data: Data) -> UIImage? {
        guard !data.isEmpty, data.count <= 512 * 1024 else { return nil }
        // Reject HTML / XML / SVG / JSON error pages immediately.
        if let firstNonWS = data.first(where: { $0 != 0x20 && $0 != 0x09 && $0 != 0x0A && $0 != 0x0D }) {
            if firstNonWS == 0x3C || firstNonWS == 0x7B { return nil } // '<' or '{'
        }
        if let imageIO = decodeViaImageIO(data: data) {
            return normalizeSize(imageIO)
        }
        if let direct = UIImage(data: data), direct.size.width >= 4, direct.size.height >= 4 {
            return normalizeSize(direct)
        }
        if let ico = decodeWindowsICO(data: data) {
            return normalizeSize(ico)
        }
        return nil
    }

    private static func decodeViaImageIO(data: Data) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let count = CGImageSourceGetCount(src)
        guard count > 0 else { return nil }
        var bestIdx = 0
        var bestScore = -1
        for idx in 0..<min(count, 16) {
            if let props = CGImageSourceCopyPropertiesAtIndex(src, idx, nil) as? [CFString: Any],
               let w = props[kCGImagePropertyPixelWidth] as? Int,
               let h = props[kCGImagePropertyPixelHeight] as? Int,
               w >= 8, h >= 8 {
                let score = (w >= 32 && w <= 128) ? (1000 + w) : w
                if score > bestScore {
                    bestScore = score
                    bestIdx = idx
                }
            }
        }
        guard let cg = CGImageSourceCreateImageAtIndex(src, bestIdx, nil),
              cg.width >= 4, cg.height >= 4 else { return nil }
        return UIImage(cgImage: cg)
    }

    private static func readU16LE(_ bytes: [UInt8], _ offset: Int) -> Int {
        Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
    }

    private static func readU32LE(_ bytes: [UInt8], _ offset: Int) -> Int {
        Int(bytes[offset])
            | (Int(bytes[offset + 1]) << 8)
            | (Int(bytes[offset + 2]) << 16)
            | (Int(bytes[offset + 3]) << 24)
    }

    private static func decodeWindowsICO(data: Data) -> UIImage? {
        let bytes = [UInt8](data)
        guard bytes.count >= 22 else { return nil }
        guard readU16LE(bytes, 0) == 0, readU16LE(bytes, 2) == 1 else { return nil }
        let count = min(readU16LE(bytes, 4), 32)
        guard count > 0 else { return nil }

        var bestEntry: (isPng: Bool, w: Int, h: Int, off: Int, size: Int)?
        var bestScore = Int.min
        for i in 0..<count {
            let e = 6 + i * 16
            guard e + 16 <= bytes.count else { break }
            let w = bytes[e] == 0 ? 256 : Int(bytes[e])
            let h = bytes[e + 1] == 0 ? 256 : Int(bytes[e + 1])
            let bpp = readU16LE(bytes, e + 6)
            let size = readU32LE(bytes, e + 8)
            let off = readU32LE(bytes, e + 12)
            guard size > 0, off >= 6, off + size <= bytes.count else { continue }
            let isPng = size >= 8 && bytes[off] == 0x89 && bytes[off + 1] == 0x50 && bytes[off + 2] == 0x4E && bytes[off + 3] == 0x47
            let sizeScore = (w >= 32 && w <= 64) ? (1000 + w) : ((w >= 16 && w <= 128) ? (600 + w) : 200)
            let score = (isPng ? 2000 : 0) + sizeScore + bpp * 4
            if score > bestScore {
                bestScore = score
                bestEntry = (isPng, w, h, off, size)
            }
        }
        guard let entry = bestEntry else { return nil }
        if entry.isPng {
            let pngData = Data(bytes[entry.off..<(entry.off + entry.size)])
            return UIImage(data: pngData)
        }
        let off = entry.off
        guard entry.size >= 40, off + 40 <= bytes.count else { return nil }
        let headerSize = readU32LE(bytes, off)
        guard headerSize >= 40, off + headerSize <= bytes.count else { return nil }
        let biW = readU32LE(bytes, off + 4)
        let biH = readU32LE(bytes, off + 8)
        let bpp = readU16LE(bytes, off + 14)
        let comp = readU32LE(bytes, off + 16)
        let clrUsed = readU32LE(bytes, off + 32)
        guard comp == 0 else { return nil }
        let w = biW > 0 ? biW : entry.w
        let h = biH > 0 ? max(1, biH / 2) : entry.h
        guard (1...256).contains(w), (1...256).contains(h) else { return nil }

        let paletteCount = bpp <= 8 ? (clrUsed > 0 ? min(clrUsed, 1 << bpp) : (1 << bpp)) : 0
        let paletteStart = off + headerSize
        let xorStart = paletteStart + paletteCount * 4
        let xorStride = ((w * bpp + 31) / 32) * 4
        let andStart = xorStart + xorStride * h
        let andStride = ((w + 31) / 32) * 4
        guard xorStart + xorStride * h <= off + entry.size else { return nil }
        let hasAnd = andStart + andStride * h <= off + entry.size

        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        var anyAlphaNonZero = false
        for y in 0..<h {
            let srcRow = h - 1 - y
            let rowOff = xorStart + srcRow * xorStride
            let andOff = andStart + srcRow * andStride
            for x in 0..<w {
                let masked = hasAnd ? (((Int(bytes[andOff + (x >> 3)]) >> (7 - (x & 7))) & 1) != 0) : false
                var r: UInt8 = 0, g: UInt8 = 0, b: UInt8 = 0, a: UInt8 = 255
                switch bpp {
                case 32:
                    let p = rowOff + x * 4
                    b = bytes[p]; g = bytes[p + 1]; r = bytes[p + 2]; a = bytes[p + 3]
                    if a != 0 { anyAlphaNonZero = true }
                case 24:
                    let p = rowOff + x * 3
                    b = bytes[p]; g = bytes[p + 1]; r = bytes[p + 2]; a = masked ? 0 : 255
                case 8:
                    let idx = Int(bytes[rowOff + x])
                    if idx < paletteCount {
                        let p = paletteStart + idx * 4
                        b = bytes[p]; g = bytes[p + 1]; r = bytes[p + 2]; a = masked ? 0 : 255
                    } else { a = 0 }
                case 4:
                    let bv = Int(bytes[rowOff + (x >> 1)])
                    let idx = (x & 1) == 0 ? (bv >> 4) : (bv & 0x0F)
                    if idx < paletteCount {
                        let p = paletteStart + idx * 4
                        b = bytes[p]; g = bytes[p + 1]; r = bytes[p + 2]; a = masked ? 0 : 255
                    } else { a = 0 }
                case 1:
                    let bv = Int(bytes[rowOff + (x >> 3)])
                    let idx = (bv >> (7 - (x & 7))) & 1
                    if idx < paletteCount {
                        let p = paletteStart + idx * 4
                        b = bytes[p]; g = bytes[p + 1]; r = bytes[p + 2]; a = masked ? 0 : 255
                    } else { a = 0 }
                default:
                    return nil
                }
                let dst = (y * w + x) * 4
                rgba[dst] = r; rgba[dst + 1] = g; rgba[dst + 2] = b; rgba[dst + 3] = a
            }
        }
        if bpp == 32 && !anyAlphaNonZero {
            for y in 0..<h {
                let srcRow = h - 1 - y
                let andOff = andStart + srcRow * andStride
                for x in 0..<w {
                    let masked = hasAnd ? (((Int(bytes[andOff + (x >> 3)]) >> (7 - (x & 7))) & 1) != 0) : false
                    rgba[(y * w + x) * 4 + 3] = masked ? 0 : 255
                }
            }
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue)
        guard let ctx = CGContext(
            data: &rgba,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ), let cgImage = ctx.makeImage() else { return nil }
        return UIImage(cgImage: cgImage)
    }

    private static func normalizeSize(_ image: UIImage) -> UIImage {
        let maxSide = max(image.size.width * image.scale, image.size.height * image.scale)
        guard maxSide > 64 else { return image }
        let target = CGSize(width: 48, height: 48)
        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: target, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }
}

@MainActor
private final class NuwaFaviconLoader {
    static let shared = NuwaFaviconLoader()

    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 180
        c.totalCostLimit = 3 * 1024 * 1024
        return c
    }()
    private var failedUntil: [String: TimeInterval] = [:]
    private var inFlight: [String: Task<UIImage?, Never>] = [:]

    private nonisolated let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 6
        cfg.timeoutIntervalForResource = 12
        cfg.httpMaximumConnectionsPerHost = 4
        cfg.requestCachePolicy = .returnCacheDataElseLoad
        cfg.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
            "Accept": "image/avif,image/webp,image/png,image/jpeg,image/x-icon,image/*;q=0.8",
        ]
        return URLSession(configuration: cfg)
    }()

    func cacheKey(for item: WebSearchResultItem) -> String {
        if let icon = item.siteIcon?.trimmingCharacters(in: .whitespacesAndNewlines), !icon.isEmpty {
            return "icon:\(icon)"
        }
        if let host = webURL(item.url)?.host?.lowercased(), !host.isEmpty {
            return "host:\(host)"
        }
        return "url:\(item.url)"
    }

    func cachedImage(for item: WebSearchResultItem) -> UIImage? {
        let key = cacheKey(for: item)
        if let hit = cache.object(forKey: key as NSString) { return hit }
        if let host = webURL(item.url)?.host?.lowercased(),
           let hostHit = cache.object(forKey: "host:\(host)" as NSString) {
            return hostHit
        }
        return nil
    }

    func load(for item: WebSearchResultItem) async -> UIImage? {
        if let hit = cachedImage(for: item) { return hit }
        let key = cacheKey(for: item)
        let hostKey: String? = webURL(item.url)?.host.map { "host:\($0.lowercased())" }

        if let inlineImg = NuwaFaviconDecoder.decodeDataURI(item.siteIcon) {
            store(inlineImg, key: key, hostKey: hostKey)
            return inlineImg
        }

        let now = Date().timeIntervalSinceReferenceDate
        if let expiry = failedUntil[key], now < expiry {
            return nil
        }

        if let existing = inFlight[key] {
            return await existing.value
        }

        let candidates = NuwaFaviconDecoder.candidateURLs(for: item)
        guard !candidates.isEmpty else { return nil }
        let urlSession = self.session

        // Detached task so SwiftUI streaming view refreshes never cancel an active favicon fetch.
        let task = Task.detached(priority: .utility) { () -> UIImage? in
            for url in candidates {
                do {
                    let (data, response) = try await urlSession.data(from: url)
                    guard let http = response as? HTTPURLResponse,
                          (200...299).contains(http.statusCode),
                          let decoded = NuwaFaviconDecoder.decodeImage(data: data)
                    else { continue }
                    return decoded
                } catch {
                    continue
                }
            }
            return nil
        }
        inFlight[key] = task
        let result = await task.value
        inFlight.removeValue(forKey: key)
        if let result {
            failedUntil.removeValue(forKey: key)
            store(result, key: key, hostKey: hostKey)
        } else {
            if failedUntil.count > 256 { failedUntil.removeAll() }
            failedUntil[key] = Date().timeIntervalSinceReferenceDate + 120
        }
        return result
    }

    private func store(_ image: UIImage, key: String, hostKey: String?) {
        let cost = max(1024, Int(image.size.width * image.size.height * image.scale * image.scale * 4))
        cache.setObject(image, forKey: key as NSString, cost: cost)
        if let hostKey {
            cache.setObject(image, forKey: hostKey as NSString, cost: cost)
        }
    }
}

private struct SourceLogo: View {
    let item: WebSearchResultItem
    @State private var loadedKey: String = ""
    @State private var loadedImage: UIImage?

    private var key: String { NuwaFaviconLoader.shared.cacheKey(for: item) }

    var body: some View {
        let currentKey = key
        let resolvedImage = (loadedKey == currentKey ? loadedImage : nil) ?? NuwaFaviconLoader.shared.cachedImage(for: item)
        Group {
            if let resolvedImage {
                Image(uiImage: resolvedImage)
                    .renderingMode(.original)
                    .resizable()
                    .scaledToFill()
                    .background(Color.white)
            } else {
                Image(systemName: "link")
                    .font(.system(size: 10))
                    .foregroundStyle(Color.nuwaLabelTertiary)
            }
        }
        .frame(width: 16, height: 16)
        .background(Color(.tertiarySystemFill), in: Circle())
        .clipShape(Circle())
        .overlay(Circle().stroke(Color.nuwaChatBackground, lineWidth: 1))
        .accessibilityHidden(true)
        .task(id: currentKey) {
            if let cached = NuwaFaviconLoader.shared.cachedImage(for: item) {
                loadedKey = currentKey
                loadedImage = cached
                return
            }
            if let fetched = await NuwaFaviconLoader.shared.load(for: item) {
                loadedKey = currentKey
                loadedImage = fetched
            }
        }
    }
}

private struct SourceThumbnails: View {
    let items: [WebSearchResultItem]
    var body: some View {
        HStack(spacing: -4) {
            ForEach(Array(items.prefix(4).enumerated()), id: \.offset) { _, item in
                SourceLogo(item: item)
            }
        }
    }
}

/// Classic v0.1.39 three-dot pulsing waiting indicator before first streamed token.
struct ClassicWaitingDotsView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if reduceMotion {
            HStack(spacing: 5) {
                ForEach(0..<3, id: \.self) { _ in
                    Circle()
                        .fill(Color.nuwaLabelTertiary.opacity(0.7))
                        .frame(width: 6, height: 6)
                }
            }
            .padding(.vertical, 6)
        } else {
            TimelineView(.animation(minimumInterval: 1 / 24)) { tick in
                let t = tick.date.timeIntervalSinceReferenceDate
                HStack(spacing: 5) {
                    ForEach(0..<3, id: \.self) { idx in
                        let phase = ((t - Double(idx) * 0.18).truncatingRemainder(dividingBy: 1.2) + 1.2).truncatingRemainder(dividingBy: 1.2) / 1.2
                        let wave = 0.5 - 0.5 * cos(phase * 2 * .pi)
                        let scale = 0.72 + 0.34 * wave
                        let alpha = 0.36 + 0.56 * wave
                        Circle()
                            .fill(Color.nuwaLabelTertiary.opacity(alpha))
                            .frame(width: 6, height: 6)
                            .scaleEffect(scale)
                    }
                }
                .padding(.vertical, 6)
            }
        }
    }
}

struct SearchSourcesButton: View {
    let items: [WebSearchResultItem]
    let locale: AppLocale
    var isClassicUi: Bool = false
    let action: () -> Void
    @Environment(\.nuwaFontScale) private var fontScale

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                SourceThumbnails(items: items)
                Text(L10n.count(items.count, singular: "messageSearchSummary", plural: "messageSearchSummaries", locale: locale))
            }
            .font(NuwaFont.caption(fontScale))
            .foregroundStyle(Color.nuwaLabelSecondary)
            .padding(.horizontal, isClassicUi ? 10 : 0)
            .padding(.vertical, isClassicUi ? 5 : 0)
            .frame(minHeight: isClassicUi ? 30 : 32)
            .background {
                if isClassicUi {
                    Capsule().fill(Color.nuwaControlFill)
                }
            }
            .overlay {
                if isClassicUi {
                    Capsule().strokeBorder(Color.nuwaControlBorder, lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.96))
    }
}

struct SearchSourcesPanel: View {
    let items: [WebSearchResultItem]
    let locale: AppLocale
    var highlightedIndex: Int? = nil
    let dismiss: () -> Void
    @Environment(\.nuwaFontScale) private var fontScale

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("\(L10n.t("searchResults", locale: locale))（\(items.count)）")
                    .font(NuwaFont.navTitle(fontScale))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button(action: dismiss) {
                    Image(systemName: "xmark")
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.88))
                .accessibilityLabel(L10n.t("close", locale: locale))
            }
            .padding(.leading, 20).padding(.trailing, 8)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                            let num = index + 1
                            let isHighlighted = highlightedIndex == num
                            if let url = webURL(item.url) {
                                Link(destination: url) {
                                    VStack(alignment: .leading, spacing: 5) {
                                        HStack(spacing: 6) {
                                            Text("\(num)")
                                                .monospacedDigit()
                                                .font(NuwaFont.sized(10, weight: .bold, scale: fontScale))
                                                .foregroundStyle(isHighlighted ? Color.white : Color.nuwaBrandText)
                                                .frame(width: 18, height: 18)
                                                .background(
                                                    isHighlighted ? Color.nuwaBrand : Color.nuwaBrand.opacity(0.14),
                                                    in: Circle()
                                                )
                                            SourceLogo(item: item)
                                            Text(item.siteName ?? URLComponents(url: url, resolvingAgainstBaseURL: false)?.host?.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression) ?? "").lineLimit(1)
                                            if let age = item.pageAge, !age.isEmpty {
                                                Text("·").accessibilityHidden(true)
                                                Text(age).lineLimit(1)
                                            }
                                        }
                                        .font(NuwaFont.badge(fontScale)).foregroundStyle(Color.nuwaLabelTertiary)
                                        Text(item.title.isEmpty ? item.url : item.title)
                                            .font(NuwaFont.controlMedium(fontScale)).lineLimit(2)
                                        if let snippet = item.snippet, !snippet.isEmpty {
                                            Text(snippet).font(NuwaFont.caption(fontScale)).foregroundStyle(Color.nuwaLabelSecondary).lineLimit(3)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(12)
                                    .background(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .fill(isHighlighted ? Color.nuwaBrand.opacity(0.08) : Color.clear)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .stroke(isHighlighted ? Color.nuwaBrand.opacity(0.45) : Color.clear, lineWidth: 1)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .id(num)
                            }
                        }
                    }
                    .padding(8)
                }
                .onAppear {
                    if let target = highlightedIndex, target >= 1, target <= items.count {
                        DispatchQueue.main.async {
                            proxy.scrollTo(target, anchor: .center)
                        }
                    }
                }
            }
        }
        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.99, showHighlightFill: true))
        .foregroundStyle(Color.nuwaLabelPrimary)
        .background(Color.nuwaChatBackground.ignoresSafeArea())
        .accessibilityAction(.escape, dismiss)
    }
}
