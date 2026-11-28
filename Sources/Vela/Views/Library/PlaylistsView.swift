import SwiftUI
import VelaCore
import VelaState

struct PlaylistsView: View {
    let appState: AppState

    private let columns = [
        GridItem(.adaptive(minimum: 275, maximum: 360), spacing: 18, alignment: .top)
    ]

    var body: some View {
        Group {
            if !appState.auth.isAuthenticated {
                SignInCalloutView(
                    title: "Личные плейлисты",
                    subtitle: "Войдите в аккаунт Google, чтобы просматривать ваши плейлисты и последние добавленные видео.",
                    onSignIn: { appState.auth.isShowingLoginSheet = true }
                )
            } else if appState.isLoadingPlaylists && appState.userPlaylists.isEmpty {
                skeletonGrid
            } else if appState.userPlaylists.isEmpty {
                ContentUnavailableView(
                    "Плейлистов пока нет",
                    systemImage: "rectangle.stack",
                    description: Text("Созданные вами плейлисты появятся здесь.")
                )
                .frame(maxWidth: .infinity, minHeight: 360)
                .padding()
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 24) {
                        ForEach(appState.userPlaylists) { playlist in
                            PlaylistCardView(playlist: playlist) {
                                appState.openPlaylist(playlist)
                            }
                            .task(id: playlist.id) {
                                await appState.loadLatestThumbnailIfNeeded(for: playlist)
                            }
                        }
                    }
                    .padding(20)
                }
            }
        }
        .navigationTitle("Плейлисты")
        .task(id: appState.auth.isAuthenticated) {
            if appState.auth.isAuthenticated && appState.userPlaylists.isEmpty {
                await appState.refreshPlaylists()
            }
        }
    }

    private var skeletonGrid: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 24) {
                ForEach(0..<8, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 10) {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.secondary.opacity(0.14))
                            .aspectRatio(16.0 / 9.0, contentMode: .fit)
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.secondary.opacity(0.16))
                            .frame(width: 180, height: 14)
                    }
                }
            }
            .padding(20)
            .redacted(reason: .placeholder)
        }
    }
}

private struct PlaylistCardView: View {
    let playlist: PlaylistSummary
    let onSelect: () -> Void

    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack(alignment: .top) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.secondary.opacity(0.22))
                    .frame(height: 16)
                    .padding(.horizontal, 14)
                    .offset(y: -6)

                ZStack(alignment: .bottomTrailing) {
                    Group {
                        if let thumbURL = playlist.thumbnailURL {
                            ThumbnailImageView(url: thumbURL, maxPixelSize: 640)
                        } else {
                            ZStack {
                                Rectangle()
                                    .fill(Color.secondary.opacity(0.16))
                                Image(systemName: "rectangle.stack.badge.play")
                                    .font(.system(size: 30, weight: .light))
                                    .foregroundStyle(.secondary)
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

                    HStack(spacing: 4) {
                        Image(systemName: "list.bullet.rectangle")
                        if let count = playlist.videoCountText, !count.isEmpty {
                            Text(count)
                        } else {
                            Text("Плейлист")
                        }
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.black.opacity(0.76))
                    )
                    .padding(8)
                }
            }
            .padding(.top, 6)

            VStack(alignment: .leading, spacing: 3) {
                Text(playlist.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                if let count = playlist.videoCountText, !count.isEmpty {
                    Text(count)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 2)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            onSelect()
        }
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.14)) {
                isHovered = hovering
            }
        }
    }
}
