import Foundation
import Observation
import Testing
@testable import VelaCore
@testable import VelaPlayback
@testable import VelaState

private enum P1TestError: Error, LocalizedError {
    case playlistsUnavailable
    case detailsUnavailable

    var errorDescription: String? {
        switch self {
        case .playlistsUnavailable:
            return "Не удалось загрузить плейлисты"
        case .detailsUnavailable:
            return "Не удалось загрузить описание"
        }
    }
}

private final class AtomicBoolFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

@MainActor
private final class ControlledCookieStore: CookieStoreProviding {
    var cookies: [HTTPCookie]
    var onDeleteCookie: (@MainActor (HTTPCookie) async -> Void)?
    private(set) var deleteCount = 0

    init(cookies: [HTTPCookie]) {
        self.cookies = cookies
    }

    func allCookies() async -> [HTTPCookie] {
        cookies
    }

    func deleteCookie(_ cookie: HTTPCookie) async {
        deleteCount += 1
        if let onDeleteCookie {
            await onDeleteCookie(cookie)
        }
        cookies.removeAll { $0 === cookie || ($0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path) }
    }
}

@Suite("P1 State and Lifecycle Fixes")
@MainActor
struct P1StateFixTests {
    private static func makeCaches() throws -> (root: URL, snapshots: SnapshotCache, thumbs: ThumbnailPipeline) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-p1-state-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let snapshots = SnapshotCache(directory: root.appendingPathComponent("snapshots", isDirectory: true))
        let thumbs = ThumbnailPipeline(
            diskDirectory: root.appendingPathComponent("thumbs", isDirectory: true),
            maxDiskBytes: 2 * 1024 * 1024
        )
        return (root, snapshots, thumbs)
    }

    private static func makeCookie(name: String, value: String, domain: String = ".youtube.com") throws -> HTTPCookie {
        enum CookieError: Error { case invalid }
        guard let cookie = HTTPCookie(properties: [
            .domain: domain,
            .path: "/",
            .name: name,
            .value: value,
            .secure: "TRUE"
        ]) else {
            throw CookieError.invalid
        }
        return cookie
    }

    // MARK: - P1-25

    @Test("P1-25: transitionToExpiredSession clears AppState synchronously before awaiting cookie deletion")
    func expireSessionCallsOnAccountWillChangeSynchronously() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        await service.setPlaylistsHandler { [PlaylistSummary(id: "PL-A", title: "Private")] }
        let cookieA = try Self.makeCookie(name: "SAPISID", value: "sapi-p1-25-a")
        let cookieStore = ControlledCookieStore(cookies: [cookieA])
        let auth = AuthSessionManager(
            innerTube: service,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs,
            cookieStore: cookieStore
        )
        let player = MockPlaybackEngine()
        let app = AppState(
            innerTube: service,
            playerEngine: player,
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        await app.bootstrap()
        app.openVideo(VideoItem(id: "v1", title: "Video", channelName: "Ch"))
        app.submitSearch(query: "private-query")
        try #require(auth.isAuthenticated)
        try #require(app.userPlaylists.map(\.id) == ["PL-A"])
        try #require(app.openVideoTabs.count == 1)

        let deleteGate = AsyncGate()
        cookieStore.onDeleteCookie = { _ in
            await deleteGate.arriveAndWaitForRelease()
        }

        let targetNamespace = auth.credentials.cacheNamespace
        let expireTask = Task {
            await auth.expireSession(expectedNamespace: targetNamespace)
        }
        await deleteGate.waitUntilArrived()

        // Before cookie deletion even completes, auth and AppState presentation must already be cleared.
        #expect(!auth.isAuthenticated)
        #expect(app.openVideoTabs.isEmpty)
        #expect(app.userPlaylists.isEmpty)
        #expect(app.searchHistory.queries.isEmpty)
        #expect(player.stopCallCount >= 1)

        await deleteGate.release()
        let expired = await expireTask.value
        #expect(expired == true)
    }

    @Test("P1-25: syncSessionCookiesIfNeeded clears personal state when auth lost authentication even if sync returns unchanged")
    func syncSessionCookiesIfNeededHandlesUnchangedAfterAuthLoss() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        await service.setPlaylistsHandler { [PlaylistSummary(id: "PL-1", title: "Mine")] }
        let creds = AuthCredentials(cookieHeader: "SAPISID=sapi-loss", sapisid: "sapi-loss")
        let auth = MockAuthSession(credentials: creds, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let app = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        await app.bootstrap()
        app.openVideo(VideoItem(id: "v-loss", title: "Clip", channelName: "Ch"))
        try #require(app.userPlaylists.map(\.id) == ["PL-1"])

        // Simulate auth losing credentials mid-sync while syncSessionCookies reports .unchanged.
        auth.syncSessionCookiesHandler = {
            auth.credentials = AuthCredentials(cookieHeader: "")
            return .unchanged
        }

        await app.syncSessionCookiesIfNeeded()
        #expect(!auth.isAuthenticated)
        #expect(app.userPlaylists.isEmpty)
        #expect(app.openVideoTabs.isEmpty)
        #expect(await service.lastUpdatedCredentials?.isAuthenticated == false)
    }

    @Test("P1-25: syncSessionCookies updates credentials before firing onAccountWillChange on account switch")
    func syncSessionCookiesSetsNewCredentialsBeforeAccountChangeCallback() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let cookieA = try Self.makeCookie(name: "SAPISID", value: "sapi-switch-1")
        let cookieB = try Self.makeCookie(name: "SAPISID", value: "sapi-switch-2")
        let credsB = AuthSessionManager.extractCredentials(from: [cookieB])
        let cookieStore = ControlledCookieStore(cookies: [cookieA])
        let auth = AuthSessionManager(
            innerTube: service,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs,
            cookieStore: cookieStore
        )

        await auth.restoreSession()
        try #require(auth.isAuthenticated)

        var namespaceObservedInCallback: String?
        auth.onAccountWillChange = {
            namespaceObservedInCallback = auth.credentials.cacheNamespace
        }

        cookieStore.cookies = [cookieB]
        let result = await auth.syncSessionCookies()
        #expect(result == .accountChanged)
        #expect(namespaceObservedInCallback == credsB.cacheNamespace)
    }

    // MARK: - P1-26

    @Test("P1-26: Concurrent AuthSessionManager.signOut calls coalesce into one teardown")
    func authSessionManagerCoalescesConcurrentSignOut() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let cookieA = try Self.makeCookie(name: "SAPISID", value: "sapi-co")
        let cookieStore = ControlledCookieStore(cookies: [cookieA])
        let gate = AsyncGate()
        cookieStore.onDeleteCookie = { _ in
            await gate.arriveAndWaitForRelease()
        }

        let auth = AuthSessionManager(
            innerTube: service,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs,
            cookieStore: cookieStore
        )
        await auth.restoreSession()
        try #require(auth.isAuthenticated)

        let first = Task { await auth.signOut() }
        await gate.waitUntilArrived()

        let second = Task { await auth.signOut() }
        await Task.yield()

        // Second call must wait for the first signOut task instead of deleting again or returning early.
        #expect(cookieStore.deleteCount == 1)

        await gate.release()
        await first.value
        await second.value

        #expect(cookieStore.deleteCount == 1)
        #expect(!auth.isAuthenticated)
        #expect(cookieStore.cookies.isEmpty)
    }

    @Test("P1-26: Concurrent AppState.signOut calls coalesce into one teardown")
    func appStateCoalescesConcurrentSignOut() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let auth = MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let gate = AsyncGate()
        auth.signOutBeforeClearHandler = {
            await gate.arriveAndWaitForRelease()
        }

        let app = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        let first = Task { await app.signOut() }
        await gate.waitUntilArrived()
        let second = Task { await app.signOut() }
        await Task.yield()

        #expect(auth.signOutCallCount == 1)

        await gate.release()
        await first.value
        await second.value

        #expect(auth.signOutCallCount == 1)
        #expect(!auth.isAuthenticated)
    }

    // MARK: - P1-27

    @Test("P1-27: WatchStore notifies @Observable subscribers immediately when loading cancels or finishes")
    func watchStoreLoadingStateNotifiesObservableOnCancel() async throws {
        let service = MockInnerTubeService()
        let video = VideoItem(id: "obs-1", title: "Observable", channelName: "Ch", channelId: "UC1")
        let store = WatchStore(video: video)

        let detailsGate = AsyncGate()
        await service.setWatchDetailsHandler { id in
            await detailsGate.arriveAndWaitForRelease()
            return WatchDetails(videoId: id, title: "Loaded", channelName: "Ch", commentsContinuation: "c1")
        }

        let detailsTask = Task { await store.loadDetails(using: service) }
        await detailsGate.waitUntilArrived()
        try #require(store.isLoadingDetails)

        let detailsDidNotify = AtomicBoolFlag()
        let loadingBeforeCancel = withObservationTracking {
            store.isLoadingDetails
        } onChange: {
            detailsDidNotify.set()
        }
        #expect(loadingBeforeCancel == true)

        detailsTask.cancel()
        #expect(!store.isLoadingDetails)
        #expect(detailsDidNotify.isSet == true)

        await detailsGate.release()
        await detailsTask.value

        // Load details cleanly, then verify comments cancellation notifies @Observable too.
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "Loaded", channelName: "Ch", commentsContinuation: "c1")
        }
        await store.loadDetails(using: service)
        try #require(store.commentsContinuation == "c1")

        let commentsGate = AsyncGate()
        await service.setCommentsHandler { _ in
            await commentsGate.arriveAndWaitForRelease()
            return CommentsPage(items: [])
        }
        let commentsTask = Task { await store.loadInitialCommentsIfNeeded(using: service) }
        await commentsGate.waitUntilArrived()
        try #require(store.isLoadingComments)

        let commentsDidNotify = AtomicBoolFlag()
        let loadingCommentsBeforeCancel = withObservationTracking {
            store.isLoadingComments
        } onChange: {
            commentsDidNotify.set()
        }
        #expect(loadingCommentsBeforeCancel == true)

        commentsTask.cancel()
        #expect(!store.isLoadingComments)
        #expect(commentsDidNotify.isSet == true)

        await commentsGate.release()
        await commentsTask.value
    }

    @Test("P1-27: WatchStore top-level comment pagination does not invalidate in-flight reply loads")
    func watchStoreLoadMoreCommentsDoesNotCancelInFlightReplies() async throws {
        let service = MockInnerTubeService()
        let video = VideoItem(id: "rep-1", title: "Video", channelName: "Ch")
        let store = WatchStore(video: video)

        let parent = CommentItem(
            id: "parent-1",
            authorName: "Alice",
            publishedText: "1h",
            contentText: "Top",
            replyCountText: "1",
            repliesContinuation: "reply-tok-1"
        )
        let page2Comment = CommentItem(id: "top-2", authorName: "Bob", publishedText: "2h", contentText: "Page 2")
        let replyItem = CommentItem(id: "reply-1", authorName: "Carol", publishedText: "30m", contentText: "Reply")

        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "Video", channelName: "Ch", commentsContinuation: "top-p1")
        }
        await service.setCommentsHandler { token in
            if token == "top-p1" {
                return CommentsPage(items: [parent], continuation: "top-p2")
            }
            return CommentsPage(items: [])
        }

        await store.loadDetails(using: service)
        await store.loadInitialCommentsIfNeeded(using: service)
        try #require(store.comments.map(\.id) == ["parent-1"])

        let replyGate = AsyncGate()
        await service.setCommentsHandler { token in
            switch token {
            case "reply-tok-1":
                await replyGate.arriveAndWaitForRelease()
                return CommentsPage(items: [replyItem])
            case "top-p2":
                return CommentsPage(items: [page2Comment])
            default:
                return CommentsPage(items: [])
            }
        }

        let replyTask = Task { await store.toggleReplies(for: parent, using: service) }
        await replyGate.waitUntilArrived()
        #expect(store.loadingRepliesFor.contains("parent-1"))

        await store.loadMoreComments(using: service)
        #expect(store.comments.map(\.id) == ["parent-1", "top-2"])

        await replyGate.release()
        await replyTask.value

        #expect(!store.loadingRepliesFor.contains("parent-1"))
        #expect(store.expandedReplies["parent-1"]?.map(\.id) == ["reply-1"])
    }

    // MARK: - P1-28

    @Test("P1-28: FeedStore refresh(force: false) and loadMore supersede cancelled unwinding tasks")
    func feedStoreSupersedesCancelledRefreshAndLoadMore() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let staleRefreshGate = AsyncGate()
        let freshRefreshGate = AsyncGate()
        let v1 = VideoItem(id: "v1", title: "Fresh 1", channelName: "Ch")
        let v2 = VideoItem(id: "v2", title: "Fresh 2", channelName: "Ch")

        await service.setHomeHandler { _ in
            await staleRefreshGate.arriveAndWaitForRelease()
            return FeedPage(items: [VideoItem(id: "stale", title: "Stale", channelName: "Old")])
        }

        let store = FeedStore(source: .home, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let cancelledRefresh = Task { await store.refresh(using: service, force: false) }
        await staleRefreshGate.waitUntilArrived()
        cancelledRefresh.cancel()

        // Returning view calls force: false while cancelledRefresh is still unwinding.
        await service.setHomeHandler { _ in
            await freshRefreshGate.arriveAndWaitForRelease()
            return FeedPage(items: [v1], continuation: "p2")
        }
        let replacementRefresh = Task { await store.refresh(using: service, force: false) }
        await freshRefreshGate.waitUntilArrived()

        // Unwind old cancelled task while replacement is active -> must not clear isLoading or items.
        await staleRefreshGate.release()
        await cancelledRefresh.value
        #expect(store.isLoading == true)

        await freshRefreshGate.release()
        await replacementRefresh.value
        #expect(store.isLoading == false)
        #expect(store.items == [v1])
        #expect(store.continuation == "p2")

        // Now verify loadMore also supersedes a cancelled unwinding loadMore task without clobbering isLoadingMore.
        let staleMoreGate = AsyncGate()
        let freshMoreGate = AsyncGate()
        await service.setHomeHandler { _ in
            await staleMoreGate.arriveAndWaitForRelease()
            return FeedPage(items: [VideoItem(id: "stale-p2", title: "Stale P2", channelName: "Old")])
        }
        let cancelledMore = Task { await store.loadMore(using: service) }
        await staleMoreGate.waitUntilArrived()
        cancelledMore.cancel()

        await service.setHomeHandler { _ in
            await freshMoreGate.arriveAndWaitForRelease()
            return FeedPage(items: [v2], continuation: nil)
        }
        let replacementMore = Task { await store.loadMore(using: service) }
        await freshMoreGate.waitUntilArrived()

        await staleMoreGate.release()
        await cancelledMore.value
        #expect(store.isLoadingMore == true)

        await freshMoreGate.release()
        await replacementMore.value
        #expect(store.isLoadingMore == false)
        #expect(store.items == [v1, v2])
        #expect(store.continuation == nil)
    }

    // MARK: - P1-29

    @Test("P1-29: Shared loadSidebarMetadata and refreshPlaylists still commit when first caller cancels")
    func sharedSidebarAndPlaylistsFetchCommitAfterFirstCallerCancels() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let sidebarGate = AsyncGate()
        await service.setChannelsHandler {
            await sidebarGate.arriveAndWaitForRelease()
            return [ChannelSummary(id: "UC-shared", title: "Shared Channel")]
        }
        await service.setAccountHandler {
            AccountInfo(displayName: "Shared User", isPremium: true)
        }

        let auth = MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let app = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        let firstSidebarCaller = Task { await app.loadSidebarMetadata(force: false) }
        await sidebarGate.waitUntilArrived()
        firstSidebarCaller.cancel()

        // Returning view calls force: false while the shared fetch is still in flight.
        let secondSidebarCaller = Task { await app.loadSidebarMetadata(force: false) }
        await Task.yield()

        await sidebarGate.release()
        await firstSidebarCaller.value
        await secondSidebarCaller.value

        #expect(app.subscribedChannels.map(\.id) == ["UC-shared"])
        #expect(app.accountInfo?.displayName == "Shared User")
        #expect(app.isLoadingSidebarMetadata == false)

        // Same test for refreshPlaylists(force: false).
        let playlistsGate = AsyncGate()
        await service.setPlaylistsHandler {
            await playlistsGate.arriveAndWaitForRelease()
            return [PlaylistSummary(id: "PL-shared", title: "Shared Playlist")]
        }

        let firstPlaylistsCaller = Task { await app.refreshPlaylists(force: false) }
        await playlistsGate.waitUntilArrived()
        firstPlaylistsCaller.cancel()

        let secondPlaylistsCaller = Task { await app.refreshPlaylists(force: false) }
        await Task.yield()

        await playlistsGate.release()
        await firstPlaylistsCaller.value
        await secondPlaylistsCaller.value

        #expect(app.userPlaylists.map(\.id) == ["PL-shared"])
        #expect(app.isLoadingPlaylists == false)
        #expect(await service.fetchedPlaylistsCount == 2) // 1 from sidebar + 1 shared refreshPlaylists
    }

    // MARK: - P1-30

    @Test("P1-30: loadCachedAccountState does not overwrite newer network playlists or accountInfo")
    func cachedAccountLoadDoesNotClobberFreshNetworkPlaylistsOrAccount() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let creds = AuthCredentials(cookieHeader: "SAPISID=sapi-p1-30", sapisid: "sapi-p1-30")
        let namespace = try #require(creds.cacheNamespace)
        await snapshots.save(
            [PlaylistSummary(id: "PL-OLD", title: "Stale Disk")],
            key: "user_playlists",
            namespace: namespace
        )
        await snapshots.save(
            AccountInfo(displayName: "Stale Disk User", isPremium: false),
            key: "account_info",
            namespace: namespace
        )

        let service = MockInnerTubeService()
        await service.setPlaylistsHandler { [PlaylistSummary(id: "PL-NEW", title: "Fresh Network")] }
        await service.setAccountHandler { AccountInfo(displayName: "Fresh Premium", isPremium: true) }

        let auth = MockAuthSession(credentials: creds, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let app = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        // Fresh network fetch completes before bootstrap's cached state load runs.
        await app.loadSidebarMetadata(force: true)
        try #require(app.userPlaylists.map(\.id) == ["PL-NEW"])
        try #require(app.accountInfo?.displayName == "Fresh Premium")
        try #require(app.isAdBlockEnabled == false)

        // Clear disk cache and re-seed stale playlists only (leaving account_info nil on disk)
        // to simulate an older snapshot / missing account cache returning during bootstrap.
        await snapshots.clear(namespace: namespace)
        await snapshots.save(
            [PlaylistSummary(id: "PL-OLD", title: "Stale Disk")],
            key: "user_playlists",
            namespace: namespace
        )

        // Block network in bootstrap so only loadCachedAccountState executes before failure.
        await service.setPlaylistsHandler { throw P1TestError.playlistsUnavailable }
        await service.setAccountHandler { throw P1TestError.detailsUnavailable }

        await app.bootstrap()

        #expect(app.userPlaylists.map(\.id) == ["PL-NEW"])
        #expect(app.accountInfo?.displayName == "Fresh Premium")
        #expect(app.accountInfo?.isPremium == true)
        #expect(app.isAdBlockEnabled == false)
    }

    // MARK: - P1-31

    @Test("P1-31: performAuthenticatedTransition awaits pending channelsSaveTask before resetting")
    func authenticatedTransitionAwaitsChannelsSaveTask() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let creds = AuthCredentials(cookieHeader: "SAPISID=sapi-p1-31", sapisid: "sapi-p1-31")
        let auth = MockAuthSession(credentials: creds, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let app = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        let video = VideoItem(id: "sub-v1", title: "Sub Video", channelName: "Saved Channel", channelId: "UC-save-1")
        let watch = app.watchStore(for: app.openVideoInBackgroundTab(video))
        await watch.toggleSubscribe(using: service)
        try #require(app.subscribedChannels.map(\.id) == ["UC-save-1"])

        // Immediately trigger onAuthenticated() without sleeping for channelsSaveTask.
        await service.setSubscriptionPageHandler { throw P1TestError.detailsUnavailable }
        await app.onAuthenticated()

        #expect(app.subscribedChannels.map(\.id) == ["UC-save-1"])
        let persisted = await snapshots.load(
            [ChannelSummary].self,
            key: "subscribed_channels",
            namespace: creds.cacheNamespace
        )
        #expect(persisted?.map(\.id) == ["UC-save-1"])
    }

    // MARK: - P1-32

    @Test("P1-32: clearSearchHistory followed by submitSearch before loadCachedAccountState is not overwritten")
    func clearThenSubmitSearchBeforeCachedLoadPreservesNewQuery() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let creds = AuthCredentials(cookieHeader: "SAPISID=sapi-p1-32", sapisid: "sapi-p1-32")
        let namespace = try #require(creds.cacheNamespace)
        await snapshots.save(
            SearchHistory(queries: ["old-1", "old-2"]),
            key: "search_history",
            namespace: namespace
        )

        let restoreGate = AsyncGate()
        let service = MockInnerTubeService()
        let auth = MockAuthSession(credentials: creds, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        auth.restoreSessionHandler = {
            await restoreGate.arriveAndWaitForRelease()
        }

        let app = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        let bootstrapTask = Task { await app.bootstrap() }
        await restoreGate.waitUntilArrived()

        // User clears history and submits a fresh search before loadCachedAccountState runs.
        app.clearSearchHistory()
        app.submitSearch(query: "brand-new")
        try await Task.sleep(for: .milliseconds(30))
        // Simulate stale disk content still present when loadCachedAccountState reads it.
        await snapshots.save(
            SearchHistory(queries: ["old-1", "old-2"]),
            key: "search_history",
            namespace: namespace
        )

        await restoreGate.release()
        await bootstrapTask.value

        #expect(app.searchHistory.queries == ["brand-new"])
    }

    // MARK: - P1-37

    @Test("P1-37: existingWatchStore is read-only and emits zero Observation mutations")
    func existingWatchStoreIsReadOnly() throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let auth = MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let app = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        let tab = app.openVideoInBackgroundTab(VideoItem(id: "ro-1", title: "RO", channelName: "Ch"))
        let didMutate = AtomicBoolFlag()
        let missing = withObservationTracking {
            app.existingWatchStore(for: tab.id)
        } onChange: {
            didMutate.set()
        }
        #expect(missing == nil)
        #expect(didMutate.isSet == false)

        let created = app.watchStore(for: tab)
        let found = withObservationTracking {
            app.existingWatchStore(for: tab.id)
        } onChange: {
            didMutate.set()
        }
        #expect(found === created)
        #expect(didMutate.isSet == false)
    }

    // MARK: - P1-41 & P1-42

    @Test("P1-41: refreshPlaylists exposes playlistsError on failure while preserving cached playlists and clears on retry")
    func refreshPlaylistsErrorStateAndRecovery() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let auth = MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let app = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        await service.setPlaylistsHandler { throw P1TestError.playlistsUnavailable }
        await app.refreshPlaylists()
        #expect(app.userPlaylists.isEmpty)
        #expect(app.playlistsError == P1TestError.playlistsUnavailable.errorDescription)

        let loaded = [PlaylistSummary(id: "PL-OK", title: "Recovered")]
        await service.setPlaylistsHandler { loaded }
        await app.refreshPlaylists(force: true)
        #expect(app.playlistsError == nil)
        #expect(app.userPlaylists == loaded)

        // Subsequent failure sets playlistsError while keeping cached playlists intact.
        await service.setPlaylistsHandler { throw P1TestError.playlistsUnavailable }
        await app.refreshPlaylists(force: true)
        #expect(app.userPlaylists == loaded)
        #expect(app.playlistsError == P1TestError.playlistsUnavailable.errorDescription)

        await app.signOut()
        #expect(app.playlistsError == nil)
    }

    @Test("P1-42: isStartupLoading reflects both isBootstrapping and unauthenticated session check")
    func isStartupLoadingReflectsBootstrapAndSessionCheck() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let auth = MockAuthSession(
            credentials: AuthCredentials(cookieHeader: ""),
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )
        auth.isCheckingSession = true

        let app = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        #expect(app.isStartupLoading == true)

        auth.isCheckingSession = false
        #expect(app.isStartupLoading == false)

        let bootstrapGate = AsyncGate()
        auth.restoreSessionHandler = {
            await bootstrapGate.arriveAndWaitForRelease()
        }
        let bootstrapTask = Task { await app.bootstrap() }
        await bootstrapGate.waitUntilArrived()
        #expect(app.isBootstrapping == true)
        #expect(app.isStartupLoading == true)

        await bootstrapGate.release()
        await bootstrapTask.value
        #expect(app.isBootstrapping == false)
        #expect(app.isStartupLoading == false)
    }

    // MARK: - Wave 2: P1-31 (isComplete), P1-39 / P2-18 (stable ID identity)

    @Test("P1-39 / P2-18: FeedSource, SidebarDestination, and DetailRoute compare playlists and channels strictly by ID")
    func stableIdentityForFeedSourceSidebarAndDetailRoute() throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let plOld = PlaylistSummary(id: "PL-1", title: "Old Title", videoCountText: "10 видео", thumbnailURL: nil)
        let plNew = PlaylistSummary(
            id: "PL-1",
            title: "New Title",
            videoCountText: "12 видео",
            thumbnailURL: URL(string: "https://i.ytimg.com/vi/abc/hqdefault.jpg")
        )
        let plOther = PlaylistSummary(id: "PL-2", title: "Old Title")

        #expect(FeedSource.playlist(plOld) == FeedSource.playlist(plNew))
        #expect(FeedSource.playlist(plOld).hashValue == FeedSource.playlist(plNew).hashValue)
        #expect(FeedSource.playlist(plOld) != FeedSource.playlist(plOther))

        #expect(SidebarDestination.playlist(plOld) == SidebarDestination.playlist(plNew))
        #expect(SidebarDestination.playlist(plOld).hashValue == SidebarDestination.playlist(plNew).hashValue)
        #expect(SidebarDestination.playlist(plOld) != SidebarDestination.playlist(plOther))

        #expect(DetailRoute.playlist(plOld) == DetailRoute.playlist(plNew))
        #expect(DetailRoute.playlist(plOld).hashValue == DetailRoute.playlist(plNew).hashValue)
        #expect(DetailRoute.playlist(plOld) != DetailRoute.playlist(plOther))

        let chOld = ChannelSummary(id: "UC-1", title: "Channel", avatarURL: nil, isLive: false, hasNewContent: false)
        let chNew = ChannelSummary(
            id: "UC-1",
            title: "Channel Renamed",
            avatarURL: URL(string: "https://example.com/a.jpg"),
            isLive: true,
            hasNewContent: true
        )
        let chOther = ChannelSummary(id: "UC-2", title: "Channel")

        #expect(FeedSource.channel(chOld) == FeedSource.channel(chNew))
        #expect(FeedSource.channel(chOld).hashValue == FeedSource.channel(chNew).hashValue)
        #expect(FeedSource.channel(chOld) != FeedSource.channel(chOther))

        let app = AppState(
            innerTube: MockInnerTubeService(),
            playerEngine: MockPlaybackEngine(),
            auth: MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs),
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        #expect(app.feedStore(for: .playlist(plOld)) === app.feedStore(for: .playlist(plNew)))
        #expect(app.feedStore(for: .channel(chOld)) === app.feedStore(for: .channel(chNew)))
    }

    @Test("P1-31: SubscriptionPage.isComplete reconciles removed channels while partial pages preserve omitted ones")
    func subscriptionPageIsCompleteReconciliation() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let auth = MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let app = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        let ch1 = ChannelSummary(id: "UC-1", title: "One")
        let ch2 = ChannelSummary(id: "UC-2", title: "Two")
        await service.setSubscriptionPageHandler {
            SubscriptionPage(channels: [ch1, ch2], isComplete: true)
        }
        await app.loadSidebarMetadata(force: true)
        let watch1 = app.watchStore(for: app.openVideoInBackgroundTab(
            VideoItem(id: "v1", title: "V1", channelName: "One", channelId: "UC-1")
        ))
        try #require(watch1.isSubscribed)
        try #require(Set(app.subscribedChannels.map(\.id)) == ["UC-1", "UC-2"])

        // Partial page (isComplete == false) omitting UC-1 must NOT revoke UC-1.
        await service.setSubscriptionPageHandler {
            SubscriptionPage(channels: [ch2], isComplete: false)
        }
        await app.loadSidebarMetadata(force: true)
        #expect(watch1.isSubscribed)
        #expect(Set(app.subscribedChannels.map(\.id)) == ["UC-1", "UC-2"])

        // Complete page (isComplete == true) omitting UC-1 reconciles UC-1 as unsubscribed.
        await service.setSubscriptionPageHandler {
            SubscriptionPage(channels: [ch2], isComplete: true)
        }
        await app.loadSidebarMetadata(force: true)
        #expect(!watch1.isSubscribed)
        #expect(app.subscribedChannels.map(\.id) == ["UC-2"])
    }
}
