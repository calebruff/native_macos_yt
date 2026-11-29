import AppKit
import SwiftUI
import VelaCore
import VelaPlayback
import VelaState

struct WatchView: View {
    let appState: AppState
    let route: WatchRoute

    @State private var store: WatchStore
    @State private var keyMonitor: Any?

    init(appState: AppState, route: WatchRoute) {
        self.appState = appState
        self.route = route
        self._store = State(initialValue: appState.makeWatchStore(for: route.video))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                playerSection
                headerAndActionsSection

                if let details = store.details {
                    DescriptionSectionView(
                        details: details,
                        currentTime: appState.playerEngine.currentTime,
                        onSeek: { seconds in
                            appState.playerEngine.seek(to: seconds)
                        }
                    )

                    Divider()
                        .padding(.vertical, 4)

                    CommentsSectionView(
                        store: store,
                        client: appState.innerTube,
                        commentsCountText: details.commentsCountText
                    )
                } else if store.isLoadingDetails {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Загрузка описания и комментариев…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 12)
                } else if let error = store.detailsError {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(error)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Button("Повторить") {
                            Task { await store.loadDetails(using: appState.innerTube) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(.vertical, 8)
                }
            }
            .frame(maxWidth: 1120)
            .padding(.horizontal, 24)
            .padding(.vertical, 18)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle(store.details?.title ?? (store.activeVideoTitle.isEmpty ? route.video.title : store.activeVideoTitle))
        .task(id: route.video.id) {
            store = appState.makeWatchStore(for: route.video)
            appState.playerEngine.load(
                videoId: route.video.id,
                title: route.video.title,
                channelName: route.video.channelName,
                startSeconds: route.startSeconds
            )
            await store.loadDetails(using: appState.innerTube)
        }
        .onChange(of: appState.playerEngine.currentVideoId) { _, newVideoId in
            guard let newVideoId, !newVideoId.isEmpty, newVideoId != store.activeVideoId else {
                return
            }
            Task {
                await store.syncToVideo(videoId: newVideoId, using: appState.innerTube)
            }
        }
        .onChange(of: store.details) { _, details in
            guard let details else { return }
            appState.playerEngine.updateNowPlayingMetadata(
                videoId: details.videoId,
                title: details.title,
                channelName: details.channelName
            )
        }
        .onChange(of: appState.watchRefreshID) { _, _ in
            Task {
                await store.reload(using: appState.innerTube)
                if case .error = appState.playerEngine.state {
                    let isInitialVideo = (store.activeVideoId == route.video.id)
                    appState.playerEngine.load(
                        videoId: store.activeVideoId,
                        title: store.activeVideoTitle,
                        channelName: store.activeChannelName,
                        startSeconds: isInitialVideo ? route.startSeconds : 0
                    )
                }
            }
        }
        .onAppear {
            installKeyboardMonitor()
        }
        .onDisappear {
            removeKeyboardMonitor()
        }
    }

    private var playerSection: some View {
        ZStack {
            if appState.playerEngine.isPictureInPictureActive {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.black.opacity(0.92))
                    .overlay(
                        VStack(spacing: 12) {
                            Image(systemName: "pip.fill")
                                .font(.system(size: 32, weight: .light))
                                .foregroundStyle(.white.opacity(0.9))
                            Text("Воспроизводится в «Картинке в картинке»")
                                .font(.headline)
                                .foregroundStyle(.white.opacity(0.9))
                            Button {
                                appState.restoreFromPictureInPicture()
                            } label: {
                                Text("Вернуть в окно")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 7)
                                    .background(Capsule().fill(Color.white))
                            }
                            .buttonStyle(.plain)
                        }
                    )
            } else if let embedEngine = appState.embedPlayerEngine {
                VelaPlayerView(engine: embedEngine)
            } else {
                Color.black
            }

            if !appState.playerEngine.isPictureInPictureActive,
               case .error(let message) = appState.playerEngine.state {
                VStack(spacing: 10) {
                    Text(message)
                        .font(.headline)
                        .foregroundStyle(.white)
                    Button("Перезагрузить плеер") {
                        appState.playerEngine.switchToMinimalFallback()
                    }
                    .buttonStyle(.bordered)
                    .tint(.primary)
                }
                .padding(20)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .frame(maxWidth: .infinity)
    }

    private var headerAndActionsSection: some View {
        let isInitialVideo = (store.activeVideoId == route.video.id)
        let title = (store.details?.title.isEmpty == false ? store.details?.title : nil)
            ?? (store.activeVideoTitle.isEmpty ? (isInitialVideo ? route.video.title : "Загрузка…") : store.activeVideoTitle)
        let channelName = (store.details?.channelName.isEmpty == false ? store.details?.channelName : nil)
            ?? (store.activeChannelName.isEmpty ? (isInitialVideo ? route.video.channelName : "") : store.activeChannelName)
        let channelId = store.details?.channelId ?? (isInitialVideo ? route.video.channelId : nil)
        let avatarURL = store.details?.channelAvatarURL ?? (isInitialVideo ? route.video.channelAvatarURL : nil)

        return VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.title2.weight(.semibold))
                .textSelection(.enabled)

