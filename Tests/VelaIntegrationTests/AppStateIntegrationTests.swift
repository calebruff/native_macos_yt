import Foundation
import Observation
import Testing
@testable import VelaCore
@testable import VelaPlayback
@testable import VelaState

private enum MockFailure: Error, LocalizedError {
    case networkDown

    var errorDescription: String? {
        "Нет подключения к сети"
    }
}

actor MockInnerTubeService: InnerTubeService {
    var homeHandler: (@Sendable (String?) async throws -> FeedPage)?
    var subscriptionsHandler: (@Sendable (String?) async throws -> FeedPage)?
    var channelVideosHandler: (@Sendable (String, String?) async throws -> FeedPage)?
    var historyHandler: (@Sendable (String?) async throws -> FeedPage)?
    private var subscriptionPageHandler: (@Sendable () async throws -> SubscriptionPage)?
    var playlistsHandler: (@Sendable () async throws -> [PlaylistSummary])?
    var accountHandler: (@Sendable () async throws -> AccountInfo)?
    var playlistFeedHandler: (@Sendable (String, String?) async throws -> FeedPage)?
    var playlistThumbnailHandler: (@Sendable (String) async throws -> URL?)?
    var searchHandler: (@Sendable (String, String?) async throws -> FeedPage)?
    var watchDetailsHandler: (@Sendable (String) async throws -> WatchDetails)?
    var commentsHandler: (@Sendable (String) async throws -> CommentsPage)?
    var editWatchLaterHandler: (@Sendable (String, Bool) async throws -> Void)?
    var subscriptionHandler: (@Sendable (String, Bool) async throws -> Void)?
    var bootstrapContextHandler: (@Sendable () async -> Void)?

    private(set) var lastUpdatedCredentials: AuthCredentials?
    private(set) var fetchedHomeCount = 0
    private(set) var fetchedPlaylistsCount = 0
    private(set) var resetNetworkSessionCount = 0
    private(set) var bootstrapIfStaleCount = 0
    private(set) var fetchedPlaylistFeedIDs: [String] = []
    private(set) var fetchedPlaylistThumbnailIDs: [String] = []
    private(set) var likedActions: [(videoId: String, liked: Bool)] = []
    private(set) var watchLaterActions: [(videoId: String, add: Bool)] = []
    private(set) var subscriptionActions: [(channelId: String, subscribe: Bool)] = []

    func setHomeHandler(_ handler: (@Sendable (String?) async throws -> FeedPage)?) {
        homeHandler = handler
    }

    func setChannelVideosHandler(_ handler: (@Sendable (String, String?) async throws -> FeedPage)?) {
        channelVideosHandler = handler
    }

    func setHistoryHandler(_ handler: (@Sendable (String?) async throws -> FeedPage)?) {
        historyHandler = handler
    }

    func setAccountHandler(_ handler: (@Sendable () async throws -> AccountInfo)?) {
        accountHandler = handler
    }

    func setChannelsHandler(_ handler: (@Sendable () async throws -> [ChannelSummary])?) {
        guard let handler else {
            subscriptionPageHandler = nil
            return
        }
        subscriptionPageHandler = { SubscriptionPage(channels: try await handler()) }
    }

    func setSubscriptionPageHandler(_ handler: @escaping @Sendable () async throws -> SubscriptionPage) {
        subscriptionPageHandler = handler
    }

    func setPlaylistsHandler(_ handler: (@Sendable () async throws -> [PlaylistSummary])?) {
        playlistsHandler = handler
    }

    func setPlaylistFeedHandler(_ handler: (@Sendable (String, String?) async throws -> FeedPage)?) {
        playlistFeedHandler = handler
    }

    func setPlaylistThumbnailHandler(_ handler: (@Sendable (String) async throws -> URL?)?) {
        playlistThumbnailHandler = handler
    }

    func setSearchHandler(_ handler: (@Sendable (String, String?) async throws -> FeedPage)?) {
        searchHandler = handler
    }

    func setWatchDetailsHandler(_ handler: (@Sendable (String) async throws -> WatchDetails)?) {
        watchDetailsHandler = handler
    }

    func setCommentsHandler(_ handler: (@Sendable (String) async throws -> CommentsPage)?) {
        commentsHandler = handler
    }

    func setEditWatchLaterHandler(_ handler: (@Sendable (String, Bool) async throws -> Void)?) {
        editWatchLaterHandler = handler
    }

    func setSubscriptionHandler(_ handler: (@Sendable (String, Bool) async throws -> Void)?) {
        subscriptionHandler = handler
    }

    func setBootstrapContextHandler(_ handler: (@Sendable () async -> Void)?) {
        bootstrapContextHandler = handler
    }

    func updateCredentials(_ newCredentials: AuthCredentials) async {
        lastUpdatedCredentials = newCredentials
    }
    func bootstrapClientContext() async {
        await bootstrapContextHandler?()
    }
    func bootstrapClientContextIfStale(maxAge: TimeInterval) async {
        bootstrapIfStaleCount += 1
        await bootstrapContextHandler?()
    }
    func resetNetworkSession() async {
        resetNetworkSessionCount += 1
    }

    func fetchHome(continuation: String?) async throws -> FeedPage {
        fetchedHomeCount += 1
        if let homeHandler {
            return try await homeHandler(continuation)
        }
        return FeedPage(items: [])
    }

    func fetchSubscriptionsFeed(continuation: String?) async throws -> FeedPage {
        if let subscriptionsHandler {
            return try await subscriptionsHandler(continuation)
        }
        return FeedPage(items: [])
    }

    func fetchSubscriptionPage() async throws -> SubscriptionPage {
        try await subscriptionPageHandler?() ?? SubscriptionPage(channels: [])
    }

    func fetchSubscribedChannels() async throws -> [ChannelSummary] {
        try await fetchSubscriptionPage().channels
    }

    func fetchChannelVideos(channelId: String, continuation: String?) async throws -> FeedPage {
        if let channelVideosHandler {
            return try await channelVideosHandler(channelId, continuation)
        }
        return FeedPage(items: [])
    }

    func fetchHistory(continuation: String?) async throws -> FeedPage {
        if let historyHandler {
            return try await historyHandler(continuation)
        }
        return FeedPage(items: [])
    }

    func fetchPlaylist(playlistId: String, continuation: String?) async throws -> FeedPage {
        fetchedPlaylistFeedIDs.append(playlistId)
        if let playlistFeedHandler {
            return try await playlistFeedHandler(playlistId, continuation)
        }
        return FeedPage(items: [])
    }

    func fetchUserPlaylists() async throws -> [PlaylistSummary] {
        fetchedPlaylistsCount += 1
        if let playlistsHandler {
            return try await playlistsHandler()
        }
        return []
    }

    func fetchPlaylistLatestThumbnail(playlistId: String) async throws -> URL? {
        fetchedPlaylistThumbnailIDs.append(playlistId)
        if let playlistThumbnailHandler {
            return try await playlistThumbnailHandler(playlistId)
        }
        return nil
    }

    func fetchAccountInfo() async throws -> AccountInfo {
        if let accountHandler {
            return try await accountHandler()
        }
        return AccountInfo()
    }

    func searchVideos(query: String, continuation: String?) async throws -> FeedPage {
        if let searchHandler {
            return try await searchHandler(query, continuation)
        }
        return FeedPage(items: [])
    }

    func fetchWatchDetails(videoId: String) async throws -> WatchDetails {
        if let watchDetailsHandler {
            return try await watchDetailsHandler(videoId)
        }
        return WatchDetails(videoId: videoId, title: "Title", channelName: "Channel")
    }

    func fetchComments(continuation: String) async throws -> CommentsPage {
        if let commentsHandler {
            return try await commentsHandler(continuation)
        }
        return CommentsPage(items: [])
    }

    func setLikeStatus(videoId: String, liked: Bool) async throws {
        likedActions.append((videoId, liked))
    }

    func editWatchLater(videoId: String, add: Bool) async throws {
        watchLaterActions.append((videoId, add))
        if let editWatchLaterHandler {
            try await editWatchLaterHandler(videoId, add)
        }
    }

    func setSubscription(channelId: String, subscribe: Bool) async throws {
        subscriptionActions.append((channelId, subscribe))
        try await subscriptionHandler?(channelId, subscribe)
    }
}

