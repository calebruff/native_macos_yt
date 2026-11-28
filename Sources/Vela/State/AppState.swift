import Foundation
import Observation
import VelaCore
import VelaPlayback

public enum SidebarDestination: Hashable, Identifiable, Sendable {
    case home
    case subscriptions
    case history
    case liked
    case watchLater
    case playlist(PlaylistSummary)

    public var id: String {
        switch self {
        case .home: return "home"
        case .subscriptions: return "subscriptions"
        case .history: return "history"
        case .liked: return "liked"
        case .watchLater: return "watchLater"
        case .playlist(let playlist): return "playlist_\(playlist.id)"
        }
    }

    public var title: String {
        switch self {
        case .home: return "Главная"
        case .subscriptions: return "Подписки"
        case .history: return "История"
        case .liked: return "Понравившиеся"
        case .watchLater: return "Смотреть позже"
        case .playlist(let playlist): return playlist.title
        }
    }

    public var systemImage: String {
        switch self {
        case .home: return "sparkles.tv"
        case .subscriptions: return "rectangle.stack.person.crop"
        case .history: return "clock.arrow.circlepath"
        case .liked: return "hand.thumbsup"
        case .watchLater: return "bookmark"
        case .playlist: return "list.bullet.rectangle"
        }
    }

    public var feedSource: FeedSource {
        switch self {
        case .home: return .home
        case .subscriptions: return .subscriptions
        case .history: return .history
        case .liked: return .liked
        case .watchLater: return .watchLater
        case .playlist(let playlist): return .playlist(playlist)
        }
    }
}

public struct WatchRoute: Hashable, Identifiable, Sendable {
    public let video: VideoItem
    public let startSeconds: TimeInterval

    public var id: String { video.id }

    public init(video: VideoItem, startSeconds: TimeInterval = 0) {
        self.video = video
        self.startSeconds = startSeconds
    }
}

@MainActor
@Observable
public final class AppState {
    public let innerTube: InnerTubeClient
    public let playerEngine: YouTubeEmbedPlayerEngine
    public let auth: AuthSessionManager

    public var selectedDestination: SidebarDestination = .home
    public var navigationPath: [WatchRoute] = []

    public var selectedSubscriptionChannel: ChannelSummary?
    public var searchText: String = ""
    public var submittedSearchQuery: String?

    public private(set) var subscribedChannels: [ChannelSummary] = []
    public private(set) var userPlaylists: [PlaylistSummary] = []
    public private(set) var isLoadingSidebarMetadata = false

    private var feedStores: [FeedSource: FeedStore] = [:]

    public init() {
        let client = InnerTubeClient()
        self.innerTube = client
        self.playerEngine = YouTubeEmbedPlayerEngine()
        self.auth = AuthSessionManager(innerTube: client)
    }

    public func bootstrap() async {
        if let cachedChannels = await SnapshotCache.shared.load([ChannelSummary].self, key: "subscribed_channels") {
            subscribedChannels = cachedChannels
        }
        if let cachedPlaylists = await SnapshotCache.shared.load([PlaylistSummary].self, key: "user_playlists") {
            userPlaylists = cachedPlaylists
        }

        await auth.restoreSession()
        await innerTube.bootstrapClientContext()

        if auth.isAuthenticated {
            await loadSidebarMetadata()
            await feedStore(for: selectedDestination.feedSource).loadIfNeeded(using: innerTube)
        }
    }

    public func onAuthenticated() async {
        await innerTube.bootstrapClientContext()
        resetAllFeeds()
        await loadSidebarMetadata()
        await feedStore(for: activeFeedSource).refresh(using: innerTube)
    }

    public func signOut() async {
        playerEngine.stop()
        navigationPath.removeAll()
        selectedSubscriptionChannel = nil
        submittedSearchQuery = nil
        subscribedChannels = []
        userPlaylists = []
        resetAllFeeds()
        await auth.signOut()
    }

    public func loadSidebarMetadata() async {
        guard auth.isAuthenticated, !isLoadingSidebarMetadata else { return }
        isLoadingSidebarMetadata = true
        defer { isLoadingSidebarMetadata = false }

        async let channelsTask = try? innerTube.fetchSubscribedChannels()
        async let playlistsTask = try? innerTube.fetchUserPlaylists()

        let (channels, playlists) = await (channelsTask, playlistsTask)
        if let channels {
            subscribedChannels = channels
            await SnapshotCache.shared.save(channels, key: "subscribed_channels")
        }
        if let playlists {
            userPlaylists = playlists
            await SnapshotCache.shared.save(playlists, key: "user_playlists")
        }
    }

    public var activeFeedSource: FeedSource {
        if let query = submittedSearchQuery, !query.isEmpty {
            return .search(query)
        }
        if selectedDestination == .subscriptions, let channel = selectedSubscriptionChannel {
            return .channel(channel)
        }
        return selectedDestination.feedSource
    }

    public func feedStore(for source: FeedSource) -> FeedStore {
        if let existing = feedStores[source] {
            return existing
        }
        let created = FeedStore(source: source)
        feedStores[source] = created
        return created
    }

    public func selectDestination(_ destination: SidebarDestination) {
        submittedSearchQuery = nil
        if destination != .subscriptions {
            selectedSubscriptionChannel = nil
        }
        selectedDestination = destination
        if !navigationPath.isEmpty {
            closeWatch()
        }
    }

    public func openVideo(_ video: VideoItem, startSeconds: TimeInterval = 0) {
        let route = WatchRoute(video: video, startSeconds: startSeconds)
        if navigationPath.isEmpty {
            navigationPath.append(route)
        } else {
            navigationPath = [route]
        }
    }

    public func closeWatch() {
        navigationPath.removeAll()
        playerEngine.stop()
    }

    public func openChannel(_ channel: ChannelSummary) {
        submittedSearchQuery = nil
        if !navigationPath.isEmpty {
            closeWatch()
        }
        selectedDestination = .subscriptions
        selectedSubscriptionChannel = channel
    }

    public func submitSearch() {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            clearSearch()
            return
        }
        if !navigationPath.isEmpty {
            closeWatch()
        }
        submittedSearchQuery = trimmed
    }

    public func clearSearch() {
        searchText = ""
        submittedSearchQuery = nil
    }

    public func saveToWatchLater(videoId: String) async {
        guard auth.isAuthenticated else {
            auth.isShowingLoginSheet = true
            return
        }
        try? await innerTube.editWatchLater(videoId: videoId, add: true)
        feedStores[.watchLater]?.reset()
    }

    public func refreshActiveFeed() async {
        if selectedDestination == .subscriptions && auth.isAuthenticated {
            async let meta: () = loadSidebarMetadata()
            async let feed: () = feedStore(for: activeFeedSource).refresh(using: innerTube)
            _ = await (meta, feed)
        } else {
            await feedStore(for: activeFeedSource).refresh(using: innerTube)
        }
    }

    private func resetAllFeeds() {
        for store in feedStores.values {
            store.reset()
        }
        feedStores.removeAll()
    }
}
