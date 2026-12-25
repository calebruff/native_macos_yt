import AppKit
import SwiftUI
import VelaCore

struct VideoCardView: View {
    let video: VideoItem
    var isOpenInTab: Bool = false
    var isSavedToWatchLater: Bool = false
    let onSelect: () -> Void
    let onOpenChannel: ((ChannelSummary) -> Void)?
    let onWatchLater: (() -> Void)?
    var onOpenInBackgroundTab: (() -> Void)? = nil

    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            thumbnailSection
            metadataSection
        }
        .contentShape(Rectangle())
        .overlay {
            if let onOpenInBackgroundTab {
                MiddleClickCaptureView(onMiddleClick: onOpenInBackgroundTab)
            }
        }
        .onTapGesture {
            if NSEvent.modifierFlags.contains(.command), let onOpenInBackgroundTab {
                onOpenInBackgroundTab()
            } else {
                onSelect()
            }
        }
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.14)) {
                isHovered = hovering
            }
        }
        .contextMenu {
            Button("Открыть видео", systemImage: "play.fill") {
                onSelect()
            }
            if isOpenInTab {
                Button("Перейти к вкладке", systemImage: "arrow.up.right.square") {
                    onSelect()
                }
            } else if let onOpenInBackgroundTab {
                Button("Открыть в новой вкладке", systemImage: "plus.rectangle.on.rectangle") {
                    onOpenInBackgroundTab()
                }
            }
            if let onWatchLater {
                Button(
                    isSavedToWatchLater ? "Удалить из «Смотреть позже»" : "Смотреть позже",
                    systemImage: isSavedToWatchLater ? "bookmark.slash" : "bookmark"
                ) {
                    onWatchLater()
                }
            }
            if let channelId = video.channelId, !video.channelName.isEmpty, let onOpenChannel {
                Button("Открыть канал «\(video.channelName)»", systemImage: "person.crop.circle") {
                    onOpenChannel(
                        ChannelSummary(
                            id: channelId,
                            title: video.channelName,
                            avatarURL: video.channelAvatarURL
                        )
                    )
                }
            }
            Divider()
            Button("Скопировать ссылку", systemImage: "link") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(video.watchURL.absoluteString, forType: .string)
            }
        }
    }

    private var thumbnailSection: some View {
        GeometryReader { proxy in
            ZStack(alignment: .bottomTrailing) {
                ThumbnailImageView(url: video.thumbnailURL)
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .clipped()

                if isOpenInTab && !isHovered {
                    VStack {
                        HStack {
                            Text("Во вкладке")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(Color.black.opacity(0.76))
                                )
                            Spacer()
                        }
                        Spacer()
                    }
                    .padding(8)
                }

                if isHovered, isOpenInTab || onOpenInBackgroundTab != nil {
                    VStack {
                        HStack {
                            Spacer()
                            if isOpenInTab {
                                Button {
                                    onSelect()
                                } label: {
                                    Label("Перейти к вкладке", systemImage: "arrow.up.right.square")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(
                                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                                .fill(Color.black.opacity(0.82))
                                        )
                                }
                                .buttonStyle(.plain)
                                .help("Перейти к открытой вкладке")
                            } else if let onOpenInBackgroundTab {
                                Button {
                                    onOpenInBackgroundTab()
                                } label: {
                                    Label("Вкладка", systemImage: "plus")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(
                                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                                .fill(Color.black.opacity(0.82))
                                        )
                                }
                                .buttonStyle(.plain)
                                .help("Открыть в фоновой вкладке (⌘+клик или СКМ)")
                            }
                        }
                        Spacer()
                    }
                    .padding(8)
                }

                if let duration = video.durationText, !duration.isEmpty {
                    Text(duration)
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(video.isLive ? Color.red.opacity(0.92) : Color.black.opacity(0.76))
                        )
                        .padding(8)
                }

                if let progress = video.watchedProgress, progress > 0.02 {
                    VStack {
                        Spacer()
                        GeometryReader { barGeo in
                            ZStack(alignment: .leading) {
                                Rectangle().fill(Color.white.opacity(0.25))
                                Rectangle()
                                    .fill(Color.red)
                                    .frame(width: barGeo.size.width * min(1.0, max(0.0, progress)))
                            }
                        }
                        .frame(height: 3)
                    }
                }
            }
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    isHovered ? Color.primary.opacity(0.22) : Color.primary.opacity(0.08),
                    lineWidth: isHovered ? 1.5 : 0.75
                )
        )
        .shadow(color: .black.opacity(isHovered ? 0.14 : 0.04), radius: isHovered ? 10 : 4, y: 2)
    }

    private var metadataSection: some View {
        HStack(alignment: .top, spacing: 10) {
            if video.channelAvatarURL != nil || !video.channelName.isEmpty {
                Button {
                    if let channelId = video.channelId, !channelId.isEmpty,
                       !video.channelName.isEmpty, let onOpenChannel {
                        onOpenChannel(
                            ChannelSummary(
                                id: channelId,
                                title: video.channelName,
                                avatarURL: video.channelAvatarURL
                            )
                        )
                    } else {
                        onSelect()
                    }
                } label: {
                    AvatarImageView(
                        url: video.channelAvatarURL,
                        fallbackText: video.channelName.isEmpty ? video.title : video.channelName,
                        size: 32
                    )
                }
                .buttonStyle(.plain)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(video.title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                if !video.channelName.isEmpty {
                    if let channelId = video.channelId, !channelId.isEmpty, let onOpenChannel {
                        Button {
                            onOpenChannel(
                                ChannelSummary(
                                    id: channelId,
                                    title: video.channelName,
                                    avatarURL: video.channelAvatarURL
                                )
                            )
                        } label: {
                            Text(video.channelName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .buttonStyle(.plain)
                        .help("Открыть канал «\(video.channelName)»")
                    } else {
                        Text(video.channelName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                if !video.metadataLine.isEmpty {
                    Text(video.metadataLine)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 2)
    }
}