@MainActor
@Observable
final class MockAuthSession: AuthSessionProviding {
    var credentials: AuthCredentials
    var isCheckingSession = false
    var isShowingLoginSheet = false
    var restoreSessionHandler: (@MainActor () async -> Void)?
    var syncSessionCookiesHandler: (@MainActor () async -> SessionCookieSyncResult)?
    var signOutBeforeClearHandler: (@MainActor () async -> Void)?
    private(set) var signOutCallCount = 0

    var isAuthenticated: Bool {
        credentials.isAuthenticated
    }

    private let snapshotCache: SnapshotCache
    private let thumbnailPipeline: ThumbnailPipeline

    init(
        credentials: AuthCredentials = AuthCredentials(cookieHeader: "SID=initial; SAPISID=initial", sapisid: "initial"),
        snapshotCache: SnapshotCache,
        thumbnailPipeline: ThumbnailPipeline
    ) {
        self.credentials = credentials
        self.snapshotCache = snapshotCache
        self.thumbnailPipeline = thumbnailPipeline
    }

    func restoreSession() async {
        await restoreSessionHandler?()
    }

    func syncSessionCookies() async -> SessionCookieSyncResult {
        await syncSessionCookiesHandler?() ?? .unchanged
    }

    @discardableResult
    func expireSession(expectedNamespace: String?) async -> Bool {
        if let expectedNamespace,
           (!isAuthenticated || credentials.cacheNamespace != expectedNamespace) {
            return false
        }
        credentials = AuthCredentials(cookieHeader: "")
        isCheckingSession = false
        return true
    }

