import SwiftUI
import VelaCore
import VelaState

struct DescriptionSectionView: View {
    let details: WatchDetails
    let tabID: UUID
    let fallbackCurrentTime: TimeInterval
    let appState: AppState
    let onSeek: (TimeInterval) -> Void

    @State private var isExpanded = false
    @State private var cachedDescription: AttributedString?
    @State private var cachedDescriptionSource: String?

    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static let timestampRegex = try? NSRegularExpression(pattern: #"\b(?:(\d{1,2}):)?(\d{1,2}):(\d{2})\b"#)

    init(
        details: WatchDetails,
        tabID: UUID,
        fallbackCurrentTime: TimeInterval,
        appState: AppState,
        onSeek: @escaping (TimeInterval) -> Void
    ) {
        self.details = details
        self.tabID = tabID
        self.fallbackCurrentTime = fallbackCurrentTime
        self.appState = appState
        self.onSeek = onSeek
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                if let views = details.viewsText, !views.isEmpty {
                    Text(views)
                        .fontWeight(.semibold)
                }
                if let date = details.publishedText, !date.isEmpty {
                    Text("• \(date)")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if !details.descriptionText.isEmpty {
                    Button(isExpanded ? "Свернуть" : "Развернуть") {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            isExpanded.toggle()
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                }
            }
            .font(.subheadline)

            if !details.chapters.isEmpty {
                WatchChaptersStripView(
                    chapters: details.chapters,
                    tabID: tabID,
                    fallbackCurrentTime: fallbackCurrentTime,
                    appState: appState,
                    onSeek: onSeek
                )
            }

            if !details.descriptionText.isEmpty {
                Text(cachedDescription ?? AttributedString(details.descriptionText))
                    .font(.subheadline)
                    .lineSpacing(3)
                    .lineLimit(isExpanded ? nil : 4)
                    .tint(.primary)
                    .textSelection(.enabled)
                    .environment(\.openURL, OpenURLAction { url in
                        let scheme = url.scheme?.lowercased()
                        if scheme == "vela-seek",
                           let host = url.host,
                           let seconds = Double(host),
                           seconds.isFinite,
                           seconds >= 0 {
                            onSeek(seconds)
                            return .handled
                        }
                        if Self.isAllowedExternalURL(url) {
                            return .systemAction
                        }
                        return .discarded
                    })
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .onAppear {
            updateCachedDescriptionIfNeeded(for: details.descriptionText)
        }
        .onChange(of: details.videoId) { _, _ in
            isExpanded = false
        }
        .onChange(of: details.descriptionText) { _, newText in
            updateCachedDescriptionIfNeeded(for: newText)
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.secondary.opacity(0.08))
        )
    }

    private func updateCachedDescriptionIfNeeded(for raw: String) {
        guard cachedDescriptionSource != raw else { return }
        cachedDescriptionSource = raw
        cachedDescription = Self.attributedDescription(from: raw)
    }

    static func isAllowedExternalURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    static func attributedDescription(from raw: String) -> AttributedString {
        var result = AttributedString(raw)
        var linkedRanges: [Range<String.Index>] = []

        // Link HTTP(S) URLs only
        if let detector = linkDetector {
            let nsRange = NSRange(raw.startIndex..<raw.endIndex, in: raw)
            for match in detector.matches(in: raw, range: nsRange) {
                guard let url = match.url,
                      let range = Range(match.range, in: raw) else {
                    continue
                }
                linkedRanges.append(range)
                guard isAllowedExternalURL(url),
                      let attrRange = Range(range, in: result) else {
                    continue
                }
                result[attrRange].link = url
                result[attrRange].foregroundColor = .primary
                result[attrRange].underlineStyle = .single
            }
        }

        // Link video timestamps like 01:23 or 1:05:10, skipping ranges overlapping any URL
        if let tsRegex = timestampRegex {
            let nsRange = NSRange(raw.startIndex..<raw.endIndex, in: raw)
            for match in tsRegex.matches(in: raw, range: nsRange) {
                guard let fullRange = Range(match.range, in: raw),
                      !linkedRanges.contains(where: { $0.overlaps(fullRange) }),
                      let attrRange = Range(fullRange, in: result) else {
                    continue
                }
                let matchedText = String(raw[fullRange])
                if let seconds = InnerTubeParsers.parseTimestampSeconds(matchedText),
                   let seekURL = URL(string: "vela-seek://\(Int(seconds))") {
                    result[attrRange].link = seekURL
                    result[attrRange].foregroundColor = .primary
                    result[attrRange].underlineStyle = .single
                }
            }
        }

        return result
    }
}

private struct WatchChaptersStripView: View {
    let chapters: [VideoChapter]
    let tabID: UUID
    let fallbackCurrentTime: TimeInterval
    let appState: AppState
    let onSeek: (TimeInterval) -> Void

    private var currentTime: TimeInterval {
        appState.isTabLoadedInPlayer(tabID) ? appState.playerEngine.currentTime : fallbackCurrentTime
    }

    var body: some View {
        let playbackTime = currentTime
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(chapters.enumerated()), id: \.element.id) { index, chapter in
                    let isCurrent = isCurrentChapter(index: index, playbackTime: playbackTime)
                    Button {
                        onSeek(chapter.startSeconds)
                    } label: {
                        HStack(spacing: 6) {
                            Text(chapter.timeText)
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .foregroundStyle(isCurrent ? Color.primary : .secondary)
                            Text(chapter.title)
                                .font(.caption.weight(isCurrent ? .semibold : .regular))
                                .foregroundStyle(isCurrent ? Color.primary : .secondary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            Capsule()
                                .fill(isCurrent ? Color.primary.opacity(0.2) : Color.secondary.opacity(0.12))
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(isCurrent ? Color.primary.opacity(0.6) : .clear, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func isCurrentChapter(index: Int, playbackTime: TimeInterval) -> Bool {
        let start = chapters[index].startSeconds
        let nextStart = (index + 1 < chapters.count) ? chapters[index + 1].startSeconds : .infinity
        return playbackTime >= start && playbackTime < nextStart
    }
}
