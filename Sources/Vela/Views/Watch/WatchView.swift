import AppKit
import SwiftUI
import VelaCore
import VelaPlayback

struct WatchView: View {
    let appState: AppState
    let route: WatchRoute

    @State private var store: WatchStore
    @State private var keyMonitor: Any?

    private static let playbackRates: [Double] = [0.75, 1.0, 1.25, 1.5, 2.0]

    init(appState: AppState, route: WatchRoute) {
        self.appState = appState
        self.route = route
        self._store = State(initialValue: WatchStore(video: route.video))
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
                    Text(error)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: 1120)
            .padding(.horizontal, 24)
            .padding(.vertical, 18)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle(store.details?.title ?? route.video.title)
        .task(id: route.video.id) {
            store = WatchStore(video: route.video)
            appState.playerEngine.load(
                videoId: route.video.id,
                title: route.video.title,
                channelName: route.video.channelName,
                startSeconds: route.startSeconds
            )
            await store.loadDetails(using: appState.innerTube)
        }
        .onAppear {
            installKeyboardMonitor()
        }
        .onDisappear {
            removeKeyboardMonitor()
        }
    }

    private var playerSection: some View {
        VStack(spacing: 10) {
            ZStack {
                VelaPlayerView(engine: appState.playerEngine)

                if case .error(let message) = appState.playerEngine.state {
                    VStack(spacing: 10) {
                        Text(message)
                            .font(.headline)
                            .foregroundStyle(.white)
                        Button("Открыть в веб-плеере") {
                            appState.playerEngine.switchToMinimalFallback()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(20)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.18), radius: 14, y: 4)

            compactControlsBar
        }
    }

    private var compactControlsBar: some View {
        HStack(spacing: 12) {
            Button {
                appState.playerEngine.togglePlayPause()
            } label: {
                Image(systemName: appState.playerEngine.state == .playing ? "pause.fill" : "play.fill")
                    .frame(width: 22)
            }
            .buttonStyle(.borderless)
            .help("Воспроизведение / Пауза (Space / K)")

            Button {
                appState.playerEngine.seekBy(-10)
            } label: {
                Image(systemName: "gobackward.10")
            }
            .buttonStyle(.borderless)
            .help("Назад на 10 сек (J)")

            Button {
                appState.playerEngine.seekBy(10)
            } label: {
                Image(systemName: "goforward.10")
            }
            .buttonStyle(.borderless)
            .help("Вперёд на 10 сек (L)")

            Button {
                appState.playerEngine.toggleMute()
            } label: {
                Image(systemName: appState.playerEngine.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
            }
            .buttonStyle(.borderless)
            .help("Звук (M)")

            if appState.playerEngine.duration > 0 {
                Text("\(formatTime(appState.playerEngine.currentTime)) / \(formatTime(appState.playerEngine.duration))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Menu {
                ForEach(Self.playbackRates, id: \.self) { rate in
                    Button {
                        appState.playerEngine.setPlaybackRate(rate)
                    } label: {
                        HStack {
                            Text("\(rate.formatted())×")
                            if abs(appState.playerEngine.playbackRate - rate) < 0.01 {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Text("\(appState.playerEngine.playbackRate.formatted())×")
                    .font(.caption.monospacedDigit().weight(.medium))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            if appState.playerEngine.mode == .embed {
                Button("Совместимый плеер") {
                    appState.playerEngine.switchToMinimalFallback()
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .foregroundStyle(.secondary)
                .help("Переключить на прямой плеер, если видео ограничивает встраивание")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .glassEffect(.regular, in: Capsule())
    }

    private var headerAndActionsSection: some View {
        let title = (store.details?.title.isEmpty == false ? store.details?.title : nil) ?? route.video.title
        let channelName = (store.details?.channelName.isEmpty == false ? store.details?.channelName : nil) ?? route.video.channelName
        let channelId = store.details?.channelId ?? route.video.channelId
        let avatarURL = store.details?.channelAvatarURL ?? route.video.channelAvatarURL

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
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(store.isSubscribed ? .secondary : .accentColor)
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
                    .tint(store.isLiked ? .accentColor : .primary)

                    Button {
                        Task { await store.toggleWatchLater(using: appState.innerTube) }
                    } label: {
                        Label(
                            store.isSavedToWatchLater ? "Сохранено" : "Смотреть позже",
                            systemImage: store.isSavedToWatchLater ? "bookmark.fill" : "bookmark"
                        )
                    }
                    .buttonStyle(.bordered)

                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(route.video.watchURL.absoluteString, forType: .string)
                    } label: {
                        Image(systemName: "link")
                    }
                    .buttonStyle(.bordered)
                    .help("Скопировать ссылку")

                    Button {
                        NSWorkspace.shared.open(route.video.watchURL)
                    } label: {
                        Image(systemName: "safari")
                    }
                    .buttonStyle(.bordered)
                    .help("Открыть в браузере")
                }
            }
        }
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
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