    func signOut() async {
        signOutCallCount += 1
        await signOutBeforeClearHandler?()
        credentials = AuthCredentials(cookieHeader: "")
        await snapshotCache.clearAll()
        await thumbnailPipeline.clearAll()
    }
}

@MainActor
@Observable
final class MockPlaybackEngine: VideoPlaybackEngine {
    var state: PlaybackState = .idle
    var mode: PlaybackMode = .minimalFallback
    var currentVideoId: String?
    var currentTitle: String = ""
    var currentChannelName: String = ""
    var currentTime: TimeInterval = 0
    var duration: TimeInterval = 0
    var playbackRate: Double = 1.0
    var isMuted: Bool = false
    var isPictureInPictureActive = false

    private(set) var loadCallCount = 0
    private(set) var stopCallCount = 0
    private(set) var enterPictureInPictureCallCount = 0
    private(set) var exitPictureInPictureCallCount = 0
    private(set) var metadataUpdateCount = 0
    private(set) var lastUpdatedTitle: String?
    private(set) var lastUpdatedChannelName: String?
    private(set) var lastLoadedStartSeconds: TimeInterval = 0
    private(set) var lastLoadedPlaybackRate: Double = 1.0
    private(set) var lastLoadedMuted: Bool = false
    private(set) var lastLoadedMode: PlaybackMode = .minimalFallback

    func load(videoId: String, title: String, channelName: String, startSeconds: TimeInterval) {
        load(
            videoId: videoId,
            title: title,
            channelName: channelName,
            startSeconds: startSeconds,
            playbackRate: 1.0,
            isMuted: false,
            preferredMode: .minimalFallback
        )
    }

    func load(
        videoId: String,
        title: String,
        channelName: String,
        startSeconds: TimeInterval,
        playbackRate: Double,
        isMuted: Bool,
        preferredMode: PlaybackMode
    ) {
        loadCallCount += 1
        currentVideoId = videoId
        currentTitle = title
        currentChannelName = channelName
        currentTime = startSeconds
        self.playbackRate = playbackRate
        self.isMuted = isMuted
        self.mode = preferredMode
        lastLoadedStartSeconds = startSeconds
        lastLoadedPlaybackRate = playbackRate
        lastLoadedMuted = isMuted
        lastLoadedMode = preferredMode
        state = .playing
    }

    func updateNowPlayingMetadata(videoId: String, title: String, channelName: String) {
        guard currentVideoId == videoId else { return }
        metadataUpdateCount += 1
        currentTitle = title
        currentChannelName = channelName
        lastUpdatedTitle = title
        lastUpdatedChannelName = channelName
    }

    func play() { state = .playing }
    func pause() { state = .paused }
    func togglePlayPause() {}
    func seek(to seconds: TimeInterval) { currentTime = seconds }
    func seekBy(_ delta: TimeInterval) { currentTime += delta }
    func setPlaybackRate(_ rate: Double) { playbackRate = rate }
    func toggleMute() { isMuted.toggle() }
    func setMuted(_ muted: Bool) { isMuted = muted }
    func enterPictureInPicture() {
        guard currentVideoId != nil, !isPictureInPictureActive else { return }
        enterPictureInPictureCallCount += 1
        isPictureInPictureActive = true
    }
    func exitPictureInPicture() {
        guard isPictureInPictureActive else { return }
        exitPictureInPictureCallCount += 1
        isPictureInPictureActive = false
    }
    func togglePictureInPicture() {
        if isPictureInPictureActive {
            exitPictureInPicture()
        } else {
            enterPictureInPicture()
        }
    }
    func switchToEmbedMode() { mode = .embed }
    func switchToMinimalFallback() { mode = .minimalFallback }
    func stop() {
        if isPictureInPictureActive {
            exitPictureInPicture()
        }
        stopCallCount += 1
        currentVideoId = nil
        currentTitle = ""
        currentChannelName = ""
        currentTime = 0
        duration = 0
        playbackRate = 1.0
        isMuted = false
        state = .idle
    }
}

