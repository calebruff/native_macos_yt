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

    public static func == (lhs: SidebarDestination, rhs: SidebarDestination) -> Bool {
        lhs.id == rhs.id
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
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
    case playlist(PlaylistSummary)

    public static func == (lhs: DetailRoute, rhs: DetailRoute) -> Bool {
        switch (lhs, rhs) {
        case (.playlist(let lhsPlaylist), .playlist(let rhsPlaylist)):
            return lhsPlaylist.id == rhsPlaylist.id
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .playlist(let playlist):
            hasher.combine(0)
            hasher.combine(playlist.id)
        }
    }
}

public struct VideoPlayerSessionSnapshot: Hashable, Sendable {
    public var currentTime: TimeInterval
    public var duration: TimeInterval
    public var playbackRate: Double
    public var isMuted: Bool
    public var mode: PlaybackMode
    public var wasPlaying: Bool

    public init(
        currentTime: TimeInterval = 0,
        duration: TimeInterval = 0,
        playbackRate: Double = 1.0,
        isMuted: Bool = false,
        mode: PlaybackMode = .minimalFallback,
        wasPlaying: Bool = false
    ) {
        self.currentTime = currentTime
        self.duration = duration
        self.playbackRate = playbackRate
        self.isMuted = isMuted
        self.mode = mode
        self.wasPlaying = wasPlaying
    }
}

public struct VideoTab: Identifiable, Hashable, Sendable {
    public let id: UUID
    public var video: VideoItem
    public var session: VideoPlayerSessionSnapshot

    public init(
        id: UUID = UUID(),
        video: VideoItem,
        session: VideoPlayerSessionSnapshot = VideoPlayerSessionSnapshot()
    ) {
        self.id = id
        self.video = video
        self.session = session
    }

    public static func formatTimestamp(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }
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
    public private(set) var openVideoTabs: [VideoTab] = []
    public private(set) var activeVideoTabID: UUID?
    public private(set) var activePlayerTabID: UUID?
    public private(set) var pictureInPictureTabID: UUID?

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
    private var library = AccountLibrary()
    public var watchLaterVideoIDs: Set<String> {
        library.namespace == currentCacheNamespace ? library.watchLater.ids : []
    }
    public private(set) var isLoadingSidebarMetadata = false
    public private(set) var isLoadingPlaylists = false
    public private(set) var openVideoTabVideoIDs: Set<String> = []
    private var feedStoresRevision: UInt64 = 0
    public private(set) var watchLaterActionError: String?
    public private(set) var playlistsError: String?
    public private(set) var sessionGeneration: UInt64 = 0
    public private(set) var isBootstrapping = false
    public private(set) var isAdBlockEnabled: Bool = true
    public private(set) var hasManualAdBlockOverride: Bool = false

    public var isStartupLoading: Bool {
        isBootstrapping || (auth.isCheckingSession && !auth.isAuthenticated)
    }

    public var isAdBlockUsingPremiumDefault: Bool {
        auth.isAuthenticated && accountInfo?.isPremium == true && !hasManualAdBlockOverride
    }

    @ObservationIgnored private let snapshotCache: SnapshotCache
    @ObservationIgnored private let thumbnailPipeline: ThumbnailPipeline
    @ObservationIgnored private let maxRetainedFeedStores: Int
    @ObservationIgnored private let userDefaults: UserDefaults
    private static let adBlockOverridesDefaultsKey = "vela.adBlockManualOverrideByAccount"

    @ObservationIgnored private var feedStores: [FeedSource: FeedStore] = [:]
    @ObservationIgnored private var feedStoreOrder: [FeedSource] = []
    @ObservationIgnored private var watchStoresByTabID: [UUID: WatchStore] = [:]
    @ObservationIgnored private let maxOpenVideoTabs = 15

