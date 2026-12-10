import SwiftUI

struct ReplyProcessView: View {
    let reply: ReplyPresentation
    let fontSize: Double
    let locale: AppLocale
    let expandedOverride: Bool?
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
    guard let url = URL(string: normalized), let scheme = url.scheme?.lowercased(),
          ["https", "http"].contains(scheme), url.host != nil else { return nil }
    return url
}

private func fallbackFaviconURL(for pageURL: String) -> URL? {
    guard let url = webURL(pageURL), let host = url.host, !host.isEmpty else { return nil }
    return URL(string: "https://\(host)/favicon.ico")
}

private struct SourceLogo: View {
    let item: WebSearchResultItem
    @State private var useFallback = false

    private var primaryURL: URL? { webURL(item.siteIcon) }
    private var secondaryURL: URL? { fallbackFaviconURL(for: item.url) }
    private var activeURL: URL? {
        if !useFallback, let primaryURL { return primaryURL }
        return secondaryURL
    }

    var body: some View {
        AsyncImage(url: activeURL) { phase in
            switch phase {
            case .success(let image):
                image.resizable().scaledToFill()
                    .background(Color.white)
            case .failure:
                Image(systemName: "link").font(.system(size: 10)).foregroundStyle(Color.nuwaLabelTertiary)
                    .onAppear {
                        if !useFallback, primaryURL != nil, secondaryURL != nil, primaryURL != secondaryURL {
                            useFallback = true
                        }
                    }
            default:
                Image(systemName: "link").font(.system(size: 10)).foregroundStyle(Color.nuwaLabelTertiary)
            }
        }
        .id(activeURL?.absoluteString ?? item.url)
        .frame(width: 16, height: 16)
        .background(Color(.tertiarySystemFill), in: Circle())
        .clipShape(Circle())
        .overlay(Circle().stroke(Color.nuwaChatBackground, lineWidth: 1))
        .accessibilityHidden(true)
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

struct SearchSourcesButton: View {
    let items: [WebSearchResultItem]
    let locale: AppLocale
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
            .frame(minHeight: 32)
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
