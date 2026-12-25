import AppKit
import SwiftUI
import VelaCore
import VelaPlayback
import VelaState

@MainActor
private final class WatchKeyboardMonitor {
    private var monitor: Any?

    func install(appState: AppState, tabID: UUID) {
        remove()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak appState] event in
            guard let appState,
                  appState.activeVideoTabID == tabID,
                  !appState.auth.isShowingLoginSheet,
                  !appState.updater.isShowingSheet,
                  let window = event.window,
                  window === NSApp.mainWindow,
                  window.isKeyWindow,
                  window.attachedSheet == nil,
                  event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
                return event
            }
            if let responder = window.firstResponder {
                if responder is NSTextView || responder is NSTextField {
                    return event
                }
                let className = String(describing: type(of: responder))
                if className.contains("WK") {
                    return event
                }
            }
            let isLoaded = appState.isTabLoadedInPlayer(tabID)
            switch event.keyCode {
            case 49, 40: // Space, K
                if isLoaded {
                    appState.playerEngine.togglePlayPause()
                } else {
                    appState.activatePlayback(for: tabID)
                }
                return nil
            case 38: // J
                guard isLoaded else { return event }
                appState.playerEngine.seekBy(-10)
                return nil
            case 37: // L
                guard isLoaded else { return event }
                appState.playerEngine.seekBy(10)
                return nil
            case 46: // M
                guard isLoaded else { return event }
                appState.playerEngine.toggleMute()
                return nil
            default:
                return event
            }
        }
    }

    func remove() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    isolated deinit {
        remove()
    }
}

struct WatchView: View {
    let appState: AppState
    let tab: VideoTab

    @State private var store: WatchStore?
    @State private var keyMonitor = WatchKeyboardMonitor()

    init(appState: AppState, tab: VideoTab, store: WatchStore? = nil) {
        self.appState = appState
        self.tab = tab
        self._store = State(initialValue: store)
    }

    private var activeStore: WatchStore? {
        store ?? appState.existingWatchStore(for: tab.id)
    }

