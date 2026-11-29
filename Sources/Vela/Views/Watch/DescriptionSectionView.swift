import SwiftUI
import VelaCore

struct DescriptionSectionView: View {
    let details: WatchDetails
    let currentTime: TimeInterval
    let onSeek: (TimeInterval) -> Void

    @State private var isExpanded = false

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
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(details.chapters.enumerated()), id: \.element.id) { index, chapter in
                            let isCurrent = isCurrentChapter(index: index, chapters: details.chapters)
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

            if !details.descriptionText.isEmpty {
                Text(attributedDescription(from: details.descriptionText))
                    .font(.subheadline)
                    .lineSpacing(3)
                    .lineLimit(isExpanded ? nil : 4)
                    .tint(.primary)
                    .textSelection(.enabled)
                    .environment(\.openURL, OpenURLAction { url in
                        if url.scheme == "vela-seek",
                           let host = url.host,
                           let seconds = Double(host) {
                            onSeek(seconds)
                            return .handled
                        }
                        return .systemAction
                    })
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if !isExpanded {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                isExpanded = true
                            }
                        }
                    }
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.secondary.opacity(0.08))
        )
    }

    private func isCurrentChapter(index: Int, chapters: [VideoChapter]) -> Bool {
        let start = chapters[index].startSeconds
        let nextStart = (index + 1 < chapters.count) ? chapters[index + 1].startSeconds : .infinity
        return currentTime >= start && currentTime < nextStart
    }

    private func attributedDescription(from raw: String) -> AttributedString {
        var result = AttributedString(raw)

        // Link HTTP(S) URLs
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            let nsRange = NSRange(raw.startIndex..<raw.endIndex, in: raw)
            for match in detector.matches(in: raw, range: nsRange) {
                if let url = match.url,
                   let range = Range(match.range, in: raw),
                   let attrRange = Range(range, in: result) {
                    result[attrRange].link = url
                    result[attrRange].foregroundColor = .primary
                    result[attrRange].underlineStyle = .single
                }
            }
        }

        // Link video timestamps like 01:23 or 1:05:10
        if let tsRegex = try? NSRegularExpression(pattern: #"\b(?:(\d{1,2}):)?(\d{1,2}):(\d{2})\b"#) {
            let nsRange = NSRange(raw.startIndex..<raw.endIndex, in: raw)
            for match in tsRegex.matches(in: raw, range: nsRange) {
                guard let fullRange = Range(match.range, in: raw),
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