            if let message = store.actionMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 12) {
                Button {
                    if let channelId, !channelName.isEmpty {
                        appState.openChannel(
                            ChannelSummary(id: channelId, title: channelName, avatarURL: avatarURL)
                        )
                    }
                } label: {
                    HStack(spacing: 10) {
                        AvatarImageView(url: avatarURL, fallbackText: channelName, size: 38)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(channelName)
                                .font(.headline)
                                .foregroundStyle(.primary)
                            if let subs = store.details?.subscriberCountText, !subs.isEmpty {
                                Text(subs)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .buttonStyle(.plain)

                if channelId != nil {
                    Button {
                        Task { await store.toggleSubscribe(using: appState.innerTube) }
                    } label: {
                        Text(store.isSubscribed ? "Вы подписаны" : "Подписаться")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(store.isSubscribed ? Color.primary : Color(nsColor: .windowBackgroundColor))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 7)
                            .background(
                                Capsule().fill(
                                    store.isSubscribed ? Color.primary.opacity(0.14) : Color.primary
                                )
                            )
                    }
                    .buttonStyle(.plain)
                    .clipShape(Capsule())
                }

                Spacer()

                HStack(spacing: 8) {
                    Button {
                        Task { await store.toggleLike(using: appState.innerTube) }
                    } label: {
                        Label(
                            store.likeCountText ?? "Нравится",
                            systemImage: store.isLiked ? "hand.thumbsup.fill" : "hand.thumbsup"
                        )
                    }
                    .buttonStyle(.bordered)
                    .tint(.primary)

                    Button {
                        Task { await store.toggleWatchLater(using: appState.innerTube) }
                    } label: {
                        Label(
                            store.isSavedToWatchLater ? "Сохранено" : "Смотреть позже",
                            systemImage: store.isSavedToWatchLater ? "bookmark.fill" : "bookmark"
                        )
                    }
                    .buttonStyle(.bordered)
                    .tint(.primary)

                    Button {
                        appState.togglePictureInPicture()
                    } label: {
                        Label(
                            appState.playerEngine.isPictureInPictureActive ? "Вернуть" : "PiP",
                            systemImage: appState.playerEngine.isPictureInPictureActive ? "pip.exit" : "pip.enter"
                        )
                    }
                    .buttonStyle(.bordered)
                    .tint(.primary)
                    .help("Картинка в картинке (⇧⌘P)")

                    Menu {
                        Button(
                            appState.playerEngine.isPictureInPictureActive
                                ? "Вернуть из «Картинки в картинке»"
                                : "Картинка в картинке",
                            systemImage: appState.playerEngine.isPictureInPictureActive ? "pip.exit" : "pip.enter"
                        ) {
                            appState.togglePictureInPicture()
                        }
                        Divider()
                        Button("Перезагрузить плеер", systemImage: "arrow.clockwise") {
                            appState.playerEngine.switchToMinimalFallback()
                        }
                        if appState.playerEngine.mode == .minimalFallback {
                            Button("Режим embed", systemImage: "rectangle.inset.filled") {
                                appState.playerEngine.switchToEmbedMode()
                            }
                        } else {
                            Button("Основной плеер", systemImage: "play.tv") {
                                appState.playerEngine.switchToMinimalFallback()
                            }
                        }
                        Divider()
                        Button("Скопировать ссылку", systemImage: "link") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(store.currentWatchURL.absoluteString, forType: .string)
                        }
                        Button("Открыть в браузере", systemImage: "safari") {
                            NSWorkspace.shared.open(store.currentWatchURL)
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .foregroundStyle(.primary)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }
        }
    }

    private func installKeyboardMonitor() {
        removeKeyboardMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak engine = appState.playerEngine] event in
            guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
                return event
            }
            if let responder = NSApp.keyWindow?.firstResponder {
                if responder is NSTextView || responder is NSTextField {
                    return event
                }
                let className = String(describing: type(of: responder))
                if className.contains("WK") {
                    return event
                }
            }
            guard let chars = event.charactersIgnoringModifiers?.lowercased() else {
                return event
            }
            switch chars {
            case " ", "k":
                engine?.togglePlayPause()
                return nil
            case "j":
                engine?.seekBy(-10)
                return nil
            case "l":
                engine?.seekBy(10)
                return nil
            case "m":
                engine?.toggleMute()
                return nil
            default:
                return event
            }
        }
    }

    private func removeKeyboardMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }
}