    private func resolvedStore() -> WatchStore {
        if let store, store.activeVideoId == tab.video.id {
            return store
        }
        let resolved = appState.watchStore(for: tab)
        store = resolved
        return resolved
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                playerSection
                headerAndActionsSection

                if let currentStore = activeStore, let details = currentStore.details {
                    if let error = currentStore.detailsError {
                        HStack(spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                            Spacer()
                            Button("Повторить") {
                                Task { await currentStore.reload(using: appState.innerTube) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                    }

                    DescriptionSectionView(
                        details: details,
                        tabID: tab.id,
                        fallbackCurrentTime: tab.session.currentTime,
                        appState: appState,
                        onSeek: { seconds in
                            appState.seekInTab(tab.id, to: seconds)
                        }
                    )

                    Divider()
                        .padding(.vertical, 4)

                    CommentsSectionView(
                        store: currentStore,
                        client: appState.innerTube,
                        commentsCountText: details.commentsCountText
                    )
                } else if activeStore == nil || activeStore?.isLoadingDetails == true {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Загрузка описания и комментариев…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 12)
                } else if let currentStore = activeStore, let error = currentStore.detailsError {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(error)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Button("Повторить") {
                            Task { await currentStore.loadDetails(using: appState.innerTube) }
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
        .task(id: "\(tab.id.uuidString)-\(tab.video.id)") {
            let resolved = appState.watchStore(for: tab)
            store = resolved
            if resolved.details == nil {
                await resolved.loadDetails(using: appState.innerTube)
            }
        }
        .onChange(of: tab.video.id) { _, _ in
            store = appState.watchStore(for: tab)
        }
        .onChange(of: appState.playerEngine.currentVideoId) { _, newVideoId in
            guard appState.isTabLoadedInPlayer(tab.id),
                  let newVideoId,
                  !newVideoId.isEmpty else {
                return
            }
            let currentStore = resolvedStore()
            guard newVideoId != currentStore.activeVideoId else { return }
            Task {
                await currentStore.syncToVideo(videoId: newVideoId, using: appState.innerTube)
            }
        }
        .onChange(of: activeStore?.details) { _, details in
            guard let currentStore = activeStore, let details else { return }
            appState.updateVideoTabMetadata(
                tabID: tab.id,
                videoId: details.videoId,
                title: details.title,
                channelName: currentStore.activeChannelName,
                channelId: currentStore.activeChannelId,
                channelAvatarURL: currentStore.activeChannelAvatarURL
            )
            if appState.isTabLoadedInPlayer(tab.id) {
                appState.playerEngine.updateNowPlayingMetadata(
                    videoId: details.videoId,
                    title: details.title,
                    channelName: details.channelName
                )
            }
        }
        .onChange(of: appState.watchRefreshID) { _, _ in
            guard appState.activeVideoTabID == tab.id else { return }
            let currentStore = resolvedStore()
            Task {
                await currentStore.reload(using: appState.innerTube)
                if appState.isTabLoadedInPlayer(tab.id), case .error = appState.playerEngine.state {
                    appState.reloadPlayback(for: tab.id)
                }
            }
        }
        .onAppear {
            keyMonitor.install(appState: appState, tabID: tab.id)
        }
        .onChange(of: tab.id) { _, newID in
            keyMonitor.install(appState: appState, tabID: newID)
        }
        .onDisappear {
            keyMonitor.remove()
        }
    }

    @ViewBuilder
    private var playerSection: some View {
        let isLoadedInPlayer = appState.isTabLoadedInPlayer(tab.id)
        let isPiPForThisTab = appState.isTabInPictureInPicture(tab.id)

        ZStack {
            if isLoadedInPlayer && isPiPForThisTab {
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
            } else if isLoadedInPlayer {
                if let embedEngine = appState.embedPlayerEngine {
                    VelaPlayerView(engine: embedEngine)
                } else {
                    Color.black
                }

                if case .error(let message) = appState.playerEngine.state {
                    VStack(spacing: 10) {
                        Text(message)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.center)
                        Button("Перезагрузить плеер") {
                            appState.reloadPlayback(for: tab.id)
                        }
                        .buttonStyle(.bordered)
                        .tint(.primary)
                    }
                    .padding(20)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            } else {
                unloadedPlayerPreviewSection
            }
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .frame(maxWidth: .infinity)
    }

    private var unloadedPlayerPreviewSection: some View {
        let savedTime = tab.session.currentTime
        let duration = tab.session.duration
        let progress = duration > 0 ? min(1.0, max(0.0, savedTime / duration)) : 0
        let posterURL = tab.video.thumbnailURL ?? URL(string: "https://i.ytimg.com/vi/\(tab.video.id)/hqdefault.jpg")
        let hasParallelLiveTab = (appState.activePlayerTabID != nil && appState.activePlayerTabID != tab.id)

        return Button {
            appState.activatePlayback(for: tab.id)
        } label: {
            ZStack {
                ThumbnailImageView(url: posterURL, maxPixelSize: 1120)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()

                LinearGradient(
                    colors: [Color.black.opacity(0.28), Color.black.opacity(0.68)],
                    startPoint: .top,
                    endPoint: .bottom
                )

                VStack(spacing: 12) {
                    HStack(spacing: 8) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 15, weight: .bold))
                        Text(savedTime >= 2 ? "Продолжить с \(VideoTab.formatTimestamp(savedTime))" : "Смотреть видео")
                            .font(.headline)
                    }
                    .foregroundStyle(.black)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 11)
                    .background(Capsule().fill(Color.white.opacity(0.95)))
                    .shadow(color: .black.opacity(0.35), radius: 10, y: 4)

                    if abs(tab.session.playbackRate - 1.0) > 0.01 || tab.session.isMuted {
                        HStack(spacing: 8) {
                            if abs(tab.session.playbackRate - 1.0) > 0.01 {
                                Text(String(format: "%.2gx", tab.session.playbackRate))
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Capsule().fill(Color.black.opacity(0.62)))
                            }
                            if tab.session.isMuted {
                                Label("Без звука", systemImage: "speaker.slash.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Capsule().fill(Color.black.opacity(0.62)))
                            }
                        }
                    }

                    if hasParallelLiveTab {
                        Text("Другая вкладка сейчас активна — при запуске её позиция сохранится")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.84))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Color.black.opacity(0.5)))
                    }
                }
                .padding()

