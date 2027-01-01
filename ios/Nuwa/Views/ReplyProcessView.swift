import SwiftUI
import ImageIO
import UIKit

/// 模块职责：渲染 AI 回复生成过程中的深度思考链、联网检索步骤、网页阅读轨迹（`ReplyProcessView`），并提供安全站点图标异步解码缓存器（`NuwaFaviconDecoder` / `NuwaFaviconLoader`）及检索来源列表面板（`SearchSourcesButton` / `SearchSourcesPanel`）。
/// 调用链与依赖：由 `ChatTimeline` 在助手消息上方及底部挂载；依赖 `ReplyPresentation`、`MarkdownMessageView`、`NuwaThinkingSparklesView`、`WebLinkPolicy` 与 `WindowsIcon`。
/// 核心约束：
/// 1. 三态思考展示：支持折叠（`.collapsed`）、流式固定 `144pt` 高度滚动预览窗（`.preview`，截断至末尾 1800 字符以消除长推理流带来的列表纵向抖动）与完全展开（`.expanded`）；折叠态仍保留顶层网页检索汇总入口。
/// 2. 图标安全与抗取消：所有外部链接先经 `WebLinkPolicy` 校验且 Favicon 强制走 HTTPS、限制 `<= 512KB` 并拦截 `<`/`{` 开头的 HTML/SVG/JSON 响应；`NuwaFaviconLoader` 采用 `Task.detached` 合并在途请求并做 120s 失败负缓存，防止流式高频刷新打断下载。

/// 助手回复思考过程与联网工具调用步骤展示组件。
struct ReplyProcessView: View {
    let reply: ReplyPresentation
    let fontSize: Double
    let locale: AppLocale
    let expandedOverride: Bool?
    var alwaysExpandThinking: Bool = false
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

    /// 三态思考面板模式：支持用户手动覆写（`expandedOverride`）、全局常驻展开（`alwaysExpandThinking`），以及默认在流式思考期显示固定高度预览窗、开始输出正文后自动收起。
    private var displayMode: DisplayMode {
        if let expandedOverride {
            return expandedOverride ? .expanded : .collapsed
        }
        if alwaysExpandThinking {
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
                        NuwaThinkingSparklesView(
                            size: max(16, min(20, CGFloat(fontSize) * 1.12)),
                            animating: reply.processing,
                            muted: reply.stopped
                        )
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

    /// 固定 `144pt` 高度的实时推理预览窗口，锁定单元高度以消除流式滚动跳动，支持自动滚底与上下边缘渐变遮罩。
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
                MarkdownMessageView(text: text, fontSize: fontSize * 0.875, isStreaming: active, onCopyCode: onCopyCode)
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

/// 活动状态下带扫光高光遮罩（精致档）或透明度呼吸（流畅档）的思考/检索状态标题文本。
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

/// 单步联网检索状态行，展示检索中轮播词、失败/无结果提示或带站点缩略图的结果汇总按钮。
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

/// 联网检索进行中的查询词定时轮播视图（每 2 秒平滑切换下一条检索词）。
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

/// 网页打开（`.open`）、页内查找（`.find`）或链接阅读（`.read`）步骤列表视图，超 5 个链接时提供“查看全部”聚合入口。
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

/// 规范化网页 URL 字符串（补全协议相对路径 `//` 与百分号编码）并通过 `WebLinkPolicy` 过滤不安全协议。
private func webURL(_ value: String?) -> URL? {
    guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
    let normalized = raw.hasPrefix("//") ? "https:\(raw)" : raw
    let direct = URL(string: normalized) ?? normalized.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init(string:))
    guard let url = direct, WebLinkPolicy.allows(url) else { return nil }
    return url
}

/// 网页来源 Favicon 候选地址推导与多格式安全解码工具（支持 Base64 Data URI、ImageIO 多帧优选及 `WindowsIcon` `.ico` 位图解码）。
enum NuwaFaviconDecoder {
    private static let secondLevelTLDs: Set<String> = [
        "com.cn", "net.cn", "org.cn", "gov.cn", "edu.cn", "co.uk", "co.jp", "com.hk", "com.tw", "com.au",
    ]

    /// 从子域名推导主域名（兼容 `.com.cn` / `.co.uk` 等常见二级后缀），用于构造根域 Favicon 兜底候选地址。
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

    /// 为单条搜索结果按优先级生成去重后的全 HTTPS Favicon 候选下载地址列表。
    static func candidateURLs(for item: WebSearchResultItem) -> [URL] {
        // Independent results are untrusted. Do not contact those hosts or a favicon
        // proxy merely because a card scrolled into view.
        guard item.searchProvider == nil else { return [] }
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

    /// 解析 `data:image/...;base64,` 内联图标数据。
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

    /// 安全解码二进制图标数据（上限 512KB，快速剔除 HTML/XML/SVG/JSON 文本，并将超 64px 图像缩放到 `48x48` 以控制缓存体积）。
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

    static func decodeWindowsICO(data: Data) -> UIImage? {
        switch WindowsIcon.decode(data) {
        case .png(let pngData): return UIImage(data: pngData)
        case .rgba(let width, let height, let pixels):
            // The buffer contains straight alpha. An immutable CGImage supports it and
            // retains the provider for the lifetime of the image.
            guard let provider = CGDataProvider(data: pixels as CFData),
                  let image = CGImage(
                    width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                    bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
                  ) else { return nil }
            return UIImage(cgImage: image)
        case .none: return nil
        }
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

/// 主线程隔离的 Favicon 内存缓存与去重异步加载器（含 `NSCache` 3MB 容量上限、在途任务合并及 120 秒失败冷却表）。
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

/// 单条搜索来源的 `16x16` 圆形站点图标视图，命中缓存时同步直出，未命中时异步拉取并显示链接占位符。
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

/// 最多叠放前 4 个检索来源圆形图标的紧凑缩略图组。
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

/// 助手消息底部的“已阅读 X 个网页”检索来源汇总触发按钮。
struct SearchSourcesButton: View {
    let items: [WebSearchResultItem]
    let locale: AppLocale
    let action: () -> Void
    @Environment(\.nuwaFontScale) private var fontScale

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                SourceThumbnails(items: items)
                if let provider = items.first?.searchProvider {
                    Text(provider.label(english: locale == .enUS) + " ·")
                }
                Text(L10n.count(items.count, singular: "messageSearchSummary", plural: "messageSearchSummaries", locale: locale))
            }
            .font(NuwaFont.caption(fontScale))
            .foregroundStyle(Color.nuwaLabelSecondary)
            .frame(minHeight: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.96))
    }
}

/// 联网搜索来源详情列表面板，支持按角标编号高亮指定引用项并在出现时自动居中滚动定位。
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
