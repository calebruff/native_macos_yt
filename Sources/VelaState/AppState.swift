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

    public static let compactSidebarDestinations: [SidebarDestination] = [
        .home,
        .subscriptions,
        .history,
        .liked,
        .watchLater,
        .playlists
    ]

    public var keyboardShortcutHint: String? {
        switch self {
        case .home: return "⌘1"
        case .subscriptions: return "⌘2"
        case .history: return "⌘3"
        case .liked: return "⌘4"
        case .watchLater: return "⌘5"
        case .playlists: return "⌘6"
        case .playlist: return nil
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
    public let innerTube: any InnerTubeService
    public let playerEngine: any VideoPlaybackEngine
    public let embedPlayerEngine: YouTubeEmbedPlayerEngine?
    public let auth: any AuthSessionProviding
    public let updater: AppUpdateManager

    public var selectedDestination: SidebarDestination = .home
    public var navigationPath: [DetailRoute] = []

    public var selectedSubscriptionChannel: ChannelSummary?
    public var searchText: String = ""
    public var submittedSearchQuery: String?
    public var isSearchExpanded = false
    public var searchFocusRequestID = UUID()
    public var watchRefreshID = UUID()
    public var isSidebarPlaylistsExpanded = false

    public private(set) var searchHistory = SearchHistory()
    public private(set) var accountInfo: AccountInfo?
    public private(set) var accountAvatarImage: CGImage?
    public private(set) var subscribedChannels: [ChannelSummary] = []
    public private(set) var userPlaylists: [PlaylistSummary] = []
    public private(set) var watchLaterVideoIDs: Set<String> = []
    public private(set) var isLoadingSidebarMetadata = false
    public private(set) var isLoadingPlaylists = false
    public private(set) var sessionGeneration: UInt64 = 0
    public private(set) var isBootstrapping = false

    @ObservationIgnored private let snapshotCache: SnapshotCache
    @ObservationIgnored private let thumbnailPipeline: ThumbnailPipeline
    @ObservationIgnored private let maxRetainedFeedStores: Int

    @ObservationIgnored private var feedStores: [FeedSource: FeedStore] = [:]
    @ObservationIgnored private var feedStoreOrder: [FeedSource] = []

    @ObservationIgnored private var bootstrapActiveCount = 0
    @ObservationIgnored private var isSigningOut = false
    @ObservationIgnored private var watchLaterOwnerNamespace: String?
    @ObservationIgnored private var playlistsOwnerNamespace: String?
    @ObservationIgnored private var searchHistoryOwnerNamespace: String?
    @ObservationIgnored private var pendingWatchLaterDiskMergeNamespace: String?
    @ObservationIgnored private var watchLaterRemovedBeforeMergeIDs: Set<String> = []
    @ObservationIgnored private var watchLaterMutationVersion: UInt64 = 0
    @ObservationIgnored private var watchLaterLocalMutations: [String: (version: UInt64, saved: Bool)] = [:]
    @ObservationIgnored private var pendingSearchHistoryDiskMergeNamespace: String?
    @ObservationIgnored private var searchHistoryRemovedBeforeMergeQueries: Set<String> = []
    @ObservationIgnored private var searchHistoryClearedBeforeMerge = false
    @ObservationIgnored private var searchHistoryMutationVersion: UInt64 = 0
    @ObservationIgnored private var sidebarMetadataTask: Task<(channels: [ChannelSummary]?, playlists: [PlaylistSummary]?, account: AccountInfo?, watchLaterPage: FeedPage?), Never>?
    @ObservationIgnored private var playlistRefreshTask: Task<[PlaylistSummary]?, Never>?
    @ObservationIgnored private var playlistThumbnailTasks: [String: Task<URL?, Never>] = [:]
    @ObservationIgnored private var attemptedPlaylistThumbnailIDs: Set<String> = []
    @ObservationIgnored private var avatarLoadTask: Task<Void, Never>?
    @ObservationIgnored private var destinationRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var searchHistorySaveTask: Task<Void, Never>?
    @ObservationIgnored private var searchHistorySaveTaskID: UInt64 = 0
    @ObservationIgnored private var watchLaterSaveTask: Task<Void, Never>?
    @ObservationIgnored private var watchLaterSaveTaskID: UInt64 = 0
    @ObservationIgnored private var sidebarMetadataRequestID: UInt64 = 0
    @ObservationIgnored private var playlistRefreshRequestID: UInt64 = 0

    @ObservationIgnored private var lastActivatedDestination: SidebarDestination?
    @ObservationIgnored private var lastActivatedAt: Date = .distantPast
    @ObservationIgnored private var lastWebViewCookieSyncAt: Date = .distantPast
    @ObservationIgnored private var lastWakeRecoveryAt: Date = .distantPast
    @ObservationIgnored private var lastActiveSyncAt: Date = .distantPast
    @ObservationIgnored private var pictureInPictureRoute: WatchRoute?

    public var retainedFeedSources: [FeedSource] {
        feedStoreOrder
    }

    private var currentCacheNamespace: String? {
        guard !isSigningOut else { return nil }
        return auth.credentials.cacheNamespace
    }

    public convenience init() {
        let client = InnerTubeClient()
        let snapshotCache = SnapshotCache.shared
        let thumbnailPipeline = ThumbnailPipeline.shared
        self.init(
            innerTube: client,
            playerEngine: YouTubeEmbedPlayerEngine(),
            auth: AuthSessionManager(
                innerTube: client,
                snapshotCache: snapshotCache,
                thumbnailPipeline: thumbnailPipeline
            ),
            snapshotCache: snapshotCache,
            thumbnailPipeline: thumbnailPipeline,
            maxRetainedFeedStores: 6
        )
    }

    public init(
        innerTube: any InnerTubeService,
        playerEngine: any VideoPlaybackEngine,
        auth: any AuthSessionProviding,
        snapshotCache: SnapshotCache = .shared,
        thumbnailPipeline: ThumbnailPipeline = .shared,
        maxRetainedFeedStores: Int = 6,
        updater: AppUpdateManager? = nil
    ) {
        self.innerTube = innerTube
        self.playerEngine = playerEngine
        self.embedPlayerEngine = playerEngine as? YouTubeEmbedPlayerEngine
        self.auth = auth
        self.snapshotCache = snapshotCache
        self.thumbnailPipeline = thumbnailPipeline
        self.maxRetainedFeedStores = max(2, maxRetainedFeedStores)
        let resolvedUpdater = updater ?? AppUpdateManager()
        self.updater = resolvedUpdater
        let initialNamespace = auth.credentials.cacheNamespace
        self.watchLaterOwnerNamespace = initialNamespace
        self.playlistsOwnerNamespace = initialNamespace
        self.searchHistoryOwnerNamespace = initialNamespace
        if let embed = self.embedPlayerEngine {
            embed.onRestoreFromPictureInPicture = { [weak self] in
                self?.restoreFromPictureInPicture()
            }
            embed.onPictureInPictureClosed = { [weak self] in
                self?.handlePictureInPictureClosed()
            }
            embed.onWebViewNavigationDidFinish = { [weak self] in
                self?.handleWebViewNavigationDidFinish()
            }
        }
        resolvedUpdater.onWillRestartForUpdate = { [weak self] in
            self?.playerEngine.stop()
        }
        Task { [weak self] in
            await self?.attachInnerTubeRecoveryHandlerIfNeeded()
        }
    }

    private func attachInnerTubeRecoveryHandlerIfNeeded() async {
        guard let client = innerTube as? InnerTubeClient else { return }
        await client.setSessionRecoveryHandler { [weak self] in
            guard let self else { return nil }
            return await self.recoverSessionCredentialsForInnerTube()
        }
        await client.setSessionExpiredHandler { [weak self] expiredNamespace in
            guard let self else { return }
            await self.handleServerSessionExpired(expiredNamespace: expiredNamespace)
        }
    }

    public func checkForUpdates() {
        updater.checkForUpdates(presentSheet: true)
    }

    public func bootstrap() async {
        bootstrapActiveCount += 1
        isBootstrapping = true
        defer {
            bootstrapActiveCount -= 1
            isBootstrapping = (bootstrapActiveCount > 0)
        }

        await attachInnerTubeRecoveryHandlerIfNeeded()
        guard !Task.isCancelled, !isSigningOut else { return }

        let startGeneration = sessionGeneration
        let startNamespace = currentCacheNamespace

        await auth.restoreSession()
        guard startGeneration == sessionGeneration, !Task.isCancelled, !isSigningOut else { return }

        await innerTube.updateCredentials(auth.credentials)
        guard startGeneration == sessionGeneration, !Task.isCancelled, !isSigningOut else { return }

        if currentCacheNamespace != startNamespace {
            sessionGeneration &+= 1
            resetAllFeeds()
        }
        let generation = sessionGeneration

        if auth.isAuthenticated, let namespace = currentCacheNamespace {
            await loadCachedAccountState(namespace: namespace, generation: generation)
            guard generation == sessionGeneration, !Task.isCancelled, !isSigningOut else { return }
            if let source = selectedDestination.feedSource {
                await feedStore(for: source).loadCachedSnapshotIfNeeded()
                guard generation == sessionGeneration, !Task.isCancelled, !isSigningOut else { return }
            }
        } else {
            resetPersonalAccountState()
        }

        await innerTube.bootstrapClientContext()
        guard generation == sessionGeneration, !Task.isCancelled, !isSigningOut else { return }

        if auth.isAuthenticated {
            if let source = selectedDestination.feedSource {
                let store = feedStore(for: source)
                async let feed: () = store.loadIfNeeded(using: innerTube)
                async let meta: () = loadSidebarMetadata()
                _ = await (feed, meta)
            } else {
                await loadSidebarMetadata()
            }
        }
    }

    public func onAuthenticated() async {
        guard !isSigningOut else { return }
        await attachInnerTubeRecoveryHandlerIfNeeded()
        guard !isSigningOut, !Task.isCancelled else { return }
        while !isSigningOut, !Task.isCancelled, auth.isAuthenticated, let targetNamespace = currentCacheNamespace {
            if searchHistoryOwnerNamespace == targetNamespace, let pendingHistorySave = searchHistorySaveTask {
                let awaitedID = searchHistorySaveTaskID
                await pendingHistorySave.value
                if searchHistorySaveTaskID == awaitedID {
                    searchHistorySaveTask = nil
                }
                continue
            }
            if watchLaterOwnerNamespace == targetNamespace, let pendingWatchLaterSave = watchLaterSaveTask {
                let awaitedID = watchLaterSaveTaskID
                await pendingWatchLaterSave.value
                if watchLaterSaveTaskID == awaitedID {
                    watchLaterSaveTask = nil
                }
                continue
            }
            break
        }
        guard !isSigningOut, !Task.isCancelled else { return }
        resetSessionPresentationAndState()

        let generation = sessionGeneration
        await innerTube.updateCredentials(auth.credentials)
        guard generation == sessionGeneration, !Task.isCancelled, !isSigningOut else { return }

        if auth.isAuthenticated, let namespace = currentCacheNamespace {
            await loadCachedAccountState(namespace: namespace, generation: generation)
            guard generation == sessionGeneration, !Task.isCancelled, !isSigningOut else { return }
            if let source = activeFeedSource {
                await feedStore(for: source).loadCachedSnapshotIfNeeded()
                guard generation == sessionGeneration, !Task.isCancelled, !isSigningOut else { return }
            }
        }

        await innerTube.bootstrapClientContext()
        guard generation == sessionGeneration, !Task.isCancelled, !isSigningOut else { return }

        if auth.isAuthenticated, let source = activeFeedSource {
            async let feed: () = feedStore(for: source).refresh(using: innerTube)
            async let meta: () = loadSidebarMetadata()
            _ = await (feed, meta)
        } else {
            await loadSidebarMetadata()
        }
    }

    public func signOut() async {
        isSigningOut = true
        defer { isSigningOut = false }

        resetSessionPresentationAndState()
        await innerTube.updateCredentials(AuthCredentials(cookieHeader: ""))
        await auth.signOut()
        resetSessionPresentationAndState()
        await snapshotCache.clearAll()
    }

    private func loadCachedAccountState(namespace: String, generation: UInt64) async {
        let cachedChannels = await snapshotCache.load([ChannelSummary].self, key: "subscribed_channels", namespace: namespace)
        guard !isSigningOut, generation == sessionGeneration, !Task.isCancelled, currentCacheNamespace == namespace else { return }
        subscribedChannels = cachedChannels ?? []

        let cachedPlaylists = await snapshotCache.load([PlaylistSummary].self, key: "user_playlists", namespace: namespace)
        guard !isSigningOut, generation == sessionGeneration, !Task.isCancelled, currentCacheNamespace == namespace else { return }
        userPlaylists = cachedPlaylists ?? []
        playlistsOwnerNamespace = namespace

        let cachedAccount = await snapshotCache.load(AccountInfo.self, key: "account_info", namespace: namespace)
        guard !isSigningOut, generation == sessionGeneration, !Task.isCancelled, currentCacheNamespace == namespace else { return }
        if let cachedAccount {
            accountInfo = cachedAccount
            loadAccountAvatar(for: cachedAccount, generation: generation)
        } else {
            accountInfo = nil
            accountAvatarImage = nil
        }

        let historyMutationVersionAtStart = searchHistoryMutationVersion
        let cachedHistory = await snapshotCache.load(SearchHistory.self, key: "search_history", namespace: namespace)
        guard !isSigningOut, generation == sessionGeneration, !Task.isCancelled, currentCacheNamespace == namespace else { return }
        if searchHistoryOwnerNamespace == namespace && pendingSearchHistoryDiskMergeNamespace == namespace {
            searchHistory = Self.mergeDiskSearchHistory(
                cached: cachedHistory,
                current: searchHistory,
                removedQueries: searchHistoryRemovedBeforeMergeQueries,
                cleared: searchHistoryClearedBeforeMerge
            )
            pendingSearchHistoryDiskMergeNamespace = nil
            searchHistoryRemovedBeforeMergeQueries.removeAll()
            searchHistoryClearedBeforeMerge = false
            persistSearchHistory(namespace: namespace, mergeDiskCache: false)
        } else if searchHistoryOwnerNamespace == namespace && (searchHistoryMutationVersion != historyMutationVersionAtStart || searchHistorySaveTask != nil) {
            // Preserve newer in-memory history edited during this cold load until its pending save finishes.
        } else if searchHistoryOwnerNamespace == namespace && searchHistoryClearedBeforeMerge {
            searchHistory = SearchHistory()
            pendingSearchHistoryDiskMergeNamespace = nil
            searchHistoryRemovedBeforeMergeQueries.removeAll()
            searchHistoryClearedBeforeMerge = false
            persistSearchHistory(namespace: namespace, mergeDiskCache: false)
        } else {
            pendingSearchHistoryDiskMergeNamespace = nil
            searchHistoryRemovedBeforeMergeQueries.removeAll()
            searchHistoryClearedBeforeMerge = false
            searchHistory = cachedHistory ?? SearchHistory()
            searchHistoryOwnerNamespace = namespace
        }

        let cachedWatchLater = await snapshotCache.load(Set<String>.self, key: "watch_later_ids", namespace: namespace)
        guard !isSigningOut, generation == sessionGeneration, !Task.isCancelled, currentCacheNamespace == namespace else { return }
        watchLaterSaveTask?.cancel()
        watchLaterSaveTask = nil
        pendingWatchLaterDiskMergeNamespace = nil
        watchLaterRemovedBeforeMergeIDs.removeAll()
        watchLaterLocalMutations.removeAll()
        watchLaterVideoIDs = cachedWatchLater ?? []
        watchLaterOwnerNamespace = namespace
    }

    public func syncSessionCookiesIfNeeded() async {
        guard !isSigningOut, auth.isAuthenticated else { return }
        let generation = sessionGeneration
        switch await auth.syncSessionCookies() {
        case .unchanged, .cookiesRefreshed:
            break
        case .accountChanged:
            await onAuthenticated()
        case .sessionExpired:
            await handleSessionExpired(expectedGeneration: generation)
        }
    }

    private func recoverSessionCredentialsForInnerTube() async -> AuthCredentials? {
        guard !isSigningOut, auth.isAuthenticated else { return nil }
        let generation = sessionGeneration
        switch await auth.syncSessionCookies() {
        case .cookiesRefreshed, .unchanged:
            return auth.credentials
        case .accountChanged:
            Task { @MainActor [weak self] in
                await self?.onAuthenticated()
            }
            return nil
        case .sessionExpired:
            Task { @MainActor [weak self] in
                await self?.handleSessionExpired(expectedGeneration: generation)
            }
            return nil
        }
    }

    func handleServerSessionExpired(expiredNamespace: String?) async {
        guard !isSigningOut, auth.isAuthenticated else { return }
        if let expiredNamespace, auth.credentials.cacheNamespace != expiredNamespace {
            return
        }
        let generation = sessionGeneration
        let expired = await auth.expireSession(expectedNamespace: expiredNamespace)
        guard expired else { return }
        await handleSessionExpired(expectedGeneration: generation)
    }

    private func handleSessionExpired(expectedGeneration: UInt64? = nil) async {
        guard !isSigningOut, !auth.isAuthenticated else { return }
        if let expectedGeneration, sessionGeneration != expectedGeneration {
            return
        }
        resetSessionPresentationAndState()
        await innerTube.updateCredentials(AuthCredentials(cookieHeader: ""))
    }

    private func handleWebViewNavigationDidFinish() {
        guard !isSigningOut, auth.isAuthenticated else { return }
        let now = Date()
        guard now.timeIntervalSince(lastWebViewCookieSyncAt) >= 5 else { return }
        lastWebViewCookieSyncAt = now
        Task { @MainActor [weak self] in
            await self?.syncSessionCookiesIfNeeded()
        }
    }

    public func loadSidebarMetadata(force: Bool = false) async {
        guard !isSigningOut, auth.isAuthenticated else { return }
        if isLoadingSidebarMetadata {
            guard force else { return }
            sidebarMetadataTask?.cancel()
            sidebarMetadataTask = nil
        }
        let generation = sessionGeneration
        sidebarMetadataRequestID &+= 1
        let requestID = sidebarMetadataRequestID
        guard let namespace = currentCacheNamespace else { return }
        let watchLaterMutationVersionAtStart = watchLaterMutationVersion
        isLoadingSidebarMetadata = true

        let client = innerTube
        let task = Task<(channels: [ChannelSummary]?, playlists: [PlaylistSummary]?, account: AccountInfo?, watchLaterPage: FeedPage?), Never> {
            async let channelsTask = try? client.fetchSubscribedChannels()
            async let playlistsTask = try? client.fetchUserPlaylists()
            async let accountTask = try? client.fetchAccountInfo()
            async let watchLaterTask = try? client.fetchPlaylist(playlistId: "WL", continuation: nil)
            return await (channelsTask, playlistsTask, accountTask, watchLaterTask)
        }
        sidebarMetadataTask = task

        let (channels, playlists, account, watchLaterPage) = await task.value

        if generation == sessionGeneration, sidebarMetadataRequestID == requestID {
            sidebarMetadataTask = nil
            isLoadingSidebarMetadata = false
        }
        guard !isSigningOut,
              generation == sessionGeneration,
              sidebarMetadataRequestID == requestID,
              !Task.isCancelled,
              auth.isAuthenticated,
              currentCacheNamespace == namespace else {
            return
        }

        if let channels {
            subscribedChannels = channels
            await snapshotCache.save(channels, key: "subscribed_channels", namespace: namespace)
        }
        guard !isSigningOut,
              generation == sessionGeneration,
              sidebarMetadataRequestID == requestID,
              !Task.isCancelled,
              auth.isAuthenticated,
              currentCacheNamespace == namespace else { return }

        if let playlists {
            guard let existingPlaylists = await resolvePlaylistsForMerge(namespace: namespace, generation: generation),
                  sidebarMetadataRequestID == requestID else {
                return
            }
            mergePlaylistsPreservingThumbnails(playlists, existing: existingPlaylists)
            playlistsOwnerNamespace = namespace
            await snapshotCache.save(userPlaylists, key: "user_playlists", namespace: namespace)
        }
        guard !isSigningOut,
              generation == sessionGeneration,
              sidebarMetadataRequestID == requestID,
              !Task.isCancelled,
              auth.isAuthenticated,
              currentCacheNamespace == namespace else { return }

        if let watchLaterPage {
            let loadedIDs = Set(watchLaterPage.items.map(\.id))
            if watchLaterPage.continuation == nil {
                watchLaterVideoIDs = loadedIDs
                watchLaterOwnerNamespace = namespace
            } else if watchLaterOwnerNamespace == namespace {
                watchLaterVideoIDs.formUnion(loadedIDs)
            } else {
                let cachedIDs = await snapshotCache.load(Set<String>.self, key: "watch_later_ids", namespace: namespace) ?? []
                guard !isSigningOut,
                      generation == sessionGeneration,
                      sidebarMetadataRequestID == requestID,
                      !Task.isCancelled,
                      auth.isAuthenticated,
                      currentCacheNamespace == namespace else { return }
                if watchLaterOwnerNamespace == namespace {
                    if pendingWatchLaterDiskMergeNamespace == namespace {
                        watchLaterVideoIDs.formUnion(cachedIDs.subtracting(watchLaterRemovedBeforeMergeIDs))
                    }
                    watchLaterVideoIDs.formUnion(loadedIDs)
                } else {
                    watchLaterVideoIDs = cachedIDs.union(loadedIDs)
                    watchLaterOwnerNamespace = namespace
                }
            }
            for (videoId, mutation) in watchLaterLocalMutations where mutation.version > watchLaterMutationVersionAtStart {
                if mutation.saved {
                    watchLaterVideoIDs.insert(videoId)
                } else {
                    watchLaterVideoIDs.remove(videoId)
                }
            }
            let appliedVersion = watchLaterMutationVersion
            watchLaterSaveTask?.cancel()
            watchLaterSaveTask = nil
            pendingWatchLaterDiskMergeNamespace = nil
            watchLaterRemovedBeforeMergeIDs.removeAll()
            await snapshotCache.save(watchLaterVideoIDs, key: "watch_later_ids", namespace: namespace)
            if generation == sessionGeneration, currentCacheNamespace == namespace {
                watchLaterLocalMutations = watchLaterLocalMutations.filter { $0.value.version > appliedVersion }
            }
        }
        guard !isSigningOut,
              generation == sessionGeneration,
              sidebarMetadataRequestID == requestID,
              !Task.isCancelled,
              auth.isAuthenticated,
              currentCacheNamespace == namespace else { return }

        if let account {
            accountInfo = account
            loadAccountAvatar(for: account, generation: generation)
            await snapshotCache.save(account, key: "account_info", namespace: namespace)
        }
    }

    private func loadAccountAvatar(for account: AccountInfo?, generation: UInt64) {
        avatarLoadTask?.cancel()
        guard let url = account?.avatarURL else {
            accountAvatarImage = nil
            return
        }
        let expectedNamespace = currentCacheNamespace
        let pipeline = thumbnailPipeline
        avatarLoadTask = Task { [weak self] in
            let image = await pipeline.image(for: url, maxPixelSize: 96)
            guard !Task.isCancelled,
                  let self,
                  !self.isSigningOut,
                  self.sessionGeneration == generation,
                  self.currentCacheNamespace == expectedNamespace else { return }
            self.accountAvatarImage = image
        }
    }

    public func refreshPlaylists(force: Bool = false) async {
        guard !isSigningOut, auth.isAuthenticated else { return }
        if isLoadingPlaylists {
            guard force else { return }
            playlistRefreshTask?.cancel()
            playlistRefreshTask = nil
        }
        let generation = sessionGeneration
        playlistRefreshRequestID &+= 1
        let requestID = playlistRefreshRequestID
        guard let namespace = currentCacheNamespace else { return }
        isLoadingPlaylists = true

        let client = innerTube
        let task = Task<[PlaylistSummary]?, Never> {
            try? await client.fetchUserPlaylists()
        }
        playlistRefreshTask = task
        let playlists = await task.value

        if generation == sessionGeneration, playlistRefreshRequestID == requestID {
            playlistRefreshTask = nil
            isLoadingPlaylists = false
        }
        guard !isSigningOut,
              generation == sessionGeneration,
              playlistRefreshRequestID == requestID,
              !Task.isCancelled,
              auth.isAuthenticated,
              currentCacheNamespace == namespace else {
            return
        }

        if let playlists {
            guard let existingPlaylists = await resolvePlaylistsForMerge(namespace: namespace, generation: generation),
                  playlistRefreshRequestID == requestID else {
                return
            }
            attemptedPlaylistThumbnailIDs.removeAll()
            mergePlaylistsPreservingThumbnails(playlists, existing: existingPlaylists)
            playlistsOwnerNamespace = namespace
            await snapshotCache.save(userPlaylists, key: "user_playlists", namespace: namespace)
        }
    }

    public func loadLatestThumbnailIfNeeded(for playlist: PlaylistSummary) async {
        guard !isSigningOut,
              auth.isAuthenticated,
              let namespace = currentCacheNamespace,
              playlistsOwnerNamespace == namespace else { return }
        guard !attemptedPlaylistThumbnailIDs.contains(playlist.id) else { return }
        guard playlistThumbnailTasks[playlist.id] == nil else { return }
        guard let current = userPlaylists.first(where: { $0.id == playlist.id }),
              current.thumbnailURL == nil else {
            return
        }

        attemptedPlaylistThumbnailIDs.insert(playlist.id)
        let generation = sessionGeneration
        let playlistID = playlist.id
        let client = innerTube
        let task = Task<URL?, Never> {
            try? await client.fetchPlaylistLatestThumbnail(playlistId: playlistID)
        }
        playlistThumbnailTasks[playlistID] = task

        let thumbURL = await task.value
        if generation == sessionGeneration {
            playlistThumbnailTasks[playlistID] = nil
        }

        guard !isSigningOut,
              generation == sessionGeneration,
              !Task.isCancelled,
              auth.isAuthenticated,
              currentCacheNamespace == namespace,
              playlistsOwnerNamespace == namespace,
              let thumbURL,
              let index = userPlaylists.firstIndex(where: { $0.id == playlistID }) else {
            return
        }

        var updated = userPlaylists
        updated[index] = updated[index].withThumbnailURL(thumbURL)
        userPlaylists = updated
        await snapshotCache.save(updated, key: "user_playlists", namespace: namespace)
        await thumbnailPipeline.prefetch(urls: [thumbURL], maxPixelSize: 640)
    }

    private func resolvePlaylistsForMerge(namespace: String, generation: UInt64) async -> [PlaylistSummary]? {
        if playlistsOwnerNamespace == namespace {
            return userPlaylists
        }
        let cached = await snapshotCache.load([PlaylistSummary].self, key: "user_playlists", namespace: namespace) ?? []
        guard !isSigningOut,
              generation == sessionGeneration,
              !Task.isCancelled,
              auth.isAuthenticated,
              currentCacheNamespace == namespace else {
            return nil
        }
        attemptedPlaylistThumbnailIDs.removeAll()
        if playlistsOwnerNamespace == namespace {
            return userPlaylists
        }
        return cached
    }

    private func mergePlaylistsPreservingThumbnails(_ incoming: [PlaylistSummary], existing: [PlaylistSummary]) {
        let existingThumbs = Dictionary(
            uniqueKeysWithValues: existing.compactMap { playlist in
                playlist.thumbnailURL.map { (playlist.id, $0) }
            }
        )
        userPlaylists = incoming.map { playlist in
            if playlist.thumbnailURL == nil, let existingThumb = existingThumbs[playlist.id] {
                return playlist.withThumbnailURL(existingThumb)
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

    public var isActiveFeedRefreshing: Bool {
        let _ = sessionGeneration
        if let topRoute = navigationPath.last {
            switch topRoute {
            case .playlist(let playlist):
                return feedStores[.playlist(playlist)]?.isLoading ?? false
            case .watch:
                return false
            }
        }
        if selectedDestination == .playlists && submittedSearchQuery == nil {
            return isLoadingPlaylists
        }
        return activeFeedSource.flatMap { feedStores[$0]?.isLoading } ?? false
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
        let generation = sessionGeneration
        let expectedNamespace = currentCacheNamespace
        if let existing = feedStores[source] {
            if existing.cacheNamespace == expectedNamespace {
                touchFeedSource(source)
                return existing
            }
            existing.reset()
            feedStores.removeValue(forKey: source)
            if let index = feedStoreOrder.firstIndex(of: source) {
                feedStoreOrder.remove(at: index)
            }
        }

        let onItemsLoaded: (@MainActor ([VideoItem]) -> Void)?
        if source == .watchLater {
            onItemsLoaded = { [weak self] items in
                guard let self,
                      let expectedNamespace,
                      !self.isSigningOut,
                      self.sessionGeneration == generation,
                      self.auth.isAuthenticated,
                      self.currentCacheNamespace == expectedNamespace else { return }
                let loadedIDs = Set(items.map(\.id))
                let ownerChanged = self.watchLaterOwnerNamespace != expectedNamespace
                if ownerChanged {
                    self.watchLaterVideoIDs = loadedIDs
                    self.watchLaterOwnerNamespace = expectedNamespace
                    self.watchLaterRemovedBeforeMergeIDs.removeAll()
                } else {
                    self.watchLaterVideoIDs.formUnion(loadedIDs)
                    if self.pendingWatchLaterDiskMergeNamespace == expectedNamespace {
                        self.watchLaterRemovedBeforeMergeIDs.subtract(loadedIDs)
                    }
                }
                self.persistWatchLaterIDs(namespace: expectedNamespace, mergeDiskCache: ownerChanged)
            }
        } else {
            onItemsLoaded = nil
        }

        let created = FeedStore(
            source: source,
            snapshotCache: snapshotCache,
            thumbnailPipeline: thumbnailPipeline,
            cacheNamespace: expectedNamespace,
            onItemsLoaded: onItemsLoaded,
            isSessionActive: { [weak self] in
                guard let self else { return false }
                return !self.isSigningOut
                    && self.sessionGeneration == generation
                    && self.currentCacheNamespace == expectedNamespace
            }
        )
        feedStores[source] = created
        touchFeedSource(source)
        trimFeedStoresIfNeeded()
        return created
    }

    private func touchFeedSource(_ source: FeedSource) {
        if feedStoreOrder.last == source {
            return
        }
        if let index = feedStoreOrder.firstIndex(of: source) {
            feedStoreOrder.remove(at: index)
        }
        feedStoreOrder.append(source)
    }

    private func trimFeedStoresIfNeeded() {
        guard feedStores.count > maxRetainedFeedStores else { return }

        var protected: Set<FeedSource> = [.home, .subscriptions]
        if let active = activeFeedSource {
            protected.insert(active)
        }
        for route in navigationPath {
            if case .playlist(let playlist) = route {
                protected.insert(.playlist(playlist))
            }
        }

        while feedStores.count > maxRetainedFeedStores {
            guard let victimIndex = feedStoreOrder.firstIndex(where: { !protected.contains($0) }) else {
                break
            }
            let victimSource = feedStoreOrder.remove(at: victimIndex)
            if let victimStore = feedStores.removeValue(forKey: victimSource) {
                victimStore.reset()
            }
        }
    }

    public func handleSidebarDestinationActivated(_ destination: SidebarDestination) {
        let now = Date()
        if lastActivatedDestination == destination && now.timeIntervalSince(lastActivatedAt) < 0.25 {
            return
        }
        lastActivatedDestination = destination
        lastActivatedAt = now

        let isReselectingCurrent = (selectedDestination == destination && submittedSearchQuery == nil && navigationPath.isEmpty)

        submittedSearchQuery = nil
        isSearchExpanded = false
        if destination != .subscriptions {
            selectedSubscriptionChannel = nil
        }
        selectedDestination = destination

        if !navigationPath.isEmpty {
            closeDetailStack()
        }

        destinationRefreshTask?.cancel()
        destinationRefreshTask = nil

        guard auth.isAuthenticated else { return }
        let generation = sessionGeneration

        if destination == .home {
            destinationRefreshTask = Task { [weak self] in
                guard let self, self.sessionGeneration == generation else { return }
                await self.syncSessionCookiesIfNeeded()
                guard !self.isSigningOut, self.sessionGeneration == generation, !Task.isCancelled else { return }
                await self.feedStore(for: .home).refresh(using: self.innerTube, force: true)
            }
        } else if destination == .playlists {
            destinationRefreshTask = Task { [weak self] in
                guard let self, self.sessionGeneration == generation else { return }
                await self.syncSessionCookiesIfNeeded()
                guard !self.isSigningOut, self.sessionGeneration == generation, !Task.isCancelled else { return }
                await self.refreshPlaylists(force: isReselectingCurrent)
            }
        } else if let source = destination.feedSource,
                  let existing = feedStores[source],
                  (isReselectingCurrent || existing.isStale(maxAge: 60)) {
            destinationRefreshTask = Task { [weak self] in
                guard let self, self.sessionGeneration == generation else { return }
                await self.syncSessionCookiesIfNeeded()
                guard !self.isSigningOut, self.sessionGeneration == generation, !Task.isCancelled else { return }
                await existing.refresh(using: self.innerTube, force: isReselectingCurrent)
            }
        }
    }

    public func openPlaylist(_ playlist: PlaylistSummary) {
        if containsWatchRoute(in: navigationPath), !playerEngine.isPictureInPictureActive {
            playerEngine.stop()
        }
        navigationPath = [.playlist(playlist)]
    }

    public func openVideo(_ video: VideoItem, startSeconds: TimeInterval = 0) {
        if playerEngine.isPictureInPictureActive {
            pictureInPictureRoute = nil
            playerEngine.exitPictureInPicture()
        }
        feedStores[.history]?.markStale()
        let route = WatchRoute(video: video, startSeconds: startSeconds)
        var next = navigationPath.filter {
            if case .watch = $0 { return false }
            return true
        }
        next.append(.watch(route))
        navigationPath = next
    }

    public func navigateBack() {
        guard !navigationPath.isEmpty else { return }
        let removed = navigationPath.removeLast()
        if case .watch = removed, !playerEngine.isPictureInPictureActive {
            playerEngine.stop()
        }
    }

    public func closeWatch() {
        var next = navigationPath
        while let last = next.last, case .watch = last {
            next.removeLast()
        }
        navigationPath = next
        if !playerEngine.isPictureInPictureActive {
            playerEngine.stop()
        }
    }

    public func closeDetailStack() {
        navigationPath.removeAll()
        if !playerEngine.isPictureInPictureActive {
            playerEngine.stop()
        }
    }

    public func togglePictureInPicture() {
        if playerEngine.isPictureInPictureActive {
            restoreFromPictureInPicture()
            return
        }
        for case .watch(let route) in navigationPath.reversed() {
            pictureInPictureRoute = route
            break
        }
        playerEngine.enterPictureInPicture()
    }

    public func restoreFromPictureInPicture() {
        guard playerEngine.isPictureInPictureActive else { return }
        let activeVideoId = playerEngine.currentVideoId
        let targetRoute: WatchRoute?
        if let activeVideoId, !activeVideoId.isEmpty {
            if let saved = pictureInPictureRoute, saved.video.id == activeVideoId {
                targetRoute = saved
            } else {
                targetRoute = WatchRoute(
                    video: VideoItem(
                        id: activeVideoId,
                        title: playerEngine.currentTitle,
                        channelName: playerEngine.currentChannelName
                    ),
                    startSeconds: 0
                )
            }
        } else {
            targetRoute = pictureInPictureRoute
        }
        pictureInPictureRoute = nil

        if let targetRoute {
            let alreadyShowing: Bool
            if case .watch(let current) = navigationPath.last {
                alreadyShowing = (current.video.id == targetRoute.video.id)
            } else {
                alreadyShowing = false
            }
            if !alreadyShowing {
                var next = navigationPath.filter {
                    if case .watch = $0 { return false }
                    return true
                }
                next.append(.watch(targetRoute))
                navigationPath = next
            }
        }

        playerEngine.exitPictureInPicture()
    }

    public func handlePictureInPictureClosed() {
        pictureInPictureRoute = nil
        if containsWatchRoute(in: navigationPath) {
            playerEngine.pause()
            playerEngine.exitPictureInPicture()
        } else {
            playerEngine.stop()
        }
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
        let activeNamespace = currentCacheNamespace
        let ownerChanged = (searchHistoryOwnerNamespace != activeNamespace)
        if ownerChanged {
            searchHistory.clear()
            searchHistoryOwnerNamespace = activeNamespace
            searchHistoryRemovedBeforeMergeQueries.removeAll()
        }
        searchHistoryClearedBeforeMerge = false
        searchHistoryRemovedBeforeMergeQueries.remove(trimmed)
        searchHistoryMutationVersion &+= 1
        searchText = trimmed
        searchHistory.record(trimmed)
        persistSearchHistory(namespace: activeNamespace, mergeDiskCache: ownerChanged)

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
        let activeNamespace = currentCacheNamespace
        let ownerChanged = (searchHistoryOwnerNamespace != activeNamespace)
        if ownerChanged {
            searchHistory.clear()
            searchHistoryOwnerNamespace = activeNamespace
            searchHistoryRemovedBeforeMergeQueries.removeAll()
            searchHistoryClearedBeforeMerge = false
        }
        searchHistoryMutationVersion &+= 1
        searchHistory.remove(query)
        if ownerChanged || pendingSearchHistoryDiskMergeNamespace == activeNamespace {
            searchHistoryRemovedBeforeMergeQueries.insert(query)
        }
        persistSearchHistory(namespace: activeNamespace, mergeDiskCache: ownerChanged)
    }

    public func clearSearchHistory() {
        let activeNamespace = currentCacheNamespace
        searchHistoryMutationVersion &+= 1
        searchHistory.clear()
        searchHistoryOwnerNamespace = activeNamespace
        pendingSearchHistoryDiskMergeNamespace = nil
        searchHistoryRemovedBeforeMergeQueries.removeAll()
        searchHistoryClearedBeforeMerge = (activeNamespace != nil)
        persistSearchHistory(namespace: activeNamespace, mergeDiskCache: false)
    }

    private func persistSearchHistory(namespace explicitNamespace: String? = nil, mergeDiskCache: Bool = false) {
        searchHistorySaveTask?.cancel()
        searchHistorySaveTaskID &+= 1
        guard let namespace = explicitNamespace ?? currentCacheNamespace else {
            searchHistorySaveTask = nil
            return
        }
        if mergeDiskCache {
            pendingSearchHistoryDiskMergeNamespace = namespace
        }
        let shouldMergeDiskCache = (pendingSearchHistoryDiskMergeNamespace == namespace)
        let mutationVersionAtSave = searchHistoryMutationVersion
        let snapshot = searchHistory
        let removedSnapshot = searchHistoryRemovedBeforeMergeQueries
        let clearedSnapshot = searchHistoryClearedBeforeMerge
        let cache = snapshotCache
        let generation = sessionGeneration
        let taskID = searchHistorySaveTaskID
        searchHistorySaveTask = Task { [weak self] in
            defer {
                if let self, self.searchHistorySaveTaskID == taskID {
                    self.searchHistorySaveTask = nil
                }
            }
            var historyToSave = snapshot
            if shouldMergeDiskCache {
                let cached = await cache.load(SearchHistory.self, key: "search_history", namespace: namespace)
                guard !Task.isCancelled else { return }
                if let self {
                    guard !self.isSigningOut,
                          self.sessionGeneration == generation,
                          self.currentCacheNamespace == namespace else {
                        return
                    }
                    let merged = Self.mergeDiskSearchHistory(
                        cached: cached,
                        current: self.searchHistory,
                        removedQueries: self.searchHistoryRemovedBeforeMergeQueries,
                        cleared: self.searchHistoryClearedBeforeMerge
                    )
                    if self.searchHistoryOwnerNamespace == namespace {
                        self.searchHistory = merged
                    }
                    historyToSave = merged
                    if self.pendingSearchHistoryDiskMergeNamespace == namespace {
                        self.pendingSearchHistoryDiskMergeNamespace = nil
                        self.searchHistoryRemovedBeforeMergeQueries.removeAll()
                        self.searchHistoryClearedBeforeMerge = false
                    }
                } else {
                    historyToSave = Self.mergeDiskSearchHistory(
                        cached: cached,
                        current: snapshot,
                        removedQueries: removedSnapshot,
                        cleared: clearedSnapshot
                    )
                }
            }
            guard !Task.isCancelled else { return }
            if let self {
                guard !self.isSigningOut,
                      self.sessionGeneration == generation,
                      self.currentCacheNamespace == namespace else {
                    return
                }
            }
            await cache.save(historyToSave, key: "search_history", namespace: namespace)
            if let self,
               !self.isSigningOut,
               self.sessionGeneration == generation,
               self.currentCacheNamespace == namespace,
               self.searchHistoryOwnerNamespace == namespace,
               self.searchHistoryMutationVersion == mutationVersionAtSave {
                self.searchHistoryClearedBeforeMerge = false
            }
        }
    }

    private static func mergeDiskSearchHistory(
        cached: SearchHistory?,
        current: SearchHistory,
        removedQueries: Set<String>,
        cleared: Bool
    ) -> SearchHistory {
        guard !cleared, let cached else {
            return current
        }
        var combined = current.queries
        var seenLower = Set(combined.map { $0.lowercased() })
        for query in cached.queries {
            if combined.count >= SearchHistory.maxCount { break }
            let lower = query.lowercased()
            if removedQueries.contains(query) || seenLower.contains(lower) {
                continue
            }
            seenLower.insert(lower)
            combined.append(query)
        }
        return SearchHistory(queries: combined)
    }

    // MARK: - Watch Later

    public func makeWatchStore(for video: VideoItem) -> WatchStore {
        let generation = sessionGeneration
        let expectedNamespace = currentCacheNamespace
        return WatchStore(
            video: video,
            initialSavedToWatchLater: isVideoInWatchLater(video.id),
            watchLaterLookup: { [weak self] videoId in
                guard let self,
                      !self.isSigningOut,
                      self.sessionGeneration == generation,
                      self.currentCacheNamespace == expectedNamespace else {
                    return false
                }
                return self.isVideoInWatchLater(videoId)
            },
            onWatchLaterChanged: { [weak self] videoId, saved in
                self?.updateWatchLaterStatus(
                    videoId: videoId,
                    saved: saved,
                    expectedSessionGeneration: generation,
                    expectedCacheNamespace: expectedNamespace
                )
            }
        )
    }

    public func isVideoInWatchLater(_ videoId: String) -> Bool {
        guard !isSigningOut,
              let activeNamespace = currentCacheNamespace,
              watchLaterOwnerNamespace == activeNamespace else {
            return false
        }
        return watchLaterVideoIDs.contains(videoId)
    }

    public func updateWatchLaterStatus(
        videoId: String,
        saved: Bool,
        expectedSessionGeneration: UInt64? = nil,
        expectedCacheNamespace: String? = nil
    ) {
        guard !isSigningOut,
              auth.isAuthenticated,
              let activeNamespace = currentCacheNamespace else {
            return
        }
        if let expectedSessionGeneration, expectedSessionGeneration != sessionGeneration {
            return
        }
        if let expectedCacheNamespace, expectedCacheNamespace != activeNamespace {
            return
        }
        let ownerChanged = watchLaterOwnerNamespace != activeNamespace
        if ownerChanged {
            watchLaterVideoIDs.removeAll()
            watchLaterOwnerNamespace = activeNamespace
            watchLaterRemovedBeforeMergeIDs.removeAll()
            watchLaterLocalMutations.removeAll()
        }
        watchLaterMutationVersion &+= 1
        watchLaterLocalMutations[videoId] = (version: watchLaterMutationVersion, saved: saved)
        if saved {
            watchLaterVideoIDs.insert(videoId)
            if ownerChanged || pendingWatchLaterDiskMergeNamespace == activeNamespace {
                watchLaterRemovedBeforeMergeIDs.remove(videoId)
            }
        } else {
            watchLaterVideoIDs.remove(videoId)
            if ownerChanged || pendingWatchLaterDiskMergeNamespace == activeNamespace {
                watchLaterRemovedBeforeMergeIDs.insert(videoId)
            }
        }
        persistWatchLaterIDs(namespace: activeNamespace, mergeDiskCache: ownerChanged)
        feedStores[.watchLater]?.reset()
    }

    private func persistWatchLaterIDs(namespace explicitNamespace: String? = nil, mergeDiskCache: Bool = false) {
        watchLaterSaveTask?.cancel()
        watchLaterSaveTaskID &+= 1
        guard let namespace = explicitNamespace ?? currentCacheNamespace else {
            watchLaterSaveTask = nil
            return
        }
        if mergeDiskCache {
            pendingWatchLaterDiskMergeNamespace = namespace
        }
        let shouldMergeDiskCache = pendingWatchLaterDiskMergeNamespace == namespace
        let snapshot = watchLaterVideoIDs
        let cache = snapshotCache
        let generation = sessionGeneration
        let taskID = watchLaterSaveTaskID
        watchLaterSaveTask = Task { [weak self] in
            defer {
                if let self, self.watchLaterSaveTaskID == taskID {
                    self.watchLaterSaveTask = nil
                }
            }
            var idsToSave = snapshot
            if shouldMergeDiskCache {
                let cached = await cache.load(Set<String>.self, key: "watch_later_ids", namespace: namespace) ?? []
                guard !Task.isCancelled else { return }
                if let self {
                    guard !self.isSigningOut,
                          self.sessionGeneration == generation,
                          self.currentCacheNamespace == namespace else {
                        return
                    }
                    let filteredCached = cached.subtracting(self.watchLaterRemovedBeforeMergeIDs)
                    if self.watchLaterOwnerNamespace == namespace {
                        self.watchLaterVideoIDs.formUnion(filteredCached)
                    }
                    idsToSave.formUnion(filteredCached)
                    if self.pendingWatchLaterDiskMergeNamespace == namespace {
                        self.pendingWatchLaterDiskMergeNamespace = nil
                        self.watchLaterRemovedBeforeMergeIDs.removeAll()
                    }
                }
            }
            guard !Task.isCancelled else { return }
            if let self {
                guard !self.isSigningOut,
                      self.sessionGeneration == generation,
                      self.currentCacheNamespace == namespace else {
                    return
                }
            }
            await cache.save(idsToSave, key: "watch_later_ids", namespace: namespace)
        }
    }

    public func saveToWatchLater(videoId: String) async {
        guard !isSigningOut else { return }
        guard auth.isAuthenticated else {
            auth.isShowingLoginSheet = true
            return
        }
        let generation = sessionGeneration
        let expectedNamespace = currentCacheNamespace
        do {
            try await innerTube.editWatchLater(videoId: videoId, add: true)
            guard !isSigningOut,
                  generation == sessionGeneration,
                  currentCacheNamespace == expectedNamespace,
                  !Task.isCancelled,
                  auth.isAuthenticated else {
                return
            }
            updateWatchLaterStatus(
                videoId: videoId,
                saved: true,
                expectedSessionGeneration: generation,
                expectedCacheNamespace: expectedNamespace
            )
        } catch {
            // Preserve existing Watch Later state if network request fails.
        }
    }

    public func refreshActiveFeed() async {
        guard !isSigningOut else { return }
        let startGeneration = sessionGeneration
        await syncSessionCookiesIfNeeded()
        guard !isSigningOut, !Task.isCancelled, sessionGeneration == startGeneration else { return }
        await innerTube.bootstrapClientContextIfStale(maxAge: 1800)
        guard !isSigningOut, !Task.isCancelled, sessionGeneration == startGeneration else { return }

        if let topRoute = navigationPath.last {
            switch topRoute {
            case .playlist(let playlist):
                await feedStore(for: .playlist(playlist)).refresh(using: innerTube, force: true)
            case .watch:
                watchRefreshID = UUID()
            }
            return
        }

        if selectedDestination == .playlists && submittedSearchQuery == nil {
            await refreshPlaylists(force: true)
            return
        }

        guard let source = activeFeedSource else { return }

        if selectedDestination == .subscriptions && auth.isAuthenticated {
            async let meta: () = loadSidebarMetadata(force: true)
            async let feed: () = feedStore(for: source).refresh(using: innerTube, force: true)
            _ = await (meta, feed)
        } else {
            await feedStore(for: source).refresh(using: innerTube, force: true)
        }
    }

    public func handleSystemWakeOrNetworkRecovery() async {
        guard !isSigningOut else { return }
        let now = Date()
        guard now.timeIntervalSince(lastWakeRecoveryAt) >= 2 else { return }
        lastWakeRecoveryAt = now

        await innerTube.resetNetworkSession()
        await syncSessionCookiesIfNeeded()
        guard !isSigningOut, !Task.isCancelled else { return }
        await innerTube.bootstrapClientContextIfStale(maxAge: 300)
        guard !isSigningOut, !Task.isCancelled else { return }

        if auth.isAuthenticated,
           navigationPath.isEmpty,
           let source = activeFeedSource,
           let existing = feedStores[source],
           (existing.isLoading || existing.errorMessage != nil || existing.refreshErrorMessage != nil || existing.isStale(maxAge: 60)) {
            await existing.refresh(using: innerTube, force: true)
        }
    }

    public func handleAppDidBecomeActive() async {
        guard !isSigningOut, auth.isAuthenticated else { return }
        let now = Date()
        guard now.timeIntervalSince(lastActiveSyncAt) >= 30 else { return }
        lastActiveSyncAt = now

        await syncSessionCookiesIfNeeded()
        guard !isSigningOut, !Task.isCancelled else { return }
        await innerTube.bootstrapClientContextIfStale(maxAge: 1800)
        guard !isSigningOut, !Task.isCancelled else { return }

        if navigationPath.isEmpty,
           let source = activeFeedSource,
           let existing = feedStores[source],
           existing.isStale(maxAge: 300) {
            await existing.refresh(using: innerTube, force: false)
        }
    }

    private func containsWatchRoute(in path: [DetailRoute]) -> Bool {
        path.contains {
            if case .watch = $0 { return true }
            return false
        }
    }

    private func resetSessionPresentationAndState() {
        invalidateInFlightSessionWork()
        playerEngine.stop()
        resetPersonalAccountState()
    }

    private func resetPersonalAccountState() {
        selectedDestination = .home
        lastActivatedDestination = nil
        lastActivatedAt = .distantPast
        lastWebViewCookieSyncAt = .distantPast
        lastWakeRecoveryAt = .distantPast
        lastActiveSyncAt = .distantPast
        isSidebarPlaylistsExpanded = false
        navigationPath.removeAll()
        pictureInPictureRoute = nil
        selectedSubscriptionChannel = nil
        searchText = ""
        submittedSearchQuery = nil
        isSearchExpanded = false
        searchHistory.clear()
        searchHistoryOwnerNamespace = nil
        pendingSearchHistoryDiskMergeNamespace = nil
        searchHistoryRemovedBeforeMergeQueries.removeAll()
        searchHistoryClearedBeforeMerge = false
        accountInfo = nil
        accountAvatarImage = nil
        subscribedChannels = []
        userPlaylists = []
        playlistsOwnerNamespace = nil
        watchLaterVideoIDs.removeAll()
        watchLaterOwnerNamespace = nil
        pendingWatchLaterDiskMergeNamespace = nil
        watchLaterRemovedBeforeMergeIDs.removeAll()
        watchLaterLocalMutations.removeAll()
    }

    private func invalidateInFlightSessionWork() {
        sessionGeneration &+= 1
        sidebarMetadataRequestID &+= 1
        playlistRefreshRequestID &+= 1
        searchHistorySaveTaskID &+= 1
        watchLaterSaveTaskID &+= 1

        sidebarMetadataTask?.cancel()
        sidebarMetadataTask = nil
        playlistRefreshTask?.cancel()
        playlistRefreshTask = nil
        avatarLoadTask?.cancel()
        avatarLoadTask = nil
        destinationRefreshTask?.cancel()
        destinationRefreshTask = nil
        searchHistorySaveTask?.cancel()
        searchHistorySaveTask = nil
        watchLaterSaveTask?.cancel()
        watchLaterSaveTask = nil

        for task in playlistThumbnailTasks.values {
            task.cancel()
        }
        playlistThumbnailTasks.removeAll()
        attemptedPlaylistThumbnailIDs.removeAll()

        isLoadingSidebarMetadata = false
        isLoadingPlaylists = false

        resetAllFeeds()
    }

    private func resetAllFeeds() {
        for store in feedStores.values {
            store.reset()
        }
        feedStores.removeAll()
        feedStoreOrder.removeAll()
    }
}