    @ObservationIgnored private var bootstrapActiveCount = 0
    @ObservationIgnored private var isSigningOut = false
    @ObservationIgnored private var signOutTask: Task<Void, Never>?
    @ObservationIgnored private var playlistsOwnerNamespace: String?
    @ObservationIgnored private var playlistsLoadedFromNetworkNamespace: String?
    @ObservationIgnored private var accountInfoLoadedFromNetworkNamespace: String?
    @ObservationIgnored private var searchHistoryOwnerNamespace: String?
    @ObservationIgnored private var pendingWatchLaterDiskMergeNamespace: String?
    @ObservationIgnored private var channelsSaveTask: Task<Void, Never>?
    @ObservationIgnored private var channelsSaveTaskID: UInt64 = 0
    @ObservationIgnored private var pendingSearchHistoryDiskMergeNamespace: String?
    @ObservationIgnored private var searchHistoryRemovedBeforeMergeQueries: Set<String> = []
    @ObservationIgnored private var searchHistoryClearedBeforeMerge = false
    @ObservationIgnored private var searchHistoryMutationVersion: UInt64 = 0
    @ObservationIgnored private var sidebarMetadataTask: Task<Void, Never>?
    @ObservationIgnored private var playlistRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var playlistThumbnailTasks: [String: (id: UUID, task: Task<URL?, Never>)] = [:]
    @ObservationIgnored private var attemptedPlaylistThumbnailIDs: Set<String> = []
    @ObservationIgnored private var avatarLoadTask: Task<Void, Never>?
    @ObservationIgnored private var destinationRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var sessionTransitionTask: Task<Void, Never>?
    @ObservationIgnored private var sessionTransitionTaskID: UInt64 = 0
    @ObservationIgnored private var activeSessionTransitionNamespace: String?
    @ObservationIgnored private var appliedSessionNamespace: String?
    @ObservationIgnored private var videoTabAccessTick: UInt64 = 0
    @ObservationIgnored private var videoTabLastAccessedTick: [UUID: UInt64] = [:]
    @ObservationIgnored private var searchHistorySaveTask: Task<Void, Never>?
    @ObservationIgnored private var searchHistorySaveTaskID: UInt64 = 0
    @ObservationIgnored private var watchLaterSaveTask: Task<Void, Never>?
    @ObservationIgnored private var watchLaterSaveTaskID: UInt64 = 0
    @ObservationIgnored private var sidebarMetadataRequestID: UInt64 = 0
    @ObservationIgnored private var playlistRefreshRequestID: UInt64 = 0
    @ObservationIgnored private var playlistsStateWriteVersion: UInt64 = 0
    @ObservationIgnored private var lastCommittedPlaylistsReadVersion: UInt64 = 0
    @ObservationIgnored private var accountInfoWriteVersion: UInt64 = 0
    @ObservationIgnored private var externalSessionTransitionCount: UInt64 = 0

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
        updater: AppUpdateManager? = nil,
        userDefaults: UserDefaults = .standard
    ) {
        self.innerTube = innerTube
        self.playerEngine = playerEngine
        self.embedPlayerEngine = playerEngine as? YouTubeEmbedPlayerEngine
        self.auth = auth
        self.snapshotCache = snapshotCache
        self.thumbnailPipeline = thumbnailPipeline
        self.maxRetainedFeedStores = max(2, maxRetainedFeedStores)
        self.userDefaults = userDefaults
        let resolvedUpdater = updater ?? AppUpdateManager()
        self.updater = resolvedUpdater
        let initialNamespace = auth.credentials.cacheNamespace
        prepareLibrary(for: initialNamespace)
        self.playlistsOwnerNamespace = initialNamespace
        self.searchHistoryOwnerNamespace = nil
        self.appliedSessionNamespace = initialNamespace
        if let authManager = auth as? AuthSessionManager {
            authManager.onAccountWillChange = { [weak self] in
                self?.handleAccountWillChange()
            }
        }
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
            embed.onActiveVideoChanged = { [weak self] videoId, title, channelName in
                self?.handleEngineActiveVideoChanged(videoId: videoId, title: title, channelName: channelName)
            }
        }
        resolvedUpdater.onWillRestartForUpdate = { [weak self] in
            self?.playerEngine.stop()
        }
        syncAdBlockStateFromAccountContext()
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

    private var adBlockAccountKey: String {
        guard auth.isAuthenticated, !isSigningOut else {
            return "guest"
        }
        return auth.credentials.cacheNamespace ?? "authenticated"
    }

    private var defaultAdBlockEnabledForCurrentAccount: Bool {
        !(auth.isAuthenticated && !isSigningOut && accountInfo?.isPremium == true)
    }

    public func setAdBlockEnabled(_ enabled: Bool) {
        let previous = isAdBlockEnabled
        var overrides = (userDefaults.dictionary(forKey: Self.adBlockOverridesDefaultsKey) as? [String: Bool]) ?? [:]
        if enabled == defaultAdBlockEnabledForCurrentAccount {
            overrides.removeValue(forKey: adBlockAccountKey)
        } else {
            overrides[adBlockAccountKey] = enabled
        }
        if overrides.isEmpty {
            userDefaults.removeObject(forKey: Self.adBlockOverridesDefaultsKey)
        } else {
            userDefaults.set(overrides, forKey: Self.adBlockOverridesDefaultsKey)
        }

        syncAdBlockStateFromAccountContext()
        if isAdBlockEnabled != previous, embedPlayerEngine?.currentVideoId != nil {
            embedPlayerEngine?.reloadCurrentVideoPreservingPosition()
        }
    }

    public func resetAdBlockPreferenceToDefault() {
        let previous = isAdBlockEnabled
        var overrides = (userDefaults.dictionary(forKey: Self.adBlockOverridesDefaultsKey) as? [String: Bool]) ?? [:]
        overrides.removeValue(forKey: adBlockAccountKey)
        if overrides.isEmpty {
            userDefaults.removeObject(forKey: Self.adBlockOverridesDefaultsKey)
        } else {
            userDefaults.set(overrides, forKey: Self.adBlockOverridesDefaultsKey)
        }

        syncAdBlockStateFromAccountContext()
        if isAdBlockEnabled != previous, embedPlayerEngine?.currentVideoId != nil {
            embedPlayerEngine?.reloadCurrentVideoPreservingPosition()
        }
    }

    private func syncAdBlockStateFromAccountContext() {
        let overrides = (userDefaults.dictionary(forKey: Self.adBlockOverridesDefaultsKey) as? [String: Bool]) ?? [:]
        let override = overrides[adBlockAccountKey]
        hasManualAdBlockOverride = (override != nil)
        let effective = override ?? defaultAdBlockEnabledForCurrentAccount
        isAdBlockEnabled = effective
        playerEngine.setAdBlockEnabled(effective)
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

        let startExternalTransitions = externalSessionTransitionCount
        let startNamespace = currentCacheNamespace

        await auth.restoreSession()
        guard startExternalTransitions == externalSessionTransitionCount, !Task.isCancelled, !isSigningOut else { return }
        syncAdBlockStateFromAccountContext()

        await innerTube.updateCredentials(auth.credentials)
        guard startExternalTransitions == externalSessionTransitionCount, !Task.isCancelled, !isSigningOut else { return }

        if currentCacheNamespace != startNamespace {
            sessionGeneration &+= 1
            for store in watchStoresByTabID.values {
                store.cancelReads()
            }
            watchStoresByTabID.removeAll()
            resetAllFeeds()
        }
        appliedSessionNamespace = auth.isAuthenticated ? currentCacheNamespace : nil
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
        externalSessionTransitionCount &+= 1
        let targetNamespace = currentCacheNamespace
        if let existingTask = sessionTransitionTask,
           activeSessionTransitionNamespace == targetNamespace {
            await existingTask.value
            return
        }
        sessionTransitionTask?.cancel()
        sessionTransitionTaskID &+= 1
        let transitionID = sessionTransitionTaskID
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performAuthenticatedTransition()
        }
        sessionTransitionTask = task
        activeSessionTransitionNamespace = targetNamespace
        await task.value
        if sessionTransitionTaskID == transitionID {
            sessionTransitionTask = nil
            activeSessionTransitionNamespace = nil
        }
    }

    private func handleAccountWillChange() {
        guard !isSigningOut else { return }
        appliedSessionNamespace = nil
        resetSessionPresentationAndState()
    }

    private func performAuthenticatedTransition() async {
        guard !isSigningOut, !Task.isCancelled else { return }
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
            if library.namespace == targetNamespace, let pendingWatchLaterSave = watchLaterSaveTask {
                let awaitedID = watchLaterSaveTaskID
                await pendingWatchLaterSave.value
                if watchLaterSaveTaskID == awaitedID {
                    watchLaterSaveTask = nil
                }
                continue
            }
            if library.namespace == targetNamespace, let pendingChannelsSave = channelsSaveTask {
                let awaitedID = channelsSaveTaskID
                await pendingChannelsSave.value
                if channelsSaveTaskID == awaitedID {
                    channelsSaveTask = nil
                }
                continue
            }
            break
        }
        guard !isSigningOut, !Task.isCancelled else { return }
        resetSessionPresentationAndState()
        appliedSessionNamespace = auth.isAuthenticated ? currentCacheNamespace : nil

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
        if let existingTask = signOutTask {
            await existingTask.value
            return
        }

        isSigningOut = true
        externalSessionTransitionCount &+= 1
        sessionTransitionTaskID &+= 1
        sessionTransitionTask?.cancel()
        sessionTransitionTask = nil
        activeSessionTransitionNamespace = nil
        appliedSessionNamespace = nil

        resetSessionPresentationAndState()

        let task = Task { @MainActor in
            defer {
                self.isSigningOut = false
                self.signOutTask = nil
            }
            await self.innerTube.updateCredentials(AuthCredentials(cookieHeader: ""))
            await self.auth.signOut()
            self.resetSessionPresentationAndState()
            await self.snapshotCache.clearAll()
        }
        signOutTask = task
        await task.value
    }

    private func loadCachedAccountState(namespace: String, generation: UInt64) async {
        let cachedChannels = await snapshotCache.load([ChannelSummary].self, key: "subscribed_channels", namespace: namespace)
        guard !isSigningOut, generation == sessionGeneration, !Task.isCancelled, currentCacheNamespace == namespace else { return }
        prepareLibrary(for: namespace)
        if let cachedChannels {
            library.subscriptions.seed(Set(cachedChannels.map(\.id)))
            mergeChannelSummaries(subscribedChannels + cachedChannels)
        }

        let playlistsWriteVersionAtStart = playlistsStateWriteVersion
        let cachedPlaylists = await snapshotCache.load([PlaylistSummary].self, key: "user_playlists", namespace: namespace)
        guard !isSigningOut, generation == sessionGeneration, !Task.isCancelled, currentCacheNamespace == namespace else { return }
        if playlistsLoadedFromNetworkNamespace != namespace,
           (playlistsStateWriteVersion == playlistsWriteVersionAtStart || playlistsOwnerNamespace != namespace) {
            userPlaylists = cachedPlaylists ?? []
            playlistsOwnerNamespace = namespace
        }

        let accountInfoWriteVersionAtStart = accountInfoWriteVersion
        let cachedAccount = await snapshotCache.load(AccountInfo.self, key: "account_info", namespace: namespace)
        guard !isSigningOut, generation == sessionGeneration, !Task.isCancelled, currentCacheNamespace == namespace else { return }
        if accountInfoLoadedFromNetworkNamespace != namespace,
           accountInfoWriteVersion == accountInfoWriteVersionAtStart {
            if let cachedAccount {
                accountInfo = cachedAccount
                loadAccountAvatar(for: cachedAccount, generation: generation)
            } else {
                accountInfo = nil
                accountAvatarImage = nil
            }
            syncAdBlockStateFromAccountContext()
        }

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
        } else if searchHistoryOwnerNamespace == namespace {
            // Preserve in-memory history already active for this namespace (loaded, cleared, or mutated).
            if searchHistoryClearedBeforeMerge {
                pendingSearchHistoryDiskMergeNamespace = nil
                searchHistoryRemovedBeforeMergeQueries.removeAll()
                searchHistoryClearedBeforeMerge = false
                persistSearchHistory(namespace: namespace, mergeDiskCache: false)
            }
        } else {
            pendingSearchHistoryDiskMergeNamespace = nil
            searchHistoryRemovedBeforeMergeQueries.removeAll()
            searchHistoryClearedBeforeMerge = false
            searchHistory = cachedHistory ?? SearchHistory()
            searchHistoryOwnerNamespace = namespace
        }

        let cachedWatchLater = await snapshotCache.load(Set<String>.self, key: "watch_later_ids", namespace: namespace)
        guard !isSigningOut, generation == sessionGeneration, !Task.isCancelled, currentCacheNamespace == namespace else { return }
        library.watchLater.seed(cachedWatchLater ?? [])
        pendingWatchLaterDiskMergeNamespace = nil
    }

    public func syncSessionCookiesIfNeeded() async {
        if let existingTransition = sessionTransitionTask {
            await existingTransition.value
        }
        if !isSigningOut, auth.isAuthenticated, currentCacheNamespace != appliedSessionNamespace {
            await onAuthenticated()
            return
        }
        guard !isSigningOut else { return }
        if !auth.isAuthenticated {
            if appliedSessionNamespace != nil {
                await handleSessionExpired()
            }
            return
        }
        let generation = sessionGeneration
        switch await auth.syncSessionCookies() {
        case .unchanged, .cookiesRefreshed:
            if auth.isAuthenticated, currentCacheNamespace != appliedSessionNamespace {
                await onAuthenticated()
            } else if !auth.isAuthenticated, appliedSessionNamespace != nil {
                await handleSessionExpired()
            }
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
        guard !isSigningOut else { return }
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
        externalSessionTransitionCount &+= 1
        appliedSessionNamespace = nil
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
        if let existingTask = sidebarMetadataTask, !existingTask.isCancelled {
            if !force {
                await existingTask.value
                return
            }
            existingTask.cancel()
            sidebarMetadataTask = nil
        }
        let generation = sessionGeneration
        sidebarMetadataRequestID &+= 1
        let requestID = sidebarMetadataRequestID
        playlistsStateWriteVersion &+= 1
        let playlistsWriteVersion = playlistsStateWriteVersion
        guard let namespace = currentCacheNamespace else { return }
        prepareLibrary(for: namespace)
        let sidebarRead = library.watchLater.beginRead()
        let channelsRead = library.subscriptions.beginRead()
        isLoadingSidebarMetadata = true

        let client = innerTube
        let task = Task<Void, Never> { @MainActor [weak self] in
            defer {
                if let self, self.sessionGeneration == generation, self.sidebarMetadataRequestID == requestID {
                    self.sidebarMetadataTask = nil
                    self.isLoadingSidebarMetadata = false
                }
            }

            async let channelsTask: SubscriptionPage? = try? client.fetchSubscriptionPage()
            async let playlistsTask: [PlaylistSummary]? = try? client.fetchUserPlaylists()
            async let accountTask: AccountInfo? = try? client.fetchAccountInfo()
            async let watchLaterTask: FeedPage? = try? client.fetchPlaylist(playlistId: "WL", continuation: nil)
            let (subscriptions, playlists, account, watchLaterPage) = await (
                channelsTask, playlistsTask, accountTask, watchLaterTask
            )

            guard let self,
                  !self.isSigningOut,
                  generation == self.sessionGeneration,
                  self.sidebarMetadataRequestID == requestID,
                  !Task.isCancelled,
                  self.auth.isAuthenticated,
                  self.currentCacheNamespace == namespace else {
                return
            }

            if let subscriptions {
                let membership = self.library.subscriptions
                membership.applyPage(
                    Set(subscriptions.channels.map(\.id)),
                    at: channelsRead,
                    complete: subscriptions.isComplete
                )
                let unsubscribedChanged = membership.observeBatch(
                    subscriptions.unsubscribedIDs,
                    value: false,
                    at: channelsRead
                )
                self.mergeChannelSummaries(subscriptions.channels + self.subscribedChannels)
                self.persistSubscribedChannels(self.subscribedChannels, namespace: namespace)
                if unsubscribedChanged {
                    self.feedStores[.subscriptions]?.markStale()
                }
            }
            guard !self.isSigningOut,
                  generation == self.sessionGeneration,
                  self.sidebarMetadataRequestID == requestID,
                  !Task.isCancelled,
                  self.auth.isAuthenticated,
                  self.currentCacheNamespace == namespace else { return }

            if let playlists, playlistsWriteVersion > self.lastCommittedPlaylistsReadVersion {
                if let existingPlaylists = await self.resolvePlaylistsForMerge(namespace: namespace, generation: generation),
                   !self.isSigningOut,
                   generation == self.sessionGeneration,
                   self.sidebarMetadataRequestID == requestID,
                   playlistsWriteVersion > self.lastCommittedPlaylistsReadVersion,
                   !Task.isCancelled,
                   self.auth.isAuthenticated,
                   self.currentCacheNamespace == namespace {
                    self.lastCommittedPlaylistsReadVersion = max(self.lastCommittedPlaylistsReadVersion, playlistsWriteVersion)
                    self.mergePlaylistsPreservingThumbnails(playlists, existing: existingPlaylists)
                    self.playlistsOwnerNamespace = namespace
                    self.playlistsLoadedFromNetworkNamespace = namespace
                    self.playlistsError = nil
                    await self.snapshotCache.save(self.userPlaylists, key: "user_playlists", namespace: namespace)
                }
            }
            guard !self.isSigningOut,
                  generation == self.sessionGeneration,
                  self.sidebarMetadataRequestID == requestID,
                  !Task.isCancelled,
                  self.auth.isAuthenticated,
                  self.currentCacheNamespace == namespace else { return }

            if let page = watchLaterPage {
                let complete = page.continuation == nil
                if !complete, self.pendingWatchLaterDiskMergeNamespace == namespace {
                    let cached = await self.snapshotCache.load(Set<String>.self, key: "watch_later_ids", namespace: namespace)
                    guard !self.isSigningOut, generation == self.sessionGeneration, self.sidebarMetadataRequestID == requestID,
                          !Task.isCancelled, self.auth.isAuthenticated, self.currentCacheNamespace == namespace else { return }
                    self.library.watchLater.seed(cached ?? [])
                }
                let membership = self.library.watchLater
                if membership.applyPage(Set(page.items.map(\.id)), at: sidebarRead, complete: complete) {
                    self.feedStores[.watchLater]?.receiveWatchLaterPage(
                        page, readVersion: sidebarRead,
                        isVisible: self.activeVideoTabID == nil && self.navigationPath.isEmpty && self.activeFeedSource == .watchLater
                    )
                    self.watchLaterSaveTask?.cancel()
                    self.watchLaterSaveTask = nil
                    self.pendingWatchLaterDiskMergeNamespace = nil
                    await self.snapshotCache.save(membership.ids, key: "watch_later_ids", namespace: namespace)
                }
            }
            guard !self.isSigningOut,
                  generation == self.sessionGeneration,
                  self.sidebarMetadataRequestID == requestID,
                  !Task.isCancelled,
                  self.auth.isAuthenticated,
                  self.currentCacheNamespace == namespace else { return }

            if let account {
                self.accountInfoWriteVersion &+= 1
                self.accountInfoLoadedFromNetworkNamespace = namespace
                self.accountInfo = account
                self.loadAccountAvatar(for: account, generation: generation)
                self.syncAdBlockStateFromAccountContext()
                await self.snapshotCache.save(account, key: "account_info", namespace: namespace)
            }
        }
        sidebarMetadataTask = task
        await task.value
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
        if let existingTask = playlistRefreshTask, !existingTask.isCancelled {
            if !force {
                await existingTask.value
                return
            }
            existingTask.cancel()
            playlistRefreshTask = nil
        }
        let generation = sessionGeneration
        playlistRefreshRequestID &+= 1
        let requestID = playlistRefreshRequestID
        playlistsStateWriteVersion &+= 1
        let playlistsWriteVersion = playlistsStateWriteVersion
        guard let namespace = currentCacheNamespace else { return }
        isLoadingPlaylists = true
        playlistsError = nil

        let client = innerTube
        let task = Task<Void, Never> { @MainActor [weak self] in
            defer {
                if let self, self.sessionGeneration == generation, self.playlistRefreshRequestID == requestID {
                    self.playlistRefreshTask = nil
                    self.isLoadingPlaylists = false
                }
            }

            do {
                let playlists = try await client.fetchUserPlaylists()
                guard let self,
                      !self.isSigningOut,
                      generation == self.sessionGeneration,
                      self.playlistRefreshRequestID == requestID,
                      playlistsWriteVersion > self.lastCommittedPlaylistsReadVersion,
                      !Task.isCancelled,
                      self.auth.isAuthenticated,
                      self.currentCacheNamespace == namespace else {
                    return
                }

                guard let existingPlaylists = await self.resolvePlaylistsForMerge(namespace: namespace, generation: generation),
                      !self.isSigningOut,
                      generation == self.sessionGeneration,
                      self.playlistRefreshRequestID == requestID,
                      playlistsWriteVersion > self.lastCommittedPlaylistsReadVersion,
                      !Task.isCancelled,
                      self.auth.isAuthenticated,
                      self.currentCacheNamespace == namespace else {
                    return
                }
                self.lastCommittedPlaylistsReadVersion = max(self.lastCommittedPlaylistsReadVersion, playlistsWriteVersion)
                self.attemptedPlaylistThumbnailIDs.removeAll()
                self.mergePlaylistsPreservingThumbnails(playlists, existing: existingPlaylists)
                self.playlistsOwnerNamespace = namespace
                self.playlistsLoadedFromNetworkNamespace = namespace
                self.playlistsError = nil
                await self.snapshotCache.save(self.userPlaylists, key: "user_playlists", namespace: namespace)
            } catch {
                if error is CancellationError || Task.isCancelled {
                    return
                }
                guard let self,
                      !self.isSigningOut,
                      generation == self.sessionGeneration,
                      self.playlistRefreshRequestID == requestID,
                      playlistsWriteVersion > self.lastCommittedPlaylistsReadVersion,
                      self.auth.isAuthenticated,
                      self.currentCacheNamespace == namespace else {
                    return
                }
                self.playlistsError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
        playlistRefreshTask = task
        await task.value
    }

    public func loadLatestThumbnailIfNeeded(for playlist: PlaylistSummary) async {
        guard !isSigningOut,
              auth.isAuthenticated,
              let namespace = currentCacheNamespace,
              playlistsOwnerNamespace == namespace else { return }
        let generation = sessionGeneration
        let playlistID = playlist.id

        while let existing = playlistThumbnailTasks[playlistID] {
            let wasCancelledAtEntry = existing.task.isCancelled
            _ = await existing.task.value
            guard !isSigningOut,
                  generation == sessionGeneration,
                  !Task.isCancelled,
                  auth.isAuthenticated,
                  currentCacheNamespace == namespace,
                  playlistsOwnerNamespace == namespace else {
                return
            }
            if existing.task.isCancelled || wasCancelledAtEntry {
                if playlistThumbnailTasks[playlistID]?.id == existing.id {
                    playlistThumbnailTasks[playlistID] = nil
                    attemptedPlaylistThumbnailIDs.remove(playlistID)
                }
                continue
            }
            return
        }

        guard !attemptedPlaylistThumbnailIDs.contains(playlistID) else { return }
        guard let current = userPlaylists.first(where: { $0.id == playlistID }),
              current.thumbnailURL == nil else {
            return
        }

        attemptedPlaylistThumbnailIDs.insert(playlistID)
        let requestID = UUID()
        let client = innerTube
        let task = Task<URL?, Never> {
            try? await client.fetchPlaylistLatestThumbnail(playlistId: playlistID)
        }
        playlistThumbnailTasks[playlistID] = (id: requestID, task: task)

        let thumbURL = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }

        if generation == sessionGeneration && playlistThumbnailTasks[playlistID]?.id == requestID {
            playlistThumbnailTasks[playlistID] = nil
            if Task.isCancelled || task.isCancelled {
                attemptedPlaylistThumbnailIDs.remove(playlistID)
                return
            }
        } else if Task.isCancelled || task.isCancelled {
            return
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
        let targetPixels = ThumbnailPipeline.targetPixelSize(
            points: ThumbnailPipeline.defaultCardThumbnailPoints,
            displayScale: ThumbnailPipeline.defaultDisplayScale()
        )
        await thumbnailPipeline.prefetch(urls: [thumbURL], maxPixelSize: targetPixels)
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

    public var activeVideoTab: VideoTab? {
        guard let activeVideoTabID else { return nil }
        return openVideoTabs.first { $0.id == activeVideoTabID }
    }

    public var activePlayerTab: VideoTab? {
        guard let activePlayerTabID else { return nil }
        return openVideoTabs.first { $0.id == activePlayerTabID }
    }

    private func syncOpenVideoTabVideoIDs() {
        let nextIDs = Set(openVideoTabs.map { $0.video.id })
        if openVideoTabVideoIDs != nextIDs {
            openVideoTabVideoIDs = nextIDs
        }
    }

    public var canNavigateBack: Bool {
        activeVideoTabID != nil || !navigationPath.isEmpty
    }

    public var browseTabTitle: String {
        if let lastRoute = navigationPath.last {
            switch lastRoute {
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

    public var browseTabIcon: String {
        if let lastRoute = navigationPath.last {
            switch lastRoute {
            case .playlist:
                return "list.bullet.rectangle"
            }
        }
        if let query = submittedSearchQuery, !query.isEmpty {
            return "magnifyingglass"
        }
        if selectedDestination == .subscriptions, selectedSubscriptionChannel != nil {
            return "person.crop.circle"
        }
        return selectedDestination.systemImage
    }

    public func isTabLoadedInPlayer(_ tabID: UUID) -> Bool {
        activePlayerTabID == tabID
    }

    public func isTabInPictureInPicture(_ tabID: UUID) -> Bool {
        guard playerEngine.isPictureInPictureActive else { return false }
        if let pictureInPictureTabID {
            return pictureInPictureTabID == tabID
        }
        return activePlayerTabID == tabID
    }

    public func effectiveTime(for tab: VideoTab) -> TimeInterval {
        if activePlayerTabID == tab.id {
            return max(0, playerEngine.currentTime)
        }
        return max(0, tab.session.currentTime)
    }

    public func effectiveDuration(for tab: VideoTab) -> TimeInterval {
        if activePlayerTabID == tab.id {
            return max(playerEngine.duration, tab.session.duration)
        }
        return max(0, tab.session.duration)
    }

    public var isActiveFeedRefreshing: Bool {
        let _ = sessionGeneration
        let _ = feedStoresRevision
        if activeVideoTabID != nil {
            return false
        }
        if let topRoute = navigationPath.last {
            switch topRoute {
            case .playlist(let playlist):
                return feedStores[.playlist(playlist)]?.isLoading ?? false
            }
        }
        if selectedDestination == .playlists && submittedSearchQuery == nil {
            return isLoadingPlaylists
        }
        return activeFeedSource.flatMap { feedStores[$0]?.isLoading } ?? false
    }

    public var currentScreenTitle: String {
        if let activeTab = activeVideoTab {
            return activeTab.video.title
        }
        return browseTabTitle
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

        let membership: LibraryMembership?
        switch source {
        case .watchLater, .liked:
            prepareLibrary(for: expectedNamespace)
            membership = source == .watchLater ? library.watchLater : library.likes
        default:
            membership = nil
        }
        let isActive: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return !self.isSigningOut && self.sessionGeneration == generation
                && self.currentCacheNamespace == expectedNamespace
        }
        let created = FeedStore(
            source: source,
            snapshotCache: snapshotCache,
            thumbnailPipeline: thumbnailPipeline,
            cacheNamespace: expectedNamespace,
            onFeedPageLoaded: { [weak self] outcome in
                guard let self, source == .watchLater, isActive(), let expectedNamespace else { return }
                if self.library.watchLater.lastCompletePage == outcome.readVersionAtStart {
                    self.pendingWatchLaterDiskMergeNamespace = nil
                }
                self.persistWatchLaterIDs(namespace: expectedNamespace)
                // The user may already have returned while the stale first page
                // was in flight. In that case there is no new appearance task.
                if outcome.isFullRefresh, self.activeFeedSource == .watchLater {
                    self.refreshLibraryFeedIfNeededOnBrowseView()
                }
            },
            isSessionActive: isActive,
            shouldCommitPage: { _ in membership == nil || (isActive() && expectedNamespace != nil) }
        )
        created.libraryMembership = membership
        feedStores[source] = created
        feedStoresRevision &+= 1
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
                feedStoresRevision &+= 1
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

        let isReselectingCurrent = (activeVideoTabID == nil && selectedDestination == destination && submittedSearchQuery == nil && navigationPath.isEmpty)

        submittedSearchQuery = nil
        isSearchExpanded = false
        if destination != .subscriptions {
            selectedSubscriptionChannel = nil
        }
        selectedDestination = destination

        if activeVideoTabID != nil || !navigationPath.isEmpty {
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
        } else if let source = activeFeedSource,
                  let existing = feedStores[source],
                  isReselectingCurrent || existing.isStale(maxAge: 60) || existing.needsRefreshAfterInsertion {
            destinationRefreshTask = Task { [weak self] in
                guard let self, self.sessionGeneration == generation else { return }
                await self.syncSessionCookiesIfNeeded()
                guard !self.isSigningOut, self.sessionGeneration == generation, !Task.isCancelled else { return }
                if isReselectingCurrent {
                    await existing.refresh(using: self.innerTube, force: true)
                } else if existing.needsRefreshAfterInsertion {
                    await existing.refreshAfterInsertion(using: self.innerTube)
                } else if existing.isStale(maxAge: 60) {
                    await existing.refresh(using: self.innerTube)
                }
            }
        }
    }

    public func openPlaylist(_ playlist: PlaylistSummary) {
        selectBrowseTab()
        navigationPath = [.playlist(playlist)]
    }

    public func openVideo(_ video: VideoItem, startSeconds: TimeInterval = 0) {
        let tab = upsertVideoTab(video, startSeconds: startSeconds)
        activeVideoTabID = tab.id
        let explicitStart = startSeconds > 0 ? startSeconds : nil
        activatePlayback(for: tab.id, startSeconds: explicitStart)
    }

    @discardableResult
    public func openVideoInBackgroundTab(_ video: VideoItem, startSeconds: TimeInterval = 0) -> VideoTab {
        upsertVideoTab(video, startSeconds: startSeconds)
    }

    public func selectVideoTab(_ tabID: UUID, autoStartIfIdle: Bool = true) {
        guard openVideoTabs.contains(where: { $0.id == tabID }) else { return }
        captureActivePlayerSession()
        markVideoTabAccessed(tabID)
        activeVideoTabID = tabID

        if activePlayerTabID == nil {
            if autoStartIfIdle {
                activatePlayback(for: tabID)
            }
        } else if activePlayerTabID == tabID && playerEngine.isPictureInPictureActive {
            pictureInPictureTabID = nil
            pictureInPictureRoute = nil
            playerEngine.exitPictureInPicture()
        }
    }

    public func selectBrowseTab() {
        captureActivePlayerSession()
        activeVideoTabID = nil
        refreshLibraryFeedIfNeededOnBrowseView()
    }

    private func refreshLibraryFeedIfNeededOnBrowseView() {
        if activeVideoTabID == nil,
           navigationPath.isEmpty,
           activeFeedSource == .watchLater {
            feedStores[.watchLater]?.applyPendingWatchLaterPageIfNeeded()
        }
        guard !isSigningOut,
              auth.isAuthenticated,
              activeVideoTabID == nil,
              navigationPath.isEmpty,
              let source = activeFeedSource, let feed = feedStores[source],
              feed.needsRefreshAfterInsertion else { return }
        let generation = sessionGeneration
        destinationRefreshTask?.cancel()
        destinationRefreshTask = Task { [weak self] in
            guard let self, self.sessionGeneration == generation else { return }
            await self.syncSessionCookiesIfNeeded()
            guard !self.isSigningOut, self.sessionGeneration == generation, !Task.isCancelled else { return }
            await feed.refreshAfterInsertion(using: self.innerTube)
        }
    }

    public func activatePlayback(
        for tabID: UUID,
        startSeconds: TimeInterval? = nil,
        preferredMode: PlaybackMode? = nil
    ) {
        guard openVideoTabs.contains(where: { $0.id == tabID }) else { return }

        if activePlayerTabID != nil {
            captureActivePlayerSession()
            if playerEngine.isPictureInPictureActive {
                pictureInPictureTabID = nil
                pictureInPictureRoute = nil
                playerEngine.exitPictureInPicture()
            }
        }

        markVideoTabAccessed(tabID)

        guard let index = openVideoTabs.firstIndex(where: { $0.id == tabID }) else { return }
        var tab = openVideoTabs[index]
        let start = max(0, startSeconds ?? tab.session.currentTime)
        let mode = preferredMode ?? tab.session.mode
        let rate = (tab.session.playbackRate.isFinite && tab.session.playbackRate > 0) ? tab.session.playbackRate : 1.0
        let muted = tab.session.isMuted
        if let startSeconds {
            tab.session.currentTime = max(0, startSeconds)
        }
        tab.session.mode = mode
        tab.session.wasPlaying = true
        openVideoTabs[index] = tab

        let switchingTabs = activePlayerTabID != tabID
        activePlayerTabID = tabID
        feedStores[.history]?.markStale()
        // load() may reuse the same player, even across tabs after autoplay.
        // A different tab owns its own position, including zero.
        if (switchingTabs || startSeconds != nil), playerEngine.currentVideoId == tab.video.id {
            playerEngine.seek(to: start)
        }
        playerEngine.load(
            videoId: tab.video.id,
            title: tab.video.title,
            channelName: tab.video.channelName,
            startSeconds: start,
            playbackRate: rate,
            isMuted: muted,
            preferredMode: mode
        )
    }

    public func reloadPlayback(for tabID: UUID) {
        guard openVideoTabs.contains(where: { $0.id == tabID }) else { return }
        if activePlayerTabID == tabID {
            if let embedPlayerEngine, embedPlayerEngine.currentVideoId != nil {
                embedPlayerEngine.reloadCurrentVideoPreservingPosition()
            } else {
                captureActivePlayerSession()
                activatePlayback(for: tabID)
            }
        } else {
            activatePlayback(for: tabID)
        }
    }

    public func seekInTab(_ tabID: UUID, to seconds: TimeInterval) {
        let clamped = max(0, seconds)
        if activePlayerTabID == tabID {
            playerEngine.seek(to: clamped)
            captureActivePlayerSession()
        } else {
            activatePlayback(for: tabID, startSeconds: clamped)
        }
    }

    public func closeVideoTab(_ tabID: UUID) {
        guard let index = openVideoTabs.firstIndex(where: { $0.id == tabID }) else { return }
        let wasActiveTab = (activeVideoTabID == tabID)
        let wasPlayerTab = (activePlayerTabID == tabID)

        openVideoTabs.remove(at: index)
        syncOpenVideoTabVideoIDs()
        watchStoresByTabID.removeValue(forKey: tabID)?.cancelReads()
        videoTabLastAccessedTick.removeValue(forKey: tabID)

        if pictureInPictureTabID == tabID {
            pictureInPictureTabID = nil
        }
        if wasPlayerTab {
            activePlayerTabID = nil
            pictureInPictureRoute = nil
            playerEngine.stop()
        }

        if wasActiveTab {
            if openVideoTabs.isEmpty {
                activeVideoTabID = nil
                refreshLibraryFeedIfNeededOnBrowseView()
            } else {
                let nextIndex = min(index, openVideoTabs.count - 1)
                selectVideoTab(openVideoTabs[nextIndex].id, autoStartIfIdle: false)
            }
        }
    }

    public func closeActiveVideoTab() {
        guard let activeVideoTabID else { return }
        closeVideoTab(activeVideoTabID)
    }

    public func closeAllVideoTabs() {
        openVideoTabs.removeAll()
        syncOpenVideoTabVideoIDs()
        for store in watchStoresByTabID.values {
            store.cancelReads()
        }
        watchStoresByTabID.removeAll()
        videoTabAccessTick = 0
        videoTabLastAccessedTick.removeAll()
        activeVideoTabID = nil
        activePlayerTabID = nil
        pictureInPictureTabID = nil
        pictureInPictureRoute = nil
        playerEngine.stop()
        refreshLibraryFeedIfNeededOnBrowseView()
    }

    public func selectNextTab() {
        guard !openVideoTabs.isEmpty else { return }
        let sequence: [UUID?] = [nil] + openVideoTabs.map { Optional($0.id) }
        let currentIndex = sequence.firstIndex(where: { $0 == activeVideoTabID }) ?? 0
        let nextTarget = sequence[(currentIndex + 1) % sequence.count]
        if let nextTarget {
            selectVideoTab(nextTarget, autoStartIfIdle: false)
        } else {
            selectBrowseTab()
        }
    }

    public func selectPreviousTab() {
        guard !openVideoTabs.isEmpty else { return }
        let sequence: [UUID?] = [nil] + openVideoTabs.map { Optional($0.id) }
        let currentIndex = sequence.firstIndex(where: { $0 == activeVideoTabID }) ?? 0
        let prevTarget = sequence[(currentIndex - 1 + sequence.count) % sequence.count]
        if let prevTarget {
            selectVideoTab(prevTarget, autoStartIfIdle: false)
        } else {
            selectBrowseTab()
        }
    }

    public func navigateBack() {
        if activeVideoTabID != nil {
            selectBrowseTab()
            return
        }
        guard !navigationPath.isEmpty else { return }
        navigationPath.removeLast()
    }

    public func closeWatch() {
        if let activeVideoTabID {
            closeVideoTab(activeVideoTabID)
        }
        if activePlayerTabID == nil && !playerEngine.isPictureInPictureActive {
            playerEngine.stop()
        }
    }

    public func closeDetailStack() {
        captureActivePlayerSession()
        activeVideoTabID = nil
        navigationPath.removeAll()
        refreshLibraryFeedIfNeededOnBrowseView()
    }

    public func togglePictureInPicture() {
        if let activeVideoTabID {
            togglePictureInPicture(for: activeVideoTabID)
            return
        }
        if playerEngine.isPictureInPictureActive {
            restoreFromPictureInPicture()
            return
        }
        if let activePlayerTabID {
            pictureInPictureTabID = activePlayerTabID
            if let tab = activePlayerTab {
                pictureInPictureRoute = WatchRoute(video: tab.video, startSeconds: effectiveTime(for: tab))
            }
            playerEngine.enterPictureInPicture()
            return
        }
        playerEngine.enterPictureInPicture()
    }

    public func togglePictureInPicture(for tabID: UUID) {
        if playerEngine.isPictureInPictureActive,
           (pictureInPictureTabID == tabID || (pictureInPictureTabID == nil && activePlayerTabID == tabID)) {
            restoreFromPictureInPicture()
            return
        }
        if activePlayerTabID != tabID {
            activatePlayback(for: tabID)
        }
        guard let tab = openVideoTabs.first(where: { $0.id == tabID }) else { return }
        pictureInPictureTabID = tabID
        pictureInPictureRoute = WatchRoute(video: tab.video, startSeconds: effectiveTime(for: tab))
        playerEngine.enterPictureInPicture()
    }

    public func restoreFromPictureInPicture() {
        guard playerEngine.isPictureInPictureActive else { return }
        let targetID = pictureInPictureTabID ?? activePlayerTabID
        pictureInPictureTabID = nil
        let savedRoute = pictureInPictureRoute
        pictureInPictureRoute = nil

        if let targetID, openVideoTabs.contains(where: { $0.id == targetID }) {
            activeVideoTabID = targetID
            markVideoTabAccessed(targetID)
        } else if let activeVideoId = playerEngine.currentVideoId, !activeVideoId.isEmpty {
            let fallbackVideo: VideoItem
            if let savedRoute, savedRoute.video.id == activeVideoId {
                fallbackVideo = savedRoute.video
            } else {
                fallbackVideo = VideoItem(
                    id: activeVideoId,
                    title: playerEngine.currentTitle,
                    channelName: playerEngine.currentChannelName
                )
            }
            let tab = upsertVideoTab(fallbackVideo, startSeconds: playerEngine.currentTime)
            activePlayerTabID = tab.id
            activeVideoTabID = tab.id
        } else if let savedRoute {
            let tab = upsertVideoTab(savedRoute.video, startSeconds: savedRoute.startSeconds)
            activeVideoTabID = tab.id
        }

        playerEngine.exitPictureInPicture()
    }

    public func handlePictureInPictureClosed() {
        let pipTabID = pictureInPictureTabID ?? activePlayerTabID
        pictureInPictureTabID = nil
        pictureInPictureRoute = nil

        if let pipTabID, activeVideoTabID == pipTabID {
            playerEngine.pause()
            playerEngine.exitPictureInPicture()
            captureActivePlayerSession()
        } else {
            captureActivePlayerSession()
            activePlayerTabID = nil
            playerEngine.stop()
        }
    }

    public func openChannel(_ channel: ChannelSummary) {
        selectBrowseTab()
        submittedSearchQuery = nil
        if !navigationPath.isEmpty {
            navigationPath.removeAll()
        }
        selectedDestination = .subscriptions
        selectedSubscriptionChannel = channel
    }

    public func existingWatchStore(for tabID: UUID) -> WatchStore? {
        watchStoresByTabID[tabID]
    }

    public enum WatchAction {
        case toggleLike
        case toggleWatchLater
        case toggleSubscription(channelId: String)
    }

    @discardableResult
    public func performWatchAction(_ action: WatchAction, for tab: VideoTab) -> Task<Void, Never>? {
        guard let liveTab = openVideoTabs.first(where: { $0.id == tab.id }),
              liveTab.video.id == tab.video.id else { return nil }
        let store = watchStoresByTabID[tab.id] ?? watchStore(for: liveTab)
        guard store.activeVideoId == tab.video.id else { return nil }

        // Each toggle captures its edit before its first suspension. Start it
        // in this MainActor turn, before autoplay can retarget the same store.
        return Task.immediate { @MainActor [innerTube] in
            switch action {
            case .toggleLike:
                await store.toggleLike(using: innerTube)
            case .toggleWatchLater:
                await store.toggleWatchLater(using: innerTube)
            case .toggleSubscription(let channelId):
                guard store.activeChannelId == channelId else { return }
                await store.toggleSubscribe(using: innerTube)
            }
        }
    }

    public func watchStore(for tab: VideoTab) -> WatchStore {
        if let existing = watchStoresByTabID[tab.id] {
            if existing.activeVideoId != tab.video.id {
                existing.retarget(to: tab.video, savedToWatchLater: isVideoInWatchLater(tab.video.id))
            }
            return existing
        }
        let created = makeWatchStore(for: tab.video)
        created.isTabOpen = { [weak self, id = tab.id] in
            self?.openVideoTabs.contains(where: { $0.id == id }) == true
        }
        watchStoresByTabID[tab.id] = created
        return created
    }

    public func updateVideoTabMetadata(
        tabID: UUID, videoId: String, title: String, channelName: String,
        channelId: String? = nil, channelAvatarURL: URL? = nil
    ) {
        guard let index = openVideoTabs.firstIndex(where: { $0.id == tabID }) else { return }
        var tab = openVideoTabs[index]
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanChannel = channelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedId = videoId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? tab.video.id : videoId
        // Autoplay retargets the tab separately. A late metadata callback must
        // never retarget it back to the previous video or restore its owner.
        guard resolvedId == tab.video.id else { return }
        let resolvedTitle = cleanTitle.isEmpty ? tab.video.title : cleanTitle
        let ownerId = channelId ?? tab.video.channelId
        let sameOwner = ownerId == tab.video.channelId
        let resolvedChannel = cleanChannel.isEmpty && sameOwner ? tab.video.channelName : cleanChannel
        let avatar = channelAvatarURL ?? (sameOwner ? tab.video.channelAvatarURL : nil)
        guard !sameOwner || avatar != tab.video.channelAvatarURL
                || resolvedTitle != tab.video.title || resolvedChannel != tab.video.channelName else {
            return
        }
        tab.video = VideoItem(
            id: resolvedId,
            title: resolvedTitle,
            channelName: resolvedChannel,
            channelId: ownerId,
            channelAvatarURL: avatar,
            thumbnailURL: tab.video.thumbnailURL ?? URL(string: "https://i.ytimg.com/vi/\(resolvedId)/hqdefault.jpg"),
            durationText: tab.video.durationText,
            viewsText: tab.video.viewsText,
            publishedText: tab.video.publishedText,
            watchedProgress: tab.video.watchedProgress,
            isLive: tab.video.isLive
        )
        openVideoTabs[index] = tab
        if let existingStore = watchStoresByTabID[tabID] {
            existingStore.retarget(to: tab.video, savedToWatchLater: isVideoInWatchLater(tab.video.id))
        }
    }

    private func handleEngineActiveVideoChanged(videoId: String, title: String, channelName: String) {
        guard let playerTabID = activePlayerTabID,
              let index = openVideoTabs.firstIndex(where: { $0.id == playerTabID }) else {
            return
        }
        var tab = openVideoTabs[index]
        if tab.video.id != videoId {
            tab.session.currentTime = 0
            tab.session.duration = 0
            let updatedVideo = VideoItem(
                id: videoId,
                title: title,
                channelName: channelName,
                thumbnailURL: URL(string: "https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg")
            )
            tab.video = updatedVideo
            openVideoTabs[index] = tab
            syncOpenVideoTabVideoIDs()
            if let existingStore = watchStoresByTabID[playerTabID] {
                existingStore.retarget(to: updatedVideo, savedToWatchLater: isVideoInWatchLater(videoId))
            }
        } else {
            updateVideoTabMetadata(tabID: playerTabID, videoId: videoId, title: title, channelName: channelName)
        }
    }

    @discardableResult
    private func upsertVideoTab(_ video: VideoItem, startSeconds: TimeInterval = 0) -> VideoTab {
        if let existingIndex = openVideoTabs.firstIndex(where: { $0.video.id == video.id }) {
            if startSeconds > 0 {
                openVideoTabs[existingIndex].session.currentTime = max(0, startSeconds)
            }
            let existingTab = openVideoTabs[existingIndex]
            markVideoTabAccessed(existingTab.id)
            return existingTab
        }
        evictOverflowTabIfNeeded()
        let snapshot = VideoPlayerSessionSnapshot(currentTime: max(0, startSeconds))
        let tab = VideoTab(video: video, session: snapshot)
        openVideoTabs.append(tab)
        syncOpenVideoTabVideoIDs()
        markVideoTabAccessed(tab.id)
        return tab
    }

    private func markVideoTabAccessed(_ tabID: UUID) {
        videoTabAccessTick &+= 1
        videoTabLastAccessedTick[tabID] = videoTabAccessTick
    }

    private func evictOverflowTabIfNeeded() {
        while openVideoTabs.count >= maxOpenVideoTabs {
            let candidates = openVideoTabs.enumerated().filter { _, tab in
                tab.id != activeVideoTabID
                    && tab.id != activePlayerTabID
                    && tab.id != pictureInPictureTabID
            }
            guard let victim = candidates.min(by: { lhs, rhs in
                let lhsTick = videoTabLastAccessedTick[lhs.element.id, default: 0]
                let rhsTick = videoTabLastAccessedTick[rhs.element.id, default: 0]
                if lhsTick != rhsTick {
                    return lhsTick < rhsTick
                }
                return lhs.offset < rhs.offset
            }) else {
                break
            }
            let removed = openVideoTabs.remove(at: victim.offset)
            syncOpenVideoTabVideoIDs()
            watchStoresByTabID.removeValue(forKey: removed.id)?.cancelReads()
            videoTabLastAccessedTick.removeValue(forKey: removed.id)
        }
    }

    private func captureActivePlayerSession() {
        guard let playerTabID = activePlayerTabID,
              let index = openVideoTabs.firstIndex(where: { $0.id == playerTabID }) else {
            return
        }
        var tab = openVideoTabs[index]
        if playerEngine.currentTime.isFinite && playerEngine.currentTime >= 0 {
            tab.session.currentTime = playerEngine.currentTime
        }
        if playerEngine.duration.isFinite && playerEngine.duration > 0 {
            tab.session.duration = playerEngine.duration
        }
        if playerEngine.playbackRate.isFinite && playerEngine.playbackRate > 0 {
            tab.session.playbackRate = playerEngine.playbackRate
        }
        tab.session.isMuted = playerEngine.isMuted
        tab.session.mode = playerEngine.mode
        tab.session.wasPlaying = (
            playerEngine.state == .playing
            || playerEngine.state == .buffering
            || playerEngine.state == .loading
        )
        if let engineVideoId = playerEngine.currentVideoId,
           !engineVideoId.isEmpty,
           engineVideoId != tab.video.id {
            let updatedVideo = VideoItem(
                id: engineVideoId,
                title: playerEngine.currentTitle,
                channelName: playerEngine.currentChannelName,
                thumbnailURL: URL(string: "https://i.ytimg.com/vi/\(engineVideoId)/hqdefault.jpg")
            )
            tab.video = updatedVideo
            if let existingStore = watchStoresByTabID[playerTabID] {
                existingStore.retarget(to: updatedVideo, savedToWatchLater: isVideoInWatchLater(engineVideoId))
            }
        } else if !playerEngine.currentTitle.isEmpty || !playerEngine.currentChannelName.isEmpty {
            let existing = tab.video
            tab.video = VideoItem(
                id: existing.id,
                title: existing.title.isEmpty ? playerEngine.currentTitle : existing.title,
                channelName: existing.channelName.isEmpty ? playerEngine.currentChannelName : existing.channelName,
                channelId: existing.channelId,
                channelAvatarURL: existing.channelAvatarURL,
                thumbnailURL: existing.thumbnailURL,
                durationText: existing.durationText,
                viewsText: existing.viewsText,
                publishedText: existing.publishedText,
                watchedProgress: existing.watchedProgress,
                isLive: existing.isLive
            )
        }
        openVideoTabs[index] = tab
        syncOpenVideoTabVideoIDs()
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
        searchHistoryRemovedBeforeMergeQueries.remove(trimmed.lowercased())
        searchHistoryMutationVersion &+= 1
        searchText = trimmed
        searchHistory.record(trimmed)
        persistSearchHistory(namespace: activeNamespace, mergeDiskCache: ownerChanged)

        selectBrowseTab()
        if !navigationPath.isEmpty {
            navigationPath.removeAll()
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
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !normalizedQuery.isEmpty,
           ownerChanged || pendingSearchHistoryDiskMergeNamespace == activeNamespace {
            searchHistoryRemovedBeforeMergeQueries.insert(normalizedQuery)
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
        let removedLower = Set(
            removedQueries
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        var combined = current.queries
        var seenLower = Set(combined.map { $0.lowercased() })
        for query in cached.queries {
            if combined.count >= SearchHistory.maxCount { break }
            let lower = query.lowercased()
            if removedLower.contains(lower) || seenLower.contains(lower) {
                continue
            }
            seenLower.insert(lower)
            combined.append(query)
        }
        return SearchHistory(queries: combined)
    }

    // MARK: - Account library

    private func prepareLibrary(for namespace: String?) {
        guard library.namespace != namespace else { return }
        let session = AccountLibrary(namespace: namespace)
        library = session
        subscribedChannels = []
        pendingWatchLaterDiskMergeNamespace = namespace
        guard let namespace else { return }

        session.watchLater.onChange = { [weak self, weak session] id, saved, _ in
            guard let self, self.library === session, self.currentCacheNamespace == namespace else { return }
            self.persistWatchLaterIDs(namespace: namespace)
            self.updateLibraryGrid(.watchLater, id: id, present: saved)
        }
        session.likes.onChange = { [weak self, weak session] id, liked, _ in
            guard let self, self.library === session, self.currentCacheNamespace == namespace else { return }
            self.updateLibraryGrid(.liked, id: id, present: liked)
        }
        session.subscriptions.onChange = { [weak self, weak session] id, subscribed, snapshot in
            guard let self, self.library === session, self.currentCacheNamespace == namespace else { return }
            var channels = self.subscribedChannels
            if subscribed, let summary = self.channelSummary(for: id) ?? snapshot, summary.id == id {
                channels.append(summary)
            }
            self.mergeChannelSummaries(channels)
            self.persistSubscribedChannels(self.subscribedChannels, namespace: namespace)
            self.feedStores[.subscriptions]?.markStale()
        }
    }

    private func updateLibraryGrid(_ source: FeedSource, id: String, present: Bool) {
        guard let feed = feedStores[source], feed.cacheNamespace == currentCacheNamespace else { return }
        if present {
            feed.expectInsertion(id: id)
            if activeFeedSource == source { refreshLibraryFeedIfNeededOnBrowseView() }
        } else {
            feed.discardVideo(id: id)
        }
    }

    private func channelSummary(for id: String) -> ChannelSummary? {
        watchStoresByTabID.values.lazy.compactMap(\.activeChannelSummary).first { $0.id == id }
    }

    private func mergeChannelSummaries(_ channels: [ChannelSummary]) {
        var seen = Set<String>()
        subscribedChannels = channels.filter {
            library.subscriptions.ids.contains($0.id) && seen.insert($0.id).inserted
        }
    }

    public func makeWatchStore(for video: VideoItem) -> WatchStore {
        let generation = sessionGeneration
        let expectedNamespace = currentCacheNamespace
        prepareLibrary(for: expectedNamespace)
        return WatchStore(video: video, library: library) { [weak self, weak library] in
            guard let self, self.library === library else { return false }
            return !self.isSigningOut && self.sessionGeneration == generation
                && self.currentCacheNamespace == expectedNamespace
        }
    }

    public func isVideoInWatchLater(_ videoId: String) -> Bool {
        !isSigningOut && library.namespace != nil && watchLaterVideoIDs.contains(videoId)
    }

    public func updateWatchLaterStatus(
        videoId: String,
        saved: Bool,
        expectedSessionGeneration: UInt64? = nil,
        expectedCacheNamespace: String? = nil
    ) {
        guard !isSigningOut, auth.isAuthenticated, let namespace = currentCacheNamespace else { return }
        if let expectedSessionGeneration, expectedSessionGeneration != sessionGeneration { return }
        if let expectedCacheNamespace, expectedCacheNamespace != namespace { return }
        prepareLibrary(for: namespace)
        let membership = library.watchLater
        membership.confirm(membership.beginEdit(videoId, value: saved))
    }

    @discardableResult
    public func updateSubscriptionStatus(
        channelId: String,
        subscribed: Bool,
        operationVersion: UInt64? = nil,
        expectedSessionGeneration: UInt64? = nil,
        expectedCacheNamespace: String? = nil
    ) -> Bool {
        guard !isSigningOut, auth.isAuthenticated, let namespace = currentCacheNamespace else { return false }
        if let expectedSessionGeneration, expectedSessionGeneration != sessionGeneration { return false }
        if let expectedCacheNamespace, expectedCacheNamespace != namespace { return false }
        prepareLibrary(for: namespace)
        let membership = library.subscriptions
        return membership.confirm(membership.beginEdit(channelId, value: subscribed, intent: operationVersion))
    }

    private func persistSubscribedChannels(_ channels: [ChannelSummary], namespace: String) {
        channelsSaveTask?.cancel()
        channelsSaveTaskID &+= 1
        let taskID = channelsSaveTaskID
        let generation = sessionGeneration
        let cache = snapshotCache
        channelsSaveTask = Task { [weak self] in
            defer {
                if let self, self.channelsSaveTaskID == taskID {
                    self.channelsSaveTask = nil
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
            await cache.save(channels, key: "subscribed_channels", namespace: namespace)
        }
    }

    private func persistWatchLaterIDs(namespace: String) {
        watchLaterSaveTask?.cancel()
        watchLaterSaveTaskID &+= 1
        let needsSeed = pendingWatchLaterDiskMergeNamespace == namespace
        let cache = snapshotCache
        let generation = sessionGeneration
        let taskID = watchLaterSaveTaskID
        watchLaterSaveTask = Task { [weak self] in
            defer {
                if let self, self.watchLaterSaveTaskID == taskID { self.watchLaterSaveTask = nil }
            }
            let cached = needsSeed
                ? await cache.load(Set<String>.self, key: "watch_later_ids", namespace: namespace)
                : nil
            guard let self, !Task.isCancelled, !self.isSigningOut,
                  self.watchLaterSaveTaskID == taskID, self.sessionGeneration == generation,
                  self.currentCacheNamespace == namespace, self.library.namespace == namespace else { return }
            if needsSeed {
                self.library.watchLater.seed(cached ?? [])
                self.pendingWatchLaterDiskMergeNamespace = nil
            }
            await cache.save(self.library.watchLater.ids, key: "watch_later_ids", namespace: namespace)
        }
    }

    public func saveToWatchLater(videoId: String) async {
        try? await performWatchLaterEdit(videoId: videoId, add: true)
    }

    public func toggleWatchLater(videoId: String) async {
        watchLaterActionError = nil
        let add = !isVideoInWatchLater(videoId)
        do {
            try await performWatchLaterEdit(videoId: videoId, add: add)
        } catch {
            if error is CancellationError { return }
            watchLaterActionError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    public func clearWatchLaterActionError() {
        watchLaterActionError = nil
    }

    private func performWatchLaterEdit(videoId: String, add: Bool) async throws {
        guard !isSigningOut, !Task.isCancelled else { return }
        guard auth.isAuthenticated else {
            auth.isShowingLoginSheet = true
            return
        }
        guard let expectedNamespace = currentCacheNamespace,
              expectedNamespace == appliedSessionNamespace else {
            return
        }
        let generation = sessionGeneration
        prepareLibrary(for: expectedNamespace)
        let membership = library.watchLater
        let edit = membership.beginEdit(videoId, value: add)
        try await innerTube.editWatchLater(
            videoId: videoId,
            add: add,
            expectedSessionNamespace: expectedNamespace
        )
        // A successful response confirms a submitted write even if the caller was cancelled.
        guard !isSigningOut,
              generation == sessionGeneration,
              currentCacheNamespace == expectedNamespace,
              auth.isAuthenticated else {
            return
        }
        guard membership === library.watchLater else { return }
        if !membership.confirm(edit) {
            feedStores[.watchLater]?.markStale()
        }
    }

    public func refreshActiveFeed() async {
        guard !isSigningOut else { return }
        let startGeneration = sessionGeneration
        await syncSessionCookiesIfNeeded()
        guard !isSigningOut, !Task.isCancelled, sessionGeneration == startGeneration else { return }
        await innerTube.bootstrapClientContextIfStale(maxAge: 1800)
        guard !isSigningOut, !Task.isCancelled, sessionGeneration == startGeneration else { return }

        if activeVideoTabID != nil {
            watchRefreshID = UUID()
            return
        }

        if let topRoute = navigationPath.last {
            switch topRoute {
            case .playlist(let playlist):
                await feedStore(for: .playlist(playlist)).refresh(using: innerTube, force: true)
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
           activeVideoTabID == nil,
           navigationPath.isEmpty,
           let source = activeFeedSource,
           let existing = feedStores[source],
           (existing.isLoading || existing.errorMessage != nil || existing.refreshErrorMessage != nil || existing.isStale(maxAge: 60)) {
            await existing.refresh(using: innerTube, force: true)
        }
    }

    public func handleAppDidBecomeActive() async {
        guard !isSigningOut else { return }
        if !auth.isAuthenticated {
            if appliedSessionNamespace != nil {
                await handleSessionExpired()
            }
            return
        }
        let now = Date()
        guard now.timeIntervalSince(lastActiveSyncAt) >= 30 else { return }
        lastActiveSyncAt = now

        await syncSessionCookiesIfNeeded()
        guard !isSigningOut, !Task.isCancelled else { return }
        await innerTube.bootstrapClientContextIfStale(maxAge: 1800)
        guard !isSigningOut, !Task.isCancelled else { return }

        if activeVideoTabID == nil,
           navigationPath.isEmpty,
           let source = activeFeedSource,
           let existing = feedStores[source] {
            let needsErrorRecovery = existing.errorMessage != nil || existing.refreshErrorMessage != nil
            if needsErrorRecovery || existing.isStale(maxAge: 300) {
                await existing.refresh(using: innerTube, force: needsErrorRecovery)
            }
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
        openVideoTabs.removeAll()
        syncOpenVideoTabVideoIDs()
        for store in watchStoresByTabID.values {
            store.cancelReads()
        }
        watchStoresByTabID.removeAll()
        watchLaterActionError = nil
        lastCommittedPlaylistsReadVersion = playlistsStateWriteVersion
        videoTabAccessTick = 0
        videoTabLastAccessedTick.removeAll()
        activeVideoTabID = nil
        activePlayerTabID = nil
        pictureInPictureTabID = nil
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
        accountInfoLoadedFromNetworkNamespace = nil
        subscribedChannels = []
        userPlaylists = []
        playlistsError = nil
        playlistsOwnerNamespace = nil
        playlistsLoadedFromNetworkNamespace = nil
        library = AccountLibrary()
        pendingWatchLaterDiskMergeNamespace = nil
        syncAdBlockStateFromAccountContext()
    }

    private func invalidateInFlightSessionWork() {
        sessionGeneration &+= 1
        sidebarMetadataRequestID &+= 1
        playlistRefreshRequestID &+= 1
        playlistsStateWriteVersion &+= 1
        lastCommittedPlaylistsReadVersion = playlistsStateWriteVersion
        accountInfoWriteVersion &+= 1
        channelsSaveTaskID &+= 1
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
        channelsSaveTask?.cancel()
        channelsSaveTask = nil
        searchHistorySaveTask?.cancel()
        searchHistorySaveTask = nil
        watchLaterSaveTask?.cancel()
        watchLaterSaveTask = nil

        for entry in playlistThumbnailTasks.values {
            entry.task.cancel()
        }
        playlistThumbnailTasks.removeAll()
        attemptedPlaylistThumbnailIDs.removeAll()

        isLoadingSidebarMetadata = false
        isLoadingPlaylists = false

        resetAllFeeds()
    }

    private func resetAllFeeds() {
        let hadStores = !feedStores.isEmpty
        for store in feedStores.values {
            store.reset()
        }
        feedStores.removeAll()
        feedStoreOrder.removeAll()
        if hadStores {
            feedStoresRevision &+= 1
        }
    }
}
