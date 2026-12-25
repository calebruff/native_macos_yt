import SwiftUI
import VelaCore
import VelaState

private struct SubscriptionsMetadataTaskKey: Equatable {
    let isAuthenticated: Bool
    let generation: UInt64
    let isBootstrapping: Bool
}

struct SubscriptionsView: View {
    @Bindable var appState: AppState

    var body: some View {
        Group {
            if !appState.isStartupLoading && !appState.auth.isAuthenticated && appState.selectedSubscriptionChannel == nil {
                SignInCalloutView(
                    title: "Подписки и каналы",
                    subtitle: "Войдите в аккаунт Google, чтобы просматривать общую ленту видео ваших подписок и переключаться между каналами.",
                    onSignIn: { appState.auth.isShowingLoginSheet = true }
                )
            } else {
                VStack(spacing: 0) {
                    if !appState.subscribedChannels.isEmpty {
                        ChannelAvatarStrip(
                            channels: appState.subscribedChannels,
                            selectedChannel: $appState.selectedSubscriptionChannel
                        )
                        Divider()
                    }

                    if let channel = appState.selectedSubscriptionChannel {
                        HStack(spacing: 10) {
                            AvatarImageView(url: channel.avatarURL, fallbackText: channel.title, size: 24)
                            Text(channel.title)
                                .font(.headline)
                            Spacer()
                            Button("Все подписки") {
                                appState.selectedSubscriptionChannel = nil
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 12)
                    }

                    let activeSource: FeedSource = appState.selectedSubscriptionChannel.map { .channel($0) } ?? .subscriptions
                    let store = appState.feedStore(for: activeSource)

                    VideoGridView(
                        store: store,
                        client: appState.innerTube,
                        emptyTitle: appState.selectedSubscriptionChannel == nil ? "Нет новых видео" : "На канале пока нет видео",
                        emptyDescription: "Попробуйте выбрать другой канал или обновить ленту.",
                        isExternallyLoading: appState.isStartupLoading,
                        openTabVideoIDs: appState.openVideoTabVideoIDs,
                        savedToWatchLaterVideoIDs: appState.watchLaterVideoIDs,
                        watchLaterError: appState.watchLaterActionError,
                        onDismissWatchLaterError: { appState.clearWatchLaterActionError() },
                        onSelectVideo: { appState.openVideo($0) },
                        onOpenChannel: { appState.openChannel($0) },
                        onWatchLater: { video in
                            Task { await appState.toggleWatchLater(videoId: video.id) }
                        },
                        onOpenInBackgroundTab: { appState.openVideoInBackgroundTab($0) }
                    )
                    .task(id: FeedTaskKey(
                        source: activeSource,
                        isAuthenticated: appState.auth.isAuthenticated,
                        generation: appState.sessionGeneration,
                        isBootstrapping: appState.isBootstrapping
                    )) {
                        guard (appState.auth.isAuthenticated || appState.selectedSubscriptionChannel != nil),
                              !appState.isBootstrapping else { return }
                        await appState.feedStore(for: activeSource).loadIfNeeded(using: appState.innerTube)
                    }
                }
            }
        }
        .task(id: SubscriptionsMetadataTaskKey(
            isAuthenticated: appState.auth.isAuthenticated,
            generation: appState.sessionGeneration,
            isBootstrapping: appState.isBootstrapping
        )) {
            guard appState.auth.isAuthenticated, !appState.isBootstrapping else { return }
            if appState.subscribedChannels.isEmpty {
                await appState.loadSidebarMetadata()
            }
        }
    }
}
