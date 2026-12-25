import SwiftUI
import VelaCore

struct ChannelAvatarStrip: View {
    private enum ScrollTarget: Hashable {
        case all
        case channel(String)
    }

    let channels: [ChannelSummary]
    @Binding var selectedChannel: ChannelSummary?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 10) {
                    allChannelsButton
                        .id(ScrollTarget.all)

                    ForEach(channels) { channel in
                        channelChip(channel)
                            .id(ScrollTarget.channel(channel.id))
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
            }
            .onAppear {
                if let id = selectedChannel?.id {
                    proxy.scrollTo(ScrollTarget.channel(id), anchor: .center)
                }
            }
            .onChange(of: selectedChannel?.id) { _, newChannelID in
                withAnimation(.easeOut(duration: 0.2)) {
                    if let newChannelID {
                        proxy.scrollTo(ScrollTarget.channel(newChannelID), anchor: .center)
                    } else {
                        proxy.scrollTo(ScrollTarget.all, anchor: .leading)
                    }
                }
            }
        }
    }

    private var allChannelsButton: some View {
        let isSelected = (selectedChannel == nil)
        return Button {
            withAnimation(.easeOut(duration: 0.15)) {
                selectedChannel = nil
            }
        } label: {
            VStack(spacing: 6) {
                ZStack {
                    Circle()
                        .fill(isSelected ? Color.primary.opacity(0.18) : Color.secondary.opacity(0.14))
                        .frame(width: 46, height: 46)
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(.primary)
                }
                .overlay(
                    Circle()
                        .strokeBorder(isSelected ? Color.primary.opacity(0.75) : .clear, lineWidth: 2)
                )

                Text("Все")
                    .font(.caption.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .lineLimit(1)
            }
            .frame(width: 68)
            .padding(.vertical, 6)
            .padding(.horizontal, 4)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(.quaternary.opacity(0.5))
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func channelChip(_ channel: ChannelSummary) -> some View {
        let isSelected = (selectedChannel?.id == channel.id)
        return Button {
            withAnimation(.easeOut(duration: 0.15)) {
                if isSelected {
                    selectedChannel = nil
                } else {
                    selectedChannel = channel
                }
            }
        } label: {
            VStack(spacing: 6) {
                ZStack(alignment: .bottomTrailing) {
                    AvatarImageView(url: channel.avatarURL, fallbackText: channel.title, size: 46)
                        .overlay(
                            Circle()
                                .strokeBorder(isSelected ? Color.primary.opacity(0.85) : .clear, lineWidth: 2.2)
                        )

                    if channel.isLive {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 11, height: 11)
                            .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
                    } else if channel.hasNewContent {
                        Circle()
                            .fill(Color.primary)
                            .frame(width: 10, height: 10)
                            .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
                    }
                }

                Text(channel.title)
                    .font(.caption.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(width: 76)
            .padding(.vertical, 6)
            .padding(.horizontal, 4)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(.quaternary.opacity(0.5))
                }
            }
            .help(channel.title)
        }
        .buttonStyle(.plain)
    }
}