                if progress > 0.01 {
                    VStack {
                        Spacer()
                        GeometryReader { barGeo in
                            ZStack(alignment: .leading) {
                                Rectangle().fill(Color.white.opacity(0.25))
                                Rectangle()
                                    .fill(Color.red)
                                    .frame(width: barGeo.size.width * progress)
                            }
                        }
                        .frame(height: 4)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var headerAndActionsSection: some View {
        let currentStore = activeStore
        let isInitialVideo = (currentStore?.activeVideoId ?? tab.video.id) == tab.video.id
        let activeTitle = currentStore?.activeVideoTitle ?? tab.video.title
        let title = (currentStore?.details?.title.isEmpty == false ? currentStore?.details?.title : nil)
            ?? (activeTitle.isEmpty ? (isInitialVideo ? tab.video.title : "Загрузка…") : activeTitle)
        let channelName = currentStore?.activeChannelName ?? tab.video.channelName
        let channelId = currentStore?.activeChannelId ?? tab.video.channelId
        let avatarURL = currentStore?.activeChannelAvatarURL ?? tab.video.channelAvatarURL
        let isSubscribed = currentStore?.isSubscribed ?? false
        let isLiked = currentStore?.isLiked ?? false
        let isSavedToWatchLater = currentStore?.isSavedToWatchLater ?? appState.isVideoInWatchLater(tab.video.id)
        let watchURL = currentStore?.currentWatchURL ?? tab.video.watchURL
        let isLoadedInPlayer = appState.isTabLoadedInPlayer(tab.id)
        let isPiPForThisTab = appState.isTabInPictureInPicture(tab.id)
        let currentMode = isLoadedInPlayer ? appState.playerEngine.mode : tab.session.mode

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                Text(title)
                    .font(.title2.weight(.semibold))
                    .textSelection(.enabled)

                if currentStore?.isLoadingDetails == true && currentStore?.details != nil {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Обновление сведений о видео")
                }
            }

            if let message = currentStore?.actionMessage {
                HStack(spacing: 8) {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !appState.auth.isAuthenticated {
                        Button("Войти") {
                            appState.auth.isShowingLoginSheet = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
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
                            if let subs = currentStore?.details?.subscriberCountText, !subs.isEmpty {
                                Text(subs)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .buttonStyle(.plain)
                .disabled(channelId == nil || channelName.isEmpty)

                if channelId != nil {
                    Button {
                        let targetStore = resolvedStore()
                        Task { await targetStore.toggleSubscribe(using: appState.innerTube) }
                    } label: {
                        Text(isSubscribed ? "Вы подписаны" : "Подписаться")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(isSubscribed ? Color.primary : Color(nsColor: .windowBackgroundColor))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 7)
                            .background(
                                Capsule().fill(
                                    isSubscribed ? Color.primary.opacity(0.14) : Color.primary
                                )
                            )
                    }
                    .buttonStyle(.plain)
                    .clipShape(Capsule())
                    .disabled(currentStore?.isUpdatingSubscription == true)
                    .accessibilityLabel(isSubscribed ? "Отписаться от канала" : "Подписаться на канал")
                }

                Spacer()

                HStack(spacing: 8) {
                    Button {
                        let targetStore = resolvedStore()
                        Task { await targetStore.toggleLike(using: appState.innerTube) }
                    } label: {
                        Label(
                            currentStore?.likeCountText ?? "Нравится",
                            systemImage: isLiked ? "hand.thumbsup.fill" : "hand.thumbsup"
                        )
                    }
                    .buttonStyle(.bordered)
                    .tint(.primary)
                    .disabled(currentStore?.isUpdatingLike == true)
                    .accessibilityLabel(isLiked ? "Убрать отметку «Нравится»" : "Отметить «Нравится»")

                    Button {
                        let targetStore = resolvedStore()
                        Task { await targetStore.toggleWatchLater(using: appState.innerTube) }
                    } label: {
                        Label(
                            isSavedToWatchLater ? "Сохранено" : "Смотреть позже",
                            systemImage: isSavedToWatchLater ? "bookmark.fill" : "bookmark"
                        )
                    }
                    .buttonStyle(.bordered)
                    .tint(.primary)
                    .disabled(currentStore?.isUpdatingWatchLater == true)
                    .accessibilityLabel(isSavedToWatchLater ? "Удалить из «Смотреть позже»" : "Добавить в «Смотреть позже»")

                    Button {
                        appState.togglePictureInPicture(for: tab.id)
                    } label: {
                        Label(
                            isPiPForThisTab ? "Вернуть" : "PiP",
                            systemImage: isPiPForThisTab ? "pip.exit" : "pip.enter"
                        )
                    }
                    .buttonStyle(.bordered)
                    .tint(.primary)
                    .help("Картинка в картинке (⇧⌘P)")

                    Menu {
                        Button(
                            isPiPForThisTab
                                ? "Вернуть из «Картинки в картинке»"
                                : "Картинка в картинке",
                            systemImage: isPiPForThisTab ? "pip.exit" : "pip.enter"
                        ) {
                            appState.togglePictureInPicture(for: tab.id)
                        }
                        Divider()
                        Button("Перезагрузить плеер", systemImage: "arrow.clockwise") {
                            appState.reloadPlayback(for: tab.id)
                        }
                        Toggle(
                            "Блокировка рекламы",
                            isOn: Binding(
                                get: { appState.isAdBlockEnabled },
                                set: { appState.setAdBlockEnabled($0) }
                            )
                        )
                        if currentMode == .minimalFallback {
                            Button("Режим embed", systemImage: "rectangle.inset.filled") {
                                appState.activatePlayback(for: tab.id, preferredMode: .embed)
                            }
                        } else {
                            Button("Основной плеер", systemImage: "play.tv") {
                                appState.activatePlayback(for: tab.id, preferredMode: .minimalFallback)
                            }
                        }
                        Divider()
                        Button("Скопировать ссылку", systemImage: "link") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(watchURL.absoluteString, forType: .string)
                        }
                        Button("Открыть в браузере", systemImage: "safari") {
                            NSWorkspace.shared.open(watchURL)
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
}