actor AsyncGate {
    private var arrivedContinuation: CheckedContinuation<Void, Never>?
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var didArrive = false
    private var isReleased = false

    func waitUntilArrived() async {
        if didArrive { return }
        await withCheckedContinuation { continuation in
            arrivedContinuation = continuation
        }
    }

    func arriveAndWaitForRelease() async {
        didArrive = true
        arrivedContinuation?.resume()
        arrivedContinuation = nil

        if isReleased { return }
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
    }

    func release() {
        isReleased = true
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

@Suite("AppStateIntegration")
@MainActor
struct AppStateIntegrationTests {
    private static func makeCaches() throws -> (tempRoot: URL, snapshots: SnapshotCache, thumbs: ThumbnailPipeline) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-int-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let snapshots = SnapshotCache(directory: root.appendingPathComponent("snapshots", isDirectory: true))
        let thumbs = ThumbnailPipeline(
            diskDirectory: root.appendingPathComponent("thumbs", isDirectory: true),
            maxDiskBytes: 2 * 1024 * 1024
        )
        return (root, snapshots, thumbs)
    }

    @Test("Switching accounts mid-flight discards stale Account A metadata and feed results")
    func accountSwitchDiscardsStaleResponses() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let auth = MockAuthSession(
            credentials: AuthCredentials(cookieHeader: "SID=accountA; SAPISID=sapiA", sapisid: "sapiA"),
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )
        let player = MockPlaybackEngine()
        let appState = AppState(
            innerTube: service,
            playerEngine: player,
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        let metadataGate = AsyncGate()
        let homeGate = AsyncGate()

        await service.setAccountHandler {
            await metadataGate.arriveAndWaitForRelease()
            return AccountInfo(displayName: "Account A")
        }
        await service.setHomeHandler { _ in
            await homeGate.arriveAndWaitForRelease()
            return FeedPage(items: [VideoItem(id: "video-a", title: "From A", channelName: "Chan A")])
        }

        let initialBootstrap = Task {
            await appState.bootstrap()
        }
        let initialFeedLoad = Task {
            await appState.feedStore(for: .home).loadIfNeeded(using: service)
        }

        await metadataGate.waitUntilArrived()
        await homeGate.waitUntilArrived()

        // Switch to Account B while Account A metadata and home requests are still suspended.
        auth.credentials = AuthCredentials(cookieHeader: "SID=accountB; SAPISID=sapiB", sapisid: "sapiB")
        await service.setAccountHandler {
            AccountInfo(displayName: "Account B", isPremium: true)
        }
        await service.setChannelsHandler {
            [ChannelSummary(id: "ch-b", title: "Channel B")]
        }
        await service.setPlaylistsHandler {
            [PlaylistSummary(id: "pl-b", title: "Playlist B")]
        }
        await service.setHomeHandler { _ in
            FeedPage(items: [VideoItem(id: "video-b", title: "From B", channelName: "Chan B")])
        }

        await appState.onAuthenticated()

        // Release Account A's delayed completions afterwards.
        await metadataGate.release()
        await homeGate.release()
        await initialBootstrap.value
        await initialFeedLoad.value
        await Task.yield()

        #expect(appState.accountInfo?.displayName == "Account B")
        #expect(appState.accountInfo?.isPremium == true)
        #expect(appState.subscribedChannels.map(\.id) == ["ch-b"])
        #expect(appState.userPlaylists.map(\.id) == ["pl-b"])
        #expect(appState.feedStore(for: .home).items.map(\.id) == ["video-b"])
        #expect(appState.isLoadingSidebarMetadata == false)

        let persistedAccount = await snapshots.load(
            AccountInfo.self,
            key: "account_info",
            namespace: auth.credentials.cacheNamespace
        )
        #expect(persistedAccount?.displayName == "Account B")
    }

    @Test("Sign out clears populated search history in memory and on disk")
    func signOutClearsSearchHistory() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let auth = MockAuthSession(
            credentials: AuthCredentials(cookieHeader: "SID=user1; SAPISID=sapi1", sapisid: "sapi1"),
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )
        let player = MockPlaybackEngine()
        let appState = AppState(
            innerTube: service,
            playerEngine: player,
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        appState.expandSearch()
        appState.submitSearch(query: "swift concurrency")
        appState.submitSearch(query: "macos 27")
        try await Task.sleep(for: .milliseconds(30))

        #expect(appState.searchHistory.queries == ["macos 27", "swift concurrency"])
        #expect(appState.submittedSearchQuery == "macos 27")

        let video = VideoItem(id: "vid-1", title: "Video 1", channelName: "Chan")
        appState.openVideo(video)
        player.load(videoId: video.id, title: video.title, channelName: video.channelName, startSeconds: 0)

        await appState.signOut()

        #expect(appState.searchHistory.queries.isEmpty)
        #expect(appState.searchText.isEmpty)
        #expect(appState.submittedSearchQuery == nil)
        #expect(appState.isSearchExpanded == false)
        #expect(appState.navigationPath.isEmpty)
        #expect(appState.openVideoTabs.isEmpty)
        #expect(appState.activeVideoTabID == nil)
        #expect(appState.activePlayerTabID == nil)
        #expect(appState.accountInfo == nil)
        #expect(auth.signOutCallCount == 1)
        #expect(player.stopCallCount >= 1)

        let user1Namespace = AuthCredentials(cookieHeader: "SID=user1; SAPISID=sapi1", sapisid: "sapi1").cacheNamespace
        let persistedHistory = await snapshots.load(SearchHistory.self, key: "search_history", namespace: user1Namespace)
        #expect(persistedHistory == nil)

        // Fresh AppState using the same disk cache must not resurrect signed-out history.
        let rebootedState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )
        await rebootedState.bootstrap()
        #expect(rebootedState.searchHistory.queries.isEmpty)
    }

    @Test("FeedStore and WatchStore recover cleanly after transient network errors")
    func recoversAfterNetworkErrors() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        await service.setHomeHandler { _ in throw MockFailure.networkDown }

        let feedStore = FeedStore(source: .home, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        await feedStore.loadIfNeeded(using: service)

        #expect(feedStore.items.isEmpty)
        #expect(feedStore.errorMessage == MockFailure.networkDown.errorDescription)
        #expect(feedStore.isLoading == false)

        await service.setHomeHandler { _ in
            FeedPage(items: [VideoItem(id: "ok-1", title: "Recovered", channelName: "Chan")])
        }
        await feedStore.loadIfNeeded(using: service)

        #expect(feedStore.errorMessage == nil)
        #expect(feedStore.items.map(\.id) == ["ok-1"])

        let video = VideoItem(id: "watch-1", title: "Watch Video", channelName: "Chan")
        let watchStore = WatchStore(video: video)

        await service.setWatchDetailsHandler { _ in throw MockFailure.networkDown }
        await watchStore.loadDetails(using: service)
        #expect(watchStore.details == nil)
        #expect(watchStore.detailsError == MockFailure.networkDown.errorDescription)

        await service.setWatchDetailsHandler { videoId in
            WatchDetails(
                videoId: videoId,
                title: "Recovered Watch",
                channelName: "Chan",
                commentsContinuation: "c-token-1"
            )
        }
        await watchStore.loadDetails(using: service)
        #expect(watchStore.detailsError == nil)
        #expect(watchStore.details?.title == "Recovered Watch")

        await service.setCommentsHandler { _ in throw MockFailure.networkDown }
        await watchStore.loadInitialCommentsIfNeeded(using: service)
        #expect(watchStore.comments.isEmpty)
        #expect(watchStore.commentsError == MockFailure.networkDown.errorDescription)

        await service.setCommentsHandler { _ in
            CommentsPage(items: [
                CommentItem(id: "c1", authorName: "Alice", publishedText: "just now", contentText: "Worked")
            ])
        }
        await watchStore.loadInitialCommentsIfNeeded(using: service)
        #expect(watchStore.commentsError == nil)
        #expect(watchStore.comments.map(\.id) == ["c1"])
    }

    @Test("Navigation back and refresh commands act on the top route")
    func navigationCommandsTargetTopRoute() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let playlist = PlaylistSummary(id: "PL-42", title: "Watch Next")
        let video = VideoItem(id: "v-42", title: "Clip", channelName: "Chan")

        await service.setPlaylistsHandler { [playlist] }
        await service.setPlaylistFeedHandler { _, _ in
            FeedPage(items: [video])
        }

        let auth = MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let player = MockPlaybackEngine()
        let appState = AppState(
            innerTube: service,
            playerEngine: player,
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        appState.selectedDestination = .playlists
        appState.openPlaylist(playlist)
        #expect(appState.navigationPath == [.playlist(playlist)])

        // Refresh while a playlist detail is pushed refreshes that playlist's videos, not the playlist catalog.
        await appState.refreshActiveFeed()
        let playlistFeedFetches = await service.fetchedPlaylistFeedIDs
        let playlistCatalogFetchesDuringDetail = await service.fetchedPlaylistsCount
        #expect(playlistFeedFetches == ["PL-42"])
        #expect(playlistCatalogFetchesDuringDetail == 0)
        #expect(appState.feedStore(for: .playlist(playlist)).items.map(\.id) == ["v-42"])

        // Open video as a tab over the playlist, refresh -> bumps watchRefreshID.
        appState.openVideo(video)
        #expect(appState.activeVideoTab?.video.id == "v-42")
        #expect(appState.navigationPath == [.playlist(playlist)])
        let prevRefreshID = appState.watchRefreshID
        await appState.refreshActiveFeed()
        #expect(appState.watchRefreshID != prevRefreshID)
        #expect(await service.fetchedPlaylistFeedIDs.count == 1)

        // Back switches from the video tab back to the playlist while keeping the live player alive.
        appState.navigateBack()
        #expect(appState.activeVideoTabID == nil)
        #expect(appState.activePlayerTabID != nil)
        #expect(appState.navigationPath == [.playlist(playlist)])
        #expect(player.stopCallCount == 0)

        // Closing the open video tab stops playback, and second Back pops the playlist.
        appState.closeAllVideoTabs()
        #expect(player.stopCallCount == 1)

        appState.navigateBack()
        #expect(appState.navigationPath.isEmpty)

        // Refresh on the Playlists root refreshes the catalog.
        await appState.refreshActiveFeed()
        #expect(await service.fetchedPlaylistsCount == 1)
    }

    @Test("FeedStores stay bounded by LRU limit while preserving core and active feeds")
    func feedStoreLRUBound() throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let auth = MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let appState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs,
            maxRetainedFeedStores: 4
        )

        let homeStore = appState.feedStore(for: .home)
        let subsStore = appState.feedStore(for: .subscriptions)
        let q1Store = appState.feedStore(for: .search("q1"))
        _ = appState.feedStore(for: .search("q2"))

        appState.submittedSearchQuery = "q3"
        let q3Store = appState.feedStore(for: .search("q3"))
        #expect(appState.retainedFeedSources.count == 4)

        // q1 should have been evicted while .home and .subscriptions stay retained.
        #expect(appState.retainedFeedSources.contains(.home))
        #expect(appState.retainedFeedSources.contains(.subscriptions))
        #expect(appState.retainedFeedSources.contains(.search("q3")))
        #expect(!appState.retainedFeedSources.contains(.search("q1")))

        // Evicting q1 produced a distinct new instance on subsequent access, while active stores kept identity.
        let q1Rebuilt = appState.feedStore(for: .search("q1"))
        #expect(q1Rebuilt !== q1Store)
        #expect(appState.feedStore(for: .home) === homeStore)
        #expect(appState.feedStore(for: .subscriptions) === subsStore)
        _ = q3Store
    }

    @Test("Playlist thumbnails are fetched lazily per visible card rather than eagerly in bulk")
    func playlistThumbnailsLoadLazily() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let playlists = (1...8).map { PlaylistSummary(id: "PL-\($0)", title: "Playlist \($0)") }
        await service.setPlaylistsHandler { playlists }
        await service.setPlaylistThumbnailHandler { id in
            URL(string: "https://example.com/\(id).jpg")
        }

        let auth = MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let appState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        await appState.loadSidebarMetadata()
        #expect(appState.userPlaylists.count == 8)
        #expect(await service.fetchedPlaylistThumbnailIDs.isEmpty)

        await appState.loadLatestThumbnailIfNeeded(for: playlists[2])
        #expect(await service.fetchedPlaylistThumbnailIDs == ["PL-3"])
        #expect(appState.userPlaylists[2].thumbnailURL?.absoluteString == "https://example.com/PL-3.jpg")

        // Second call for the same playlist should not re-fetch.
        await appState.loadLatestThumbnailIfNeeded(for: appState.userPlaylists[2])
        #expect(await service.fetchedPlaylistThumbnailIDs == ["PL-3"])
    }
}
