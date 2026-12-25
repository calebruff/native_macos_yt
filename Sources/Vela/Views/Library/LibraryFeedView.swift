import SwiftUI
import VelaCore
import VelaState

struct LibraryFeedView: View {
    let appState: AppState
    let source: FeedSource
    let title: String
    let requiresAuth: Bool

    var body: some View {
        Group {
            if requiresAuth && !appState.isStartupLoading && !appState.auth.isAuthenticated {
                SignInCalloutView(
                    title: title,
                    subtitle: "Этот раздел доступен после входа в аккаунт Google.",
                    onSignIn: { appState.auth.isShowingLoginSheet = true }
                )
            } else {
                let store = appState.feedStore(for: source)
                VideoGridView(
                    store: store,
                    client: appState.innerTube,
                    emptyTitle: "Список пуст",
                    emptyDescription: emptyDescription,
                    emptySystemImage: emptyIcon,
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
                    source: source,
                    isAuthenticated: appState.auth.isAuthenticated,
                    generation: appState.sessionGeneration,
                    isBootstrapping: appState.isBootstrapping
                )) {
                    guard !appState.isBootstrapping,
                          (!requiresAuth || appState.auth.isAuthenticated) else { return }
                    await appState.feedStore(for: source).loadIfNeeded(using: appState.innerTube)
                }
            }
        }
    }

    private var emptyDescription: String {
        switch source {
        case .search(let query):
            return "По запросу «\(query)» подходящих видео не найдено."
        case .history:
            return "История просмотров пуста или отключена в настройках аккаунта."
        case .watchLater:
            return "Добавьте видео через контекстное меню или кнопку на странице просмотра."
        default:
            return "Здесь появятся ваши сохранённые видео."
        }
    }

    private var emptyIcon: String {
        switch source {
        case .search: return "magnifyingglass"
        case .history: return "clock"
        case .liked: return "hand.thumbsup"
        case .watchLater: return "bookmark"
        default: return "list.bullet.rectangle"
        }
    }
}
