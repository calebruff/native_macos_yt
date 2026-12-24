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
    public private(set) var watchLaterVideoIDs: Set<String> = []
    public private(set) var isLoadingSidebarMetadata = false
    public private(set) var isLoadingPlaylists = false
    public private(set) var sessionGeneration: UInt64 = 0
    public private(set) var isBootstrapping = false
    public private(set) var isAdBlockEnabled: Bool = true
    public private(set) var hasManualAdBlockOverride: Bool = false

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
    @ObservationIgnored private var watchLaterOwnerNamespace: String?
    @ObservationIgnored private var playlistsOwnerNamespace: String?
    @ObservationIgnored private var searchHistoryOwnerNamespace: String?
    @ObservationIgnored private var pendingWatchLaterDiskMergeNamespace: String?
    @ObservationIgnored private var watchLaterRemovedBeforeMergeIDs: Set<String> = []
    @ObservationIgnored private var watchLaterMutationVersion: UInt64 = 0
    @ObservationIgnored private var watchLaterIntentSequence: UInt64 = 0
    @ObservationIgnored private var latestAppliedWatchLaterIntentByVideo: [String: UInt64] = [:]
    @ObservationIgnored private var watchLaterConfirmations: [String: (version: UInt64, saved: Bool)] = [:]
    // Reads are ordered when they start. A confirmed user action supersedes
    // every read already in flight, even one which finishes after the write.
    @ObservationIgnored private var accountEventSequence: UInt64 = 0
    @ObservationIgnored private var subscriptionObservations: [String: (version: UInt64, subscribed: Bool)] = [:]
    @ObservationIgnored private var lastAppliedWatchLaterAnyReadSequence: UInt64 = 0
    @ObservationIgnored private var lastAppliedWatchLaterCompleteReadSequence: UInt64 = 0
    @ObservationIgnored private var subscriptionIntentSequence: UInt64 = 0
    @ObservationIgnored private var latestAppliedSubscriptionIntentByChannel: [String: UInt64] = [:]
    @ObservationIgnored private var subscriptionMutationVersion: UInt64 = 0
    @ObservationIgnored private var subscriptionLocalMutations: [String: (version: UInt64, subscribed: Bool, summary: ChannelSummary?)] = [:]
    @ObservationIgnored private var channelsSaveTask: Task<Void, Never>?
    @ObservationIgnored private var channelsSaveTaskID: UInt64 = 0
    @ObservationIgnored private var pendingSearchHistoryDiskMergeNamespace: String?
    @ObservationIgnored private var searchHistoryRemovedBeforeMergeQueries: Set<String> = []
    @ObservationIgnored private var searchHistoryClearedBeforeMerge = false
    @ObservationIgnored private var searchHistoryMutationVersion: UInt64 = 0
    @ObservationIgnored private var sidebarMetadataTask: Task<(channels: [ChannelSummary]?, playlists: [PlaylistSummary]?, account: AccountInfo?, watchLaterPage: FeedPage?), Never>?
    @ObservationIgnored private var playlistRefreshTask: Task<[PlaylistSummary]?, Never>?
    @ObservationIgnored private var playlistThumbnailTasks: [String: (id: UUID, task: Task<URL?, Never>)] = [:]
    @ObservationIgnored private var attemptedPlaylistThumbnailIDs: Set<String> = []
    @ObservationIgnored private var avatarLoadTask: Task<Void, Never>?
    @ObservationIgnored private var destinationRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var sessionTransitionTask: Task<Void, Never>?
    @ObservationIgnored private var sessionTransitionTaskID: UInt64 = 0
    @ObservationIgnored private var activeSessionTransitionNamespace: String?
    @ObservationIgnored private var appliedSessionNamespace: String?
    @ObservationIgnored private var watchLaterFeedNeedsRefresh = false
    @ObservationIgnored private var latestConfirmedLikeByVideo: [String: UInt64] = [:]
    @ObservationIgnored private var videoTabAccessTick: UInt64 = 0
    @ObservationIgnored private var videoTabLastAccessedTick: [UUID: UInt64] = [:]
    @ObservationIgnored private var searchHistorySaveTask: Task<Void, Never>?
    @ObservationIgnored private var searchHistorySaveTaskID: UInt64 = 0
    @ObservationIgnored private var watchLaterSaveTask: Task<Void, Never>?
    @ObservationIgnored private var watchLaterSaveTaskID: UInt64 = 0
    @ObservationIgnored private var sidebarMetadataRequestID: UInt64 = 0
    @ObservationIgnored private var playlistRefreshRequestID: UInt64 = 0
    @ObservationIgnored private var playlistsStateWriteVersion: UInt64 = 0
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
        self.watchLaterOwnerNamespace = initialNamespace
        self.playlistsOwnerNamespace = initialNamespace
        self.searchHistoryOwnerNamespace = initialNamespace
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
        isSigningOut = true
        defer { isSigningOut = false }

        externalSessionTransitionCount &+= 1
        sessionTransitionTaskID &+= 1
        sessionTransitionTask?.cancel()
        sessionTransitionTask = nil
        activeSessionTransitionNamespace = nil
        appliedSessionNamespace = nil

        resetSessionPresentationAndState()
        await innerTube.updateCredentials(AuthCredentials(cookieHeader: ""))
        await auth.signOut()
        resetSessionPresentationAndState()
        await snapshotCache.clearAll()
    }

    private func loadCachedAccountState(namespace: String, generation: UInt64) async {
        let cachedChannels = await snapshotCache.load([ChannelSummary].self, key: "subscribed_channels", namespace: namespace)
        guard !isSigningOut, generation == sessionGeneration, !Task.isCancelled, currentCacheNamespace == namespace else { return }
        channelsSaveTask?.cancel()
        channelsSaveTask = nil
        subscriptionLocalMutations.removeAll()
        subscriptionObservations.removeAll()
        latestAppliedSubscriptionIntentByChannel.removeAll()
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
        syncAdBlockStateFromAccountContext()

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
        watchLaterConfirmations.removeAll()
        watchLaterVideoIDs = cachedWatchLater ?? []
        watchLaterOwnerNamespace = namespace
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
        if isLoadingSidebarMetadata {
            guard force else { return }
            sidebarMetadataTask?.cancel()
            sidebarMetadataTask = nil
        }
        let generation = sessionGeneration
        sidebarMetadataRequestID &+= 1
        let requestID = sidebarMetadataRequestID
        playlistsStateWriteVersion &+= 1
        let playlistsWriteVersion = playlistsStateWriteVersion
        let sidebarRead = nextAccountEvent()
        guard let namespace = currentCacheNamespace else { return }
        let subscriptionMutationVersionAtStart = subscriptionMutationVersion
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
            let reconciledChannels = Self.reconcileChannels(
                channels,
                applying: subscriptionLocalMutations,
                newerThan: subscriptionMutationVersionAtStart
            )
            subscribedChannels = reconciledChannels
            // An incomplete list only establishes positive membership.
            for channel in channels {
                recordSubscriptionObservation(channel.id, subscribed: true, version: sidebarRead)
            }
            persistSubscribedChannels(reconciledChannels, namespace: namespace)
        }
        guard !isSigningOut,
              generation == sessionGeneration,
              sidebarMetadataRequestID == requestID,
              !Task.isCancelled,
              auth.isAuthenticated,
              currentCacheNamespace == namespace else { return }

        if let playlists, playlistsStateWriteVersion == playlistsWriteVersion {
            if let existingPlaylists = await resolvePlaylistsForMerge(namespace: namespace, generation: generation),
               !isSigningOut,
               generation == sessionGeneration,
               sidebarMetadataRequestID == requestID,
               playlistsStateWriteVersion == playlistsWriteVersion,
               !Task.isCancelled,
               auth.isAuthenticated,
               currentCacheNamespace == namespace {
                mergePlaylistsPreservingThumbnails(playlists, existing: existingPlaylists)
                playlistsOwnerNamespace = namespace
                await snapshotCache.save(userPlaylists, key: "user_playlists", namespace: namespace)
            }
        }
        guard !isSigningOut,
              generation == sessionGeneration,
              sidebarMetadataRequestID == requestID,
              !Task.isCancelled,
              auth.isAuthenticated,
              currentCacheNamespace == namespace else { return }

        if let watchLaterPage, sidebarRead >= lastAppliedWatchLaterAnyReadSequence {
            let isCompleteWatchLaterPage = (watchLaterPage.continuation == nil)
            let loadedIDs = Set(watchLaterPage.items.map(\.id))
            var mergedOwner = watchLaterOwnerNamespace
            var mergedIDs: Set<String>
            var shouldClearDiskMerge = false
            if isCompleteWatchLaterPage {
                mergedIDs = loadedIDs
                mergedOwner = namespace
            } else if watchLaterOwnerNamespace == namespace {
                mergedIDs = watchLaterVideoIDs.union(loadedIDs)
            } else {
                let cachedIDs = await snapshotCache.load(Set<String>.self, key: "watch_later_ids", namespace: namespace) ?? []
                guard !isSigningOut,
                      generation == sessionGeneration,
                      sidebarMetadataRequestID == requestID,
                      !Task.isCancelled,
                      auth.isAuthenticated,
                      currentCacheNamespace == namespace else { return }
                if watchLaterOwnerNamespace == namespace {
                    mergedIDs = watchLaterVideoIDs
                    if pendingWatchLaterDiskMergeNamespace == namespace {
                        mergedIDs.formUnion(cachedIDs.subtracting(watchLaterRemovedBeforeMergeIDs))
                    }
                    mergedIDs.formUnion(loadedIDs)
                } else {
                    mergedIDs = cachedIDs.union(loadedIDs)
                    mergedOwner = namespace
                }
            }
            if sidebarRead >= lastAppliedWatchLaterAnyReadSequence {
                lastAppliedWatchLaterAnyReadSequence = sidebarRead
                if isCompleteWatchLaterPage {
                    lastAppliedWatchLaterCompleteReadSequence = max(
                        lastAppliedWatchLaterCompleteReadSequence,
                        sidebarRead
                    )
                }
                for (videoId, mutation) in watchLaterConfirmations where mutation.version > sidebarRead {
                    if mutation.saved {
                        mergedIDs.insert(videoId)
                    } else {
                        mergedIDs.remove(videoId)
                    }
                }
                watchLaterVideoIDs = mergedIDs
                watchLaterOwnerNamespace = mergedOwner
                shouldClearDiskMerge = true
                let authoritativeWatchLaterIDs = mergedIDs
                if !isCompleteWatchLaterPage {
                    discardSupersededRemovals(in: loadedIDs, readVersion: sidebarRead)
                }
                if isCompleteWatchLaterPage {
                    feedStores[.watchLater]?.receiveCompleteWatchLaterPage(
                        watchLaterPage.items,
                        readVersion: sidebarRead,
                        externalVersionAtStart: sidebarRead,
                        isVisible: activeVideoTabID == nil && navigationPath.isEmpty && activeFeedSource == .watchLater
                    )
                    for store in watchStoresByTabID.values {
                        let localVersion = watchLaterConfirmations[store.activeVideoId]?.version ?? 0
                        if localVersion <= sidebarRead {
                            store.syncExternalWatchLaterState(
                                for: store.activeVideoId,
                                saved: authoritativeWatchLaterIDs.contains(store.activeVideoId),
                                readVersion: sidebarRead
                            )
                        }
                    }
                } else {
                    for store in watchStoresByTabID.values {
                        let videoId = store.activeVideoId
                        guard loadedIDs.contains(videoId) else { continue }
                        let localVersion = watchLaterConfirmations[videoId]?.version ?? 0
                        if localVersion <= sidebarRead {
                            store.syncExternalWatchLaterState(for: videoId, saved: true, readVersion: sidebarRead)
                        }
                    }
                }
                if shouldClearDiskMerge {
                    watchLaterSaveTask?.cancel()
                    watchLaterSaveTask = nil
                    pendingWatchLaterDiskMergeNamespace = nil
                    watchLaterRemovedBeforeMergeIDs.removeAll()
                }
                await snapshotCache.save(watchLaterVideoIDs, key: "watch_later_ids", namespace: namespace)
                if generation == sessionGeneration,
                   currentCacheNamespace == namespace,
                   isCompleteWatchLaterPage {
                    watchLaterConfirmations = watchLaterConfirmations.filter { $0.value.version > sidebarRead }
                }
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
            syncAdBlockStateFromAccountContext()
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
        playlistsStateWriteVersion &+= 1
        let playlistsWriteVersion = playlistsStateWriteVersion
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
              playlistsStateWriteVersion == playlistsWriteVersion,
              !Task.isCancelled,
              auth.isAuthenticated,
              currentCacheNamespace == namespace else {
            return
        }

        if let playlists {
            guard let existingPlaylists = await resolvePlaylistsForMerge(namespace: namespace, generation: generation),
                  playlistRefreshRequestID == requestID,
                  playlistsStateWriteVersion == playlistsWriteVersion else {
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

    public var openVideoTabVideoIDs: Set<String> {
        Set(openVideoTabs.map { $0.video.id })
    }

    public var canNavigateBack: Bool {
        activeVideoTabID != nil || !navigationPath.isEmpty
    }

    public var browseTabTitle: String {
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

    public var browseTabIcon: String {
        if let lastRoute = navigationPath.last {
            switch lastRoute {
            case .watch:
                return "play.rectangle"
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
        if activeVideoTabID != nil {
            return false
        }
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

        let onWatchLaterRefreshStarted: (@MainActor () -> UInt64)?
        let externalVersionProvider: (@MainActor () -> UInt64)?
        let externalItemFilter: (@MainActor ([VideoItem], UInt64) -> [VideoItem])?
        let onFeedPageLoaded: (@MainActor (FeedPageLoadOutcome) -> Void)?
        if source == .watchLater {
            onWatchLaterRefreshStarted = { [weak self] in
                guard let self,
                      let expectedNamespace,
                      !self.isSigningOut,
                      self.sessionGeneration == generation,
                      self.auth.isAuthenticated,
                      self.currentCacheNamespace == expectedNamespace else {
                    return 0
                }
                return self.nextAccountEvent()
            }
            externalVersionProvider = { [weak self] in
                guard let self,
                      let expectedNamespace,
                      !self.isSigningOut,
                      self.sessionGeneration == generation,
                      self.auth.isAuthenticated,
                      self.currentCacheNamespace == expectedNamespace else {
                    return 0
                }
                return self.accountEventSequence
            }
            externalItemFilter = { [weak self] candidateItems, startVersion in
                guard let self,
                      let expectedNamespace,
                      !self.isSigningOut,
                      self.sessionGeneration == generation,
                      self.auth.isAuthenticated,
                      self.currentCacheNamespace == expectedNamespace else {
                    return candidateItems
                }
                return candidateItems.filter { item in
                    if let mutation = self.watchLaterConfirmations[item.id],
                       mutation.version > startVersion,
                       !mutation.saved {
                        return false
                    }
                    return true
                }
            }
            onFeedPageLoaded = { [weak self] outcome in
                guard let self,
                      let expectedNamespace,
                      !self.isSigningOut,
                      self.sessionGeneration == generation,
                      self.auth.isAuthenticated,
                      self.currentCacheNamespace == expectedNamespace else {
                    return
                }
                if outcome.readVersionAtStart > 0 {
                    guard outcome.readVersionAtStart >= self.lastAppliedWatchLaterCompleteReadSequence else {
                        return
                    }
                    self.lastAppliedWatchLaterAnyReadSequence = max(
                        self.lastAppliedWatchLaterAnyReadSequence,
                        outcome.readVersionAtStart
                    )
                }
                let canReplaceCompletely = outcome.reconcilesCompleteCollection
                    && (outcome.readVersionAtStart == 0
                        || outcome.readVersionAtStart >= self.lastAppliedWatchLaterAnyReadSequence)
                if canReplaceCompletely && outcome.readVersionAtStart > 0 {
                    self.lastAppliedWatchLaterCompleteReadSequence = max(
                        self.lastAppliedWatchLaterCompleteReadSequence,
                        outcome.readVersionAtStart
                    )
                }
                let loadedIDs = Set(outcome.items.map(\.id))
                let ownerChanged = self.watchLaterOwnerNamespace != expectedNamespace
                if canReplaceCompletely {
                    self.watchLaterVideoIDs = loadedIDs
                    self.watchLaterOwnerNamespace = expectedNamespace
                    self.watchLaterRemovedBeforeMergeIDs.removeAll()
                } else if ownerChanged {
                    self.watchLaterVideoIDs = loadedIDs
                    self.watchLaterOwnerNamespace = expectedNamespace
                    self.watchLaterRemovedBeforeMergeIDs.removeAll()
                } else {
                    self.watchLaterVideoIDs.formUnion(loadedIDs)
                    if self.pendingWatchLaterDiskMergeNamespace == expectedNamespace {
                        self.watchLaterRemovedBeforeMergeIDs.subtract(loadedIDs)
                    }
                }
                for (videoId, mutation) in self.watchLaterConfirmations where mutation.version > outcome.externalVersionAtStart {
                    if mutation.saved {
                        self.watchLaterVideoIDs.insert(videoId)
                    } else {
                        self.watchLaterVideoIDs.remove(videoId)
                    }
                }
                let syncedIDs = self.watchLaterVideoIDs
                if canReplaceCompletely {
                    for store in self.watchStoresByTabID.values {
                        let localVersion = self.watchLaterConfirmations[store.activeVideoId]?.version ?? 0
                        if localVersion <= outcome.externalVersionAtStart {
                            store.syncExternalWatchLaterState(
                                for: store.activeVideoId,
                                saved: syncedIDs.contains(store.activeVideoId),
                                readVersion: outcome.readVersionAtStart
                            )
                        }
                    }
                } else {
                    for store in self.watchStoresByTabID.values {
                        let videoId = store.activeVideoId
                        guard loadedIDs.contains(videoId) else { continue }
                        let localVersion = self.watchLaterConfirmations[videoId]?.version ?? 0
                        if localVersion <= outcome.externalVersionAtStart {
                            store.syncExternalWatchLaterState(for: videoId, saved: true, readVersion: outcome.readVersionAtStart)
                        }
                    }
                }
                if canReplaceCompletely {
                    self.watchLaterConfirmations = self.watchLaterConfirmations.filter {
                        $0.value.version > outcome.readVersionAtStart
                    }
                } else {
                    self.discardSupersededRemovals(in: loadedIDs, readVersion: outcome.readVersionAtStart)
                }
                self.persistWatchLaterIDs(
                    namespace: expectedNamespace,
                    mergeDiskCache: ownerChanged && !canReplaceCompletely
                )
            }
        } else {
            onWatchLaterRefreshStarted = nil
            externalVersionProvider = nil
            externalItemFilter = nil
            onFeedPageLoaded = nil
        }

        let shouldCommitFeedPage: (@MainActor (FeedPageLoadOutcome) -> Bool)?
        if source == .watchLater {
            shouldCommitFeedPage = { [weak self] outcome in
                guard let self,
                      let expectedNamespace,
                      !self.isSigningOut,
                      self.sessionGeneration == generation,
                      self.auth.isAuthenticated,
                      self.currentCacheNamespace == expectedNamespace else {
                    return false
                }
                if outcome.readVersionAtStart > 0 {
                    return outcome.readVersionAtStart >= self.lastAppliedWatchLaterCompleteReadSequence
                }
                return true
            }
        } else {
            shouldCommitFeedPage = nil
        }

        let created = FeedStore(
            source: source,
            snapshotCache: snapshotCache,
            thumbnailPipeline: thumbnailPipeline,
            cacheNamespace: expectedNamespace,
            onRefreshStarted: onWatchLaterRefreshStarted,
            externalVersionProvider: externalVersionProvider,
            externalItemFilter: externalItemFilter,
            onFeedPageLoaded: onFeedPageLoaded,
            isSessionActive: { [weak self] in
                guard let self else { return false }
                return !self.isSigningOut
                    && self.sessionGeneration == generation
                    && self.currentCacheNamespace == expectedNamespace
            },
            shouldCommitPage: shouldCommitFeedPage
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
                  (isReselectingCurrent || existing.isStale(maxAge: 60) || existing.needsRefreshAfterInsertion
                    || (source == .watchLater && watchLaterFeedNeedsRefresh)) {
            let forceRefresh = isReselectingCurrent || existing.needsRefreshAfterInsertion
                || (source == .watchLater && watchLaterFeedNeedsRefresh)
            let watchLaterMutationVersionAtStart = watchLaterMutationVersion
            let expectedNamespace = currentCacheNamespace
            destinationRefreshTask = Task { [weak self] in
                guard let self, self.sessionGeneration == generation else { return }
                await self.syncSessionCookiesIfNeeded()
                guard !self.isSigningOut, self.sessionGeneration == generation, !Task.isCancelled else { return }
                let succeeded = await existing.performRefresh(using: self.innerTube, force: forceRefresh)
                if source == .watchLater,
                   succeeded,
                   !self.isSigningOut,
                   self.sessionGeneration == generation,
                   self.currentCacheNamespace == expectedNamespace,
                   self.watchLaterMutationVersion == watchLaterMutationVersionAtStart {
                    self.watchLaterFeedNeedsRefresh = false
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
        guard !isSigningOut,
              auth.isAuthenticated,
              activeVideoTabID == nil,
              navigationPath.isEmpty,
              let source = activeFeedSource, let feed = feedStores[source],
              (source == .watchLater && watchLaterFeedNeedsRefresh) || feed.needsRefreshAfterInsertion else {
            return
        }
        let generation = sessionGeneration
        let expectedNamespace = currentCacheNamespace
        let mutationVersionAtStart = watchLaterMutationVersion
        destinationRefreshTask?.cancel()
        destinationRefreshTask = Task { [weak self] in
            guard let self, self.sessionGeneration == generation else { return }
            await self.syncSessionCookiesIfNeeded()
            guard !self.isSigningOut, self.sessionGeneration == generation, !Task.isCancelled else { return }
            let succeeded = await feed.performRefresh(using: self.innerTube, force: true)
            guard source == .watchLater, succeeded,
                  !self.isSigningOut,
                  self.sessionGeneration == generation,
                  self.currentCacheNamespace == expectedNamespace,
                  self.watchLaterMutationVersion == mutationVersionAtStart else {
                return
            }
            self.watchLaterFeedNeedsRefresh = false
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

        activePlayerTabID = tabID
        feedStores[.history]?.markStale()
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
        watchStoresByTabID.removeValue(forKey: tabID)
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
        let removed = navigationPath.removeLast()
        if case .watch = removed, activePlayerTabID == nil, !playerEngine.isPictureInPictureActive {
            playerEngine.stop()
        }
    }

    public func closeWatch() {
        if let activeVideoTabID {
            closeVideoTab(activeVideoTabID)
        }
        var next = navigationPath
        while let last = next.last, case .watch = last {
            next.removeLast()
        }
        navigationPath = next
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
                pictureInPictureRoute = WatchRoute(video: tab.video, startSeconds: tab.session.currentTime)
            }
            playerEngine.enterPictureInPicture()
            return
        }
        for case .watch(let route) in navigationPath.reversed() {
            pictureInPictureRoute = route
            break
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

    public func watchStore(for tab: VideoTab) -> WatchStore {
        if let existing = watchStoresByTabID[tab.id] {
            if existing.activeVideoId != tab.video.id {
                existing.retarget(to: tab.video, savedToWatchLater: isVideoInWatchLater(tab.video.id))
            }
            return existing
        }
        let created = makeWatchStore(for: tab.video)
        let tabID = tab.id
        created.onWatchLaterDetails = { [weak self, weak created] videoId, saved, readVersion in
            guard let self, let created, self.watchStoresByTabID[tabID] === created,
                  self.auth.isAuthenticated,
                  readVersion >= self.lastAppliedWatchLaterCompleteReadSequence,
                  readVersion >= (self.watchLaterConfirmations[videoId]?.version ?? 0) else { return }
            // Protect unchanged answers from older pages without promoting a
            // read to a new user action at completion time.
            if self.isVideoInWatchLater(videoId) == saved {
                self.watchLaterConfirmations[videoId] = (readVersion, saved)
            } else {
                self.applyWatchLaterStatus(videoId: videoId, saved: saved, readVersion: readVersion)
            }
        }
        created.onSubscriptionDetails = { [weak self, weak created] channelId, subscribed, version in
            guard let self, let created, self.watchStoresByTabID[tabID] === created,
                  self.auth.isAuthenticated else { return subscribed }
            if let subscribed {
                self.recordSubscriptionObservation(channelId, subscribed: subscribed, version: version)
            }
            return self.subscriptionObservations[channelId]?.subscribed
        }
        watchStoresByTabID[tab.id] = created
        return created
    }

    public func updateVideoTabMetadata(tabID: UUID, videoId: String, title: String, channelName: String) {
        guard let index = openVideoTabs.firstIndex(where: { $0.id == tabID }) else { return }
        var tab = openVideoTabs[index]
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanChannel = channelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedId = videoId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? tab.video.id : videoId
        let resolvedTitle = cleanTitle.isEmpty ? tab.video.title : cleanTitle
        let resolvedChannel = cleanChannel.isEmpty ? tab.video.channelName : cleanChannel
        guard resolvedId != tab.video.id || resolvedTitle != tab.video.title || resolvedChannel != tab.video.channelName else {
            return
        }
        tab.video = VideoItem(
            id: resolvedId,
            title: resolvedTitle,
            channelName: resolvedChannel,
            channelId: tab.video.channelId,
            channelAvatarURL: tab.video.channelAvatarURL,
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
                title: title.isEmpty ? tab.video.title : title,
                channelName: channelName.isEmpty ? tab.video.channelName : channelName,
                thumbnailURL: URL(string: "https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg")
            )
            tab.video = updatedVideo
            openVideoTabs[index] = tab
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
            watchStoresByTabID.removeValue(forKey: removed.id)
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
                title: playerEngine.currentTitle.isEmpty ? tab.video.title : playerEngine.currentTitle,
                channelName: playerEngine.currentChannelName.isEmpty ? tab.video.channelName : playerEngine.currentChannelName,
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
        let store = WatchStore(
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
            },
            onSubscriptionChanged: { [weak self] channelId, subscribed in
                self?.updateSubscriptionStatus(
                    channelId: channelId,
                    subscribed: subscribed,
                    expectedSessionGeneration: generation,
                    expectedCacheNamespace: expectedNamespace
                )
            },
            isSessionActive: { [weak self] in
                guard let self,
                      !self.isSigningOut,
                      self.sessionGeneration == generation,
                      self.currentCacheNamespace == expectedNamespace else {
                    return false
                }
                return true
            },
            expectedSessionNamespace: expectedNamespace,
            beginSubscriptionMutation: { [weak self] _ in
                guard let self,
                      !self.isSigningOut,
                      self.sessionGeneration == generation,
                      self.currentCacheNamespace == expectedNamespace else {
                    return 0
                }
                self.subscriptionIntentSequence &+= 1
                return self.subscriptionIntentSequence
            },
            onSubscriptionMutationConfirmed: { [weak self] channelId, subscribed, operationVersion in
                guard let self else { return false }
                return self.updateSubscriptionStatus(
                    channelId: channelId,
                    subscribed: subscribed,
                    operationVersion: operationVersion > 0 ? operationVersion : nil,
                    expectedSessionGeneration: generation,
                    expectedCacheNamespace: expectedNamespace
                )
            },
            beginWatchLaterMutation: { [weak self] _ in
                guard let self, !self.isSigningOut, self.sessionGeneration == generation,
                      self.auth.isAuthenticated, self.currentCacheNamespace == expectedNamespace else { return 0 }
                self.watchLaterIntentSequence &+= 1
                return self.watchLaterIntentSequence
            },
            onWatchLaterMutationConfirmed: { [weak self] videoId, saved, operationVersion in
                guard let self else { return false }
                return self.confirmWatchLaterIntent(videoId: videoId, saved: saved, operationVersion: operationVersion,
                    expectedSessionGeneration: generation, expectedCacheNamespace: expectedNamespace)
            },
            isWatchLaterIntentObsolete: { [weak self] videoId, operationVersion in
                guard let self, self.sessionGeneration == generation,
                      self.currentCacheNamespace == expectedNamespace else { return true }
                return operationVersion < self.latestAppliedWatchLaterIntentByVideo[videoId, default: 0]
            },
            subscriptionLookup: { [weak self] channelId in
                guard let self, !self.isSigningOut, self.sessionGeneration == generation,
                      self.currentCacheNamespace == expectedNamespace else { return nil }
                if let observed = self.subscriptionObservations[channelId] { return observed.subscribed }
                if self.subscribedChannels.contains(where: { $0.id == channelId }) { return true }
                return self.subscriptionLocalMutations[channelId]?.subscribed
            }
        )
        store.nextAccountEvent = { [weak self] in self?.nextAccountEvent() ?? 0 }
        store.onLikeConfirmed = { [weak self] videoId, liked, intent in
            guard let self, self.sessionGeneration == generation, self.currentCacheNamespace == expectedNamespace,
                  intent > self.latestConfirmedLikeByVideo[videoId, default: 0] else { return }
            self.latestConfirmedLikeByVideo[videoId] = intent
            guard let feed = self.feedStores[.liked] else { return }
            if liked {
                feed.expectInsertion(id: videoId)
                if self.activeFeedSource == .liked { self.refreshLibraryFeedIfNeededOnBrowseView() }
            } else {
                feed.removeVideo(id: videoId)
            }
        }
        return store
    }

    private func nextAccountEvent() -> UInt64 {
        accountEventSequence &+= 1
        return accountEventSequence
    }

    private func recordSubscriptionObservation(_ channelId: String, subscribed: Bool, version: UInt64) {
        guard version > (subscriptionObservations[channelId]?.version ?? 0) else { return }
        subscriptionObservations[channelId] = (version, subscribed)
        for store in watchStoresByTabID.values {
            store.observeSubscription(for: channelId, subscribed: subscribed)
        }
    }

    // A newer partial list confirms the IDs it contains. An older traversal
    // must not replay a removal that this positive observation superseded.
    private func discardSupersededRemovals(in ids: Set<String>, readVersion: UInt64) {
        for id in ids {
            if let prior = watchLaterConfirmations[id], !prior.saved, prior.version < readVersion {
                watchLaterConfirmations.removeValue(forKey: id)
            }
        }
    }

    public func isVideoInWatchLater(_ videoId: String) -> Bool {
        guard !isSigningOut,
              let activeNamespace = currentCacheNamespace,
              watchLaterOwnerNamespace == activeNamespace else {
            return false
        }
        return watchLaterVideoIDs.contains(videoId)
    }

    @discardableResult
    private func confirmWatchLaterIntent(
        videoId: String,
        saved: Bool,
        operationVersion: UInt64,
        expectedSessionGeneration: UInt64,
        expectedCacheNamespace: String?
    ) -> Bool {
        guard !isSigningOut, auth.isAuthenticated, sessionGeneration == expectedSessionGeneration,
              currentCacheNamespace == expectedCacheNamespace else { return false }
        guard operationVersion >= latestAppliedWatchLaterIntentByVideo[videoId, default: 0] else {
            // An older success may have been applied out of order remotely; force a fresh read on next browse.
            // Never resend a mutation whose server-side outcome is ambiguous.
            watchLaterFeedNeedsRefresh = true
            feedStores[.watchLater]?.markStale()
            return false
        }
        latestAppliedWatchLaterIntentByVideo[videoId] = operationVersion
        updateWatchLaterStatus(videoId: videoId, saved: saved,
            expectedSessionGeneration: expectedSessionGeneration, expectedCacheNamespace: expectedCacheNamespace)
        return true
    }

    public func updateWatchLaterStatus(
        videoId: String,
        saved: Bool,
        expectedSessionGeneration: UInt64? = nil,
        expectedCacheNamespace: String? = nil
    ) {
        if let expectedSessionGeneration, expectedSessionGeneration != sessionGeneration { return }
        if let expectedCacheNamespace, expectedCacheNamespace != currentCacheNamespace { return }
        applyWatchLaterStatus(videoId: videoId, saved: saved, readVersion: nil)
    }

    private func applyWatchLaterStatus(videoId: String, saved: Bool, readVersion: UInt64?) {
        guard !isSigningOut, auth.isAuthenticated, let activeNamespace = currentCacheNamespace else { return }
        let ownerChanged = watchLaterOwnerNamespace != activeNamespace
        if ownerChanged {
            watchLaterVideoIDs.removeAll()
            watchLaterOwnerNamespace = activeNamespace
            watchLaterRemovedBeforeMergeIDs.removeAll()
            watchLaterConfirmations.removeAll()
        }
        watchLaterMutationVersion &+= 1
        watchLaterConfirmations[videoId] = (readVersion ?? nextAccountEvent(), saved)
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
        for store in watchStoresByTabID.values {
            store.syncExternalWatchLaterState(for: videoId, saved: saved, readVersion: readVersion)
        }
        if saved {
            feedStores[.watchLater]?.clearRemovedVideo(id: videoId)
            watchLaterFeedNeedsRefresh = true
            refreshLibraryFeedIfNeededOnBrowseView()
        } else {
            // The external filter already compares this removal with the
            // original playlist read, including later continuation pages.
            feedStores[.watchLater]?.discardVideo(id: videoId)
        }
    }

    @discardableResult
    public func updateSubscriptionStatus(
        channelId: String,
        subscribed: Bool,
        operationVersion: UInt64? = nil,
        expectedSessionGeneration: UInt64? = nil,
        expectedCacheNamespace: String? = nil
    ) -> Bool {
        guard !isSigningOut,
              auth.isAuthenticated,
              let activeNamespace = currentCacheNamespace else {
            return false
        }
        if let expectedSessionGeneration, expectedSessionGeneration != sessionGeneration {
            return false
        }
        if let expectedCacheNamespace, expectedCacheNamespace != activeNamespace {
            return false
        }

        let appliedIntentVersion: UInt64
        if let operationVersion {
            guard operationVersion >= latestAppliedSubscriptionIntentByChannel[channelId, default: 0] else {
                return false
            }
            appliedIntentVersion = operationVersion
        } else {
            subscriptionIntentSequence &+= 1
            appliedIntentVersion = subscriptionIntentSequence
        }
        latestAppliedSubscriptionIntentByChannel[channelId] = appliedIntentVersion
        subscriptionObservations[channelId] = (nextAccountEvent(), subscribed)

        subscriptionMutationVersion &+= 1
        var summary: ChannelSummary?
        if let existingChannel = subscribedChannels.first(where: { $0.id == channelId }) {
            summary = existingChannel
        } else {
            for store in watchStoresByTabID.values {
                if (store.details?.channelId ?? store.video.channelId) == channelId {
                    let title = store.details?.channelName.isEmpty == false ? store.details!.channelName : store.activeChannelName
                    if !title.isEmpty {
                        summary = ChannelSummary(
                            id: channelId,
                            title: title,
                            avatarURL: store.details?.channelAvatarURL ?? store.video.channelAvatarURL
                        )
                        break
                    }
                }
            }
        }
        subscriptionLocalMutations[channelId] = (
            version: subscriptionMutationVersion,
            subscribed: subscribed,
            summary: summary
        )
        if subscriptionLocalMutations.count > 256, subscriptionMutationVersion > 128 {
            let cutoff = subscriptionMutationVersion - 128
            subscriptionLocalMutations = subscriptionLocalMutations.filter { $0.value.version >= cutoff }
        }

        for store in watchStoresByTabID.values {
            store.syncExternalSubscriptionState(
                for: channelId,
                subscribed: subscribed,
                operationVersion: appliedIntentVersion
            )
        }
        let reconciledChannels = Self.reconcileChannels(
            subscribedChannels,
            applying: [channelId: (version: subscriptionMutationVersion, subscribed: subscribed, summary: summary)],
            newerThan: 0
        )
        if reconciledChannels != subscribedChannels {
            subscribedChannels = reconciledChannels
            persistSubscribedChannels(reconciledChannels, namespace: activeNamespace)
        }
        feedStores[.subscriptions]?.markStale()
        return true
    }

    private static func reconcileChannels(
        _ base: [ChannelSummary],
        applying mutations: [String: (version: UInt64, subscribed: Bool, summary: ChannelSummary?)],
        newerThan startVersion: UInt64
    ) -> [ChannelSummary] {
        var result = base
        let ordered = mutations.filter { $0.value.version > startVersion }.sorted { $0.value.version < $1.value.version }
        for (channelId, mutation) in ordered {
            if mutation.subscribed {
                if !result.contains(where: { $0.id == channelId }), let summary = mutation.summary {
                    result.append(summary)
                }
            } else {
                result.removeAll { $0.id == channelId }
            }
        }
        return result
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
        guard let expectedNamespace = currentCacheNamespace,
              expectedNamespace == appliedSessionNamespace else {
            return
        }
        let generation = sessionGeneration
        watchLaterIntentSequence &+= 1
        let operationVersion = watchLaterIntentSequence
        do {
            try await innerTube.editWatchLater(
                videoId: videoId,
                add: true,
                expectedSessionNamespace: expectedNamespace
            )
            guard !isSigningOut,
                  generation == sessionGeneration,
                  currentCacheNamespace == expectedNamespace,
                  !Task.isCancelled,
                  auth.isAuthenticated else {
                return
            }
            confirmWatchLaterIntent(
                videoId: videoId,
                saved: true,
                operationVersion: operationVersion,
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

        if activeVideoTabID != nil {
            watchRefreshID = UUID()
            return
        }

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
        openVideoTabs.removeAll()
        watchStoresByTabID.removeAll()
        videoTabAccessTick = 0
        videoTabLastAccessedTick.removeAll()
        watchLaterFeedNeedsRefresh = false
        latestConfirmedLikeByVideo.removeAll()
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
        subscribedChannels = []
        userPlaylists = []
        playlistsOwnerNamespace = nil
        watchLaterVideoIDs.removeAll()
        watchLaterOwnerNamespace = nil
        pendingWatchLaterDiskMergeNamespace = nil
        watchLaterRemovedBeforeMergeIDs.removeAll()
        watchLaterConfirmations.removeAll()
        latestAppliedWatchLaterIntentByVideo.removeAll()
        subscriptionLocalMutations.removeAll()
        subscriptionObservations.removeAll()
        latestAppliedSubscriptionIntentByChannel.removeAll()
        syncAdBlockStateFromAccountContext()
    }

    private func invalidateInFlightSessionWork() {
        sessionGeneration &+= 1
        sidebarMetadataRequestID &+= 1
        playlistRefreshRequestID &+= 1
        playlistsStateWriteVersion &+= 1
        accountEventSequence &+= 1
        lastAppliedWatchLaterAnyReadSequence = accountEventSequence
        lastAppliedWatchLaterCompleteReadSequence = accountEventSequence
        watchLaterIntentSequence &+= 1
        latestAppliedWatchLaterIntentByVideo.removeAll()
        subscriptionIntentSequence &+= 1
        latestAppliedSubscriptionIntentByChannel.removeAll()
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
        for store in feedStores.values {
            store.reset()
        }
        feedStores.removeAll()
        feedStoreOrder.removeAll()
    }
}
