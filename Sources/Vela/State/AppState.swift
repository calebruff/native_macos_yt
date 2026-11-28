import CoreGraphics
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
    case playlists
    case playlist(PlaylistSummary)

    public var id: String {
        switch self {
        case .home: return "home"
        case .subscriptions: return "subscriptions"
        case .history: return "history"
        case .liked: return "liked"
        case .watchLater: return "watchLater"
        case .playlists: return "playlists"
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
        case .playlists: return "Плейлисты"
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
        case .playlists: return "rectangle.stack"
        case .playlist: return "list.bullet.rectangle"
        }
    }

    public var feedSource: FeedSource? {
        switch self {
        case .home: return .home
        case .subscriptions: return .subscriptions
        case .history: return .history
        case .liked: return .liked
        case .watchLater: return .watchLater
        case .playlists: return nil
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

public enum DetailRoute: Hashable, Sendable {
    case watch(WatchRoute)
    case playlist(PlaylistSummary)
}

@MainActor
@Observable
public final class AppState {
    public let innerTube: InnerTubeClient
    public let playerEngine: YouTubeEmbedPlayerEngine
    public let auth: AuthSessionManager

    public var selectedDestination: SidebarDestination = .home
    public var navigationPath: [DetailRoute] = []

    public var selectedSubscriptionChannel: ChannelSummary?
    public var searchText: String = ""
    public var submittedSearchQuery: String?
    public var isSearchExpanded = false
    public var searchFocusRequestID = UUID()

    public private(set) var searchHistory = SearchHistory()
    public private(set) var accountInfo: AccountInfo?
    public private(set) var accountAvatarImage: CGImage?
    public private(set) var subscribedChannels: [ChannelSummary] = []
    public private(set) var userPlaylists: [PlaylistSummary] = []
    public private(set) var isLoadingSidebarMetadata = false
    public private(set) var isLoadingPlaylists = false

    private var feedStores: [FeedSource: FeedStore] = [:]
    private var isEnrichingPlaylistThumbnails = false
    private var avatarLoadTask: Task<Void, Never>?
    private var lastActivatedDestination: SidebarDestination?
    private var lastActivatedAt: Date = .distantPast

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
        if let cachedAccount = await SnapshotCache.shared.load(AccountInfo.self, key: "account_info") {
            accountInfo = cachedAccount
            loadAccountAvatar(for: cachedAccount)
        }
        if let cachedHistory = await SnapshotCache.shared.load(SearchHistory.self, key: "search_history") {
            searchHistory = cachedHistory
        }

        await auth.restoreSession()
        await innerTube.bootstrapClientContext()

        if auth.isAuthenticated {
            await loadSidebarMetadata()
            if let source = selectedDestination.feedSource {
                await feedStore(for: source).loadIfNeeded(using: innerTube)
            }
        }
    }

    public func onAuthenticated() async {
        await innerTube.bootstrapClientContext()
        resetAllFeeds()
        await loadSidebarMetadata()
        if let source = activeFeedSource {
            await feedStore(for: source).refresh(using: innerTube)
        }
    }

    public func signOut() async {
        playerEngine.stop()
        navigationPath.removeAll()
        selectedSubscriptionChannel = nil
        submittedSearchQuery = nil
        isSearchExpanded = false
        accountInfo = nil
        accountAvatarImage = nil
        avatarLoadTask?.cancel()
        avatarLoadTask = nil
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
        async let accountTask = try? innerTube.fetchAccountInfo()

        let (channels, playlists, account) = await (channelsTask, playlistsTask, accountTask)
        if let channels {
            subscribedChannels = channels
            await SnapshotCache.shared.save(channels, key: "subscribed_channels")
        }
        if let playlists {
            mergePlaylistsPreservingThumbnails(playlists)
            await SnapshotCache.shared.save(userPlaylists, key: "user_playlists")
            Task { await enrichPlaylistLatestThumbnails() }
        }
        if let account {
            accountInfo = account
            loadAccountAvatar(for: account)
            await SnapshotCache.shared.save(account, key: "account_info")
        }
    }

    private func loadAccountAvatar(for account: AccountInfo?) {
        avatarLoadTask?.cancel()
        guard let url = account?.avatarURL else {
            accountAvatarImage = nil
            return
        }
        avatarLoadTask = Task { [weak self] in
            let image = await ThumbnailPipeline.shared.image(for: url, maxPixelSize: 96)
            guard !Task.isCancelled else { return }
            self?.accountAvatarImage = image
        }
    }

    public func refreshPlaylists() async {
        guard auth.isAuthenticated, !isLoadingPlaylists else { return }
        isLoadingPlaylists = true
        defer { isLoadingPlaylists = false }

        if let playlists = try? await innerTube.fetchUserPlaylists() {
            mergePlaylistsPreservingThumbnails(playlists)
            await SnapshotCache.shared.save(userPlaylists, key: "user_playlists")
        }
        await enrichPlaylistLatestThumbnails(force: true)
    }

    public func enrichPlaylistLatestThumbnails(force: Bool = false) async {
        guard auth.isAuthenticated, !userPlaylists.isEmpty, !isEnrichingPlaylistThumbnails else { return }
        isEnrichingPlaylistThumbnails = true
        defer { isEnrichingPlaylistThumbnails = false }

        let targets = Array(userPlaylists.prefix(24))
        let maxConcurrency = 4
        var resolvedByID: [String: URL] = [:]

        await withTaskGroup(of: (String, URL?).self) { group in
            var nextIndex = 0
            while nextIndex < min(maxConcurrency, targets.count) {
                let playlist = targets[nextIndex]
                nextIndex += 1
                group.addTask { [innerTube] in
                    let url = try? await innerTube.fetchPlaylistLatestThumbnail(playlistId: playlist.id)
                    return (playlist.id, url)
                }
            }

            while let (playlistId, thumbURL) = await group.next() {
                if let thumbURL {
                    resolvedByID[playlistId] = thumbURL
                }
                if nextIndex < targets.count {
                    let playlist = targets[nextIndex]
                    nextIndex += 1
                    group.addTask { [innerTube] in
                        let url = try? await innerTube.fetchPlaylistLatestThumbnail(playlistId: playlist.id)
                        return (playlist.id, url)
                    }
                }
            }
        }

        guard !resolvedByID.isEmpty || force else { return }

        var updated: [PlaylistSummary] = []
        updated.reserveCapacity(userPlaylists.count)
        for playlist in userPlaylists {
            if let latestURL = resolvedByID[playlist.id] {
                updated.append(playlist.withThumbnailURL(latestURL))
            } else {
                updated.append(playlist)
            }
        }
        userPlaylists = updated
        await SnapshotCache.shared.save(updated, key: "user_playlists")

        let prefetchURLs = updated.compactMap(\.thumbnailURL)
        if !prefetchURLs.isEmpty {
            await ThumbnailPipeline.shared.prefetch(urls: prefetchURLs, maxPixelSize: 640)
        }
    }

    private func mergePlaylistsPreservingThumbnails(_ incoming: [PlaylistSummary]) {
        let existingThumbs = Dictionary(
            uniqueKeysWithValues: userPlaylists.compactMap { playlist in
                playlist.thumbnailURL.map { (playlist.id, $0) }
            }
        )
        userPlaylists = incoming.map { playlist in
            if let existing = existingThumbs[playlist.id] {
                return playlist.withThumbnailURL(existing)
            }
            return playlist
        }
    }

    public var activeFeedSource: FeedSource? {
        if let query = submittedSearchQuery, !query.isEmpty {
            return .search(query)
        }
        if selectedDestination == .subscriptions, let channel = selectedSubscriptionChannel {
            return .channel(channel)
        }
        return selectedDestination.feedSource
    }

    public var currentScreenTitle: String {
        if let lastRoute = navigationPath.last {
            switch lastRoute {
            case .watch(let watchRoute):
                return watchRoute.video.title
            case .playlist(let playlist):
                return playlist.title
            }
        }
        if let query = submittedSearchQuery, !query.isEmpty {
            return "Поиск: \(query)"
        }
        if selectedDestination == .subscriptions, let channel = selectedSubscriptionChannel {
            return channel.title
        }
        return selectedDestination.title
    }

    public func feedStore(for source: FeedSource) -> FeedStore {
        if let existing = feedStores[source] {
            return existing
        }
        let created = FeedStore(source: source)
        feedStores[source] = created
        return created
    }

    public func handleSidebarDestinationActivated(_ destination: SidebarDestination) {
        let now = Date()
        if lastActivatedDestination == destination && now.timeIntervalSince(lastActivatedAt) < 0.25 {
            return
        }
        lastActivatedDestination = destination
        lastActivatedAt = now

        submittedSearchQuery = nil
        isSearchExpanded = false
        if destination != .subscriptions {
            selectedSubscriptionChannel = nil
        }
        selectedDestination = destination

        if !navigationPath.isEmpty {
            closeDetailStack()
        }

        if destination == .home && auth.isAuthenticated {
            Task { await feedStore(for: .home).refresh(using: innerTube) }
        } else if destination == .playlists && auth.isAuthenticated {
            Task { await refreshPlaylists() }
        }
    }

    public func openPlaylist(_ playlist: PlaylistSummary) {
        if containsWatchRoute(in: navigationPath) {
            playerEngine.stop()
        }
        navigationPath = [.playlist(playlist)]
    }

    public func openVideo(_ video: VideoItem, startSeconds: TimeInterval = 0) {
        let route = WatchRoute(video: video, startSeconds: startSeconds)
        var next = navigationPath.filter {
            if case .watch = $0 { return false }
            return true
        }
        next.append(.watch(route))
        navigationPath = next
    }

    public func closeWatch() {
        var next = navigationPath
        while let last = next.last, case .watch = last {
            next.removeLast()
        }
        navigationPath = next
        playerEngine.stop()
    }

    public func closeDetailStack() {
        navigationPath.removeAll()
        playerEngine.stop()
    }

    public func openChannel(_ channel: ChannelSummary) {
        submittedSearchQuery = nil
        if !navigationPath.isEmpty {
            closeDetailStack()
        }
        selectedDestination = .subscriptions
        selectedSubscriptionChannel = channel
    }

    // MARK: - Search & Search History

    public func expandSearch() {
        isSearchExpanded = true
    }

    public func activateSearch() {
        isSearchExpanded = true
        searchFocusRequestID = UUID()
    }

    public func collapseSearch() {
        isSearchExpanded = false
    }

    public func submitSearch(query: String? = nil) {
        let raw = query ?? searchText
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            clearSearch()
            return
        }
        searchText = trimmed
        searchHistory.record(trimmed)
        let historySnapshot = searchHistory
        Task {
            await SnapshotCache.shared.save(historySnapshot, key: "search_history")
        }

        if !navigationPath.isEmpty {
            closeDetailStack()
        }
        submittedSearchQuery = trimmed
    }

    public func clearSearch() {
        searchText = ""
        submittedSearchQuery = nil
    }

    public func removeSearchHistoryItem(_ query: String) {
        searchHistory.remove(query)
        let historySnapshot = searchHistory
        Task {
            await SnapshotCache.shared.save(historySnapshot, key: "search_history")
        }
    }

    public func clearSearchHistory() {
        searchHistory.clear()
        let historySnapshot = searchHistory
        Task {
            await SnapshotCache.shared.save(historySnapshot, key: "search_history")
        }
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
        if selectedDestination == .playlists && submittedSearchQuery == nil {
            await refreshPlaylists()
            return
        }

        guard let source = activeFeedSource else { return }

        if selectedDestination == .subscriptions && auth.isAuthenticated {
            async let meta: () = loadSidebarMetadata()
            async let feed: () = feedStore(for: source).refresh(using: innerTube)
            _ = await (meta, feed)
        } else {
            await feedStore(for: source).refresh(using: innerTube)
        }
    }

    private func containsWatchRoute(in path: [DetailRoute]) -> Bool {
        path.contains {
            if case .watch = $0 { return true }
            return false
        }
    }

    private func resetAllFeeds() {
        for store in feedStores.values {
            store.reset()
        }
        feedStores.removeAll()
    }
}
