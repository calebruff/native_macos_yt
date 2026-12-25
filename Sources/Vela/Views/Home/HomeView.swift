import SwiftUI
import VelaCore
import VelaState

struct HomeView: View {
    let appState: AppState

    var body: some View {
        let store = appState.feedStore(for: .home)
        let isStartupLoading = appState.isBootstrapping || (appState.auth.isCheckingSession && !appState.auth.isAuthenticated)

        Group {
            if !isStartupLoading && !appState.auth.isAuthenticated && store.items.isEmpty && !store.isLoading {
                SignInCalloutView(
                    title: "Персональная лента YouTube",
                    subtitle: "Войдите в аккаунт Google, чтобы видеть только рекомендации видео из вашей истории и подписок — без Shorts, постов сообщества и лишних рекомендаций.",
                    onSignIn: { appState.auth.isShowingLoginSheet = true }
                )
            } else {
                VideoGridView(
                    store: store,
                    client: appState.innerTube,
                    emptyTitle: "Лента пока пуста",
                    emptyDescription: "Нажмите «Обновить» или воспользуйтесь поиском сверху.",
                    isExternallyLoading: isStartupLoading,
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
            }
        }
        .task(id: FeedTaskKey(
            source: .home,
            isAuthenticated: appState.auth.isAuthenticated,
            generation: appState.sessionGeneration,
            isBootstrapping: appState.isBootstrapping
        )) {
            guard appState.auth.isAuthenticated, !appState.isBootstrapping else { return }
            await appState.feedStore(for: .home).loadIfNeeded(using: appState.innerTube)
        }
    }
}

struct SignInCalloutView: View {
    let title: String
    let subtitle: String
    let onSignIn: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "play.rectangle.on.rectangle")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.secondary)

            VStack(spacing: 6) {
                Text(title)
                    .font(.title2.weight(.semibold))
                Text(subtitle)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
            }

            Button(action: onSignIn) {
                Text("Войти через Google")
                    .font(.headline)
                    .foregroundStyle(Color(nsColor: .windowBackgroundColor))
                    .padding(.horizontal, 20)
                    .padding(.vertical, 9)
                    .background(Capsule().fill(Color.primary))
            }
            .buttonStyle(.plain)
        }
        .padding(32)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
