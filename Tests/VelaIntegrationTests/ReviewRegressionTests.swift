import AppKit
import Foundation
import JavaScriptCore
import Observation
import Testing
import WebKit
@testable import VelaCore
@testable import VelaPlayback
@testable import VelaState

@Suite("Code Review Regressions")
@MainActor
struct ReviewRegressionTests {
    private static func makeCaches() throws -> (root: URL, snapshots: SnapshotCache, thumbs: ThumbnailPipeline) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-regression-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let snapshots = SnapshotCache(directory: root.appendingPathComponent("snapshots", isDirectory: true))
        let thumbs = ThumbnailPipeline(
            diskDirectory: root.appendingPathComponent("thumbs", isDirectory: true),
            maxDiskBytes: 2 * 1024 * 1024
        )
        return (root, snapshots, thumbs)
    }

    @Test("Switching accounts clears search history, open route, playback, and isolates per-account caches")
    func accountSwitchResetsSessionAndIsolatesCache() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        await service.setAccountHandler { AccountInfo(displayName: "User A", isPremium: true) }
        await service.setPlaylistsHandler { [PlaylistSummary(id: "PL-A", title: "Private A")] }
        await service.setChannelsHandler { [ChannelSummary(id: "CH-A", title: "Channel A")] }

        let credsA = AuthCredentials(cookieHeader: "SAPISID=sapiA", sapisid: "sapiA")
        let credsB = AuthCredentials(cookieHeader: "SAPISID=sapiB", sapisid: "sapiB")
        let auth = MockAuthSession(credentials: credsA, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let player = MockPlaybackEngine()
        let appState = AppState(
            innerTube: service,
            playerEngine: player,
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        await appState.bootstrap()
        appState.expandSearch()
        appState.submitSearch(query: "secret query A")
        appState.openVideo(VideoItem(id: "vid-A", title: "Secret Video", channelName: "CH-A"))
        try await Task.sleep(for: .milliseconds(30))

        #expect(appState.searchHistory.queries == ["secret query A"])
        #expect(appState.submittedSearchQuery == "secret query A")
        #expect(appState.activeVideoTabID != nil)
        #expect(appState.openVideoTabs.map(\.video.id) == ["vid-A"])

        // Switch directly to Account B via onAuthenticated() without calling signOut().
        auth.credentials = credsB
        await service.setAccountHandler { AccountInfo(displayName: "User B", isPremium: false) }
        await service.setPlaylistsHandler { [PlaylistSummary(id: "PL-B", title: "Playlists B")] }
        await service.setChannelsHandler { [ChannelSummary(id: "CH-B", title: "Channel B")] }
        await appState.onAuthenticated()

        #expect(appState.searchHistory.queries.isEmpty)
        #expect(appState.searchText.isEmpty)
        #expect(appState.submittedSearchQuery == nil)
        #expect(appState.isSearchExpanded == false)
        #expect(appState.navigationPath.isEmpty)
        #expect(appState.openVideoTabs.isEmpty)
        #expect(appState.activeVideoTabID == nil)
        #expect(appState.activePlayerTabID == nil)
        #expect(player.stopCallCount >= 1)
        #expect(appState.accountInfo?.displayName == "User B")
        #expect(appState.accountInfo?.isPremium == false)
        #expect(appState.userPlaylists.map(\.id) == ["PL-B"])
        #expect(appState.subscribedChannels.map(\.id) == ["CH-B"])

        // Cold restart while signed out must never display Account A or Account B cached playlists or search history.
        let loggedOutAuth = MockAuthSession(
            credentials: AuthCredentials(cookieHeader: ""),
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )
        let coldLoggedOutState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: loggedOutAuth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )
        await coldLoggedOutState.bootstrap()
        #expect(coldLoggedOutState.userPlaylists.isEmpty)
        #expect(coldLoggedOutState.searchHistory.queries.isEmpty)
        #expect(coldLoggedOutState.watchLaterVideoIDs.isEmpty)
    }

    @Test("Late saveToWatchLater completion after signOut does not mutate state or recreate cache")
    func lateSaveToWatchLaterIgnoredAfterSignOut() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let gate = AsyncGate()
        await service.setEditWatchLaterHandler { _, _ in
            await gate.arriveAndWaitForRelease()
        }

        let creds = AuthCredentials(cookieHeader: "SAPISID=sapiWL", sapisid: "sapiWL")
        let auth = MockAuthSession(credentials: creds, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let appState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        let saveTask = Task {
            await appState.saveToWatchLater(videoId: "wl-late-1")
        }
        await gate.waitUntilArrived()

        await appState.signOut()
        await gate.release()
        await saveTask.value
        await Task.yield()

        #expect(appState.isVideoInWatchLater("wl-late-1") == false)
        let persisted = await snapshots.load(Set<String>.self, key: "watch_later_ids", namespace: creds.cacheNamespace)
        #expect(persisted == nil)
    }

    @Test("FeedStore.refresh cancels and discards in-flight loadMore page results")
    func refreshCancelsAndDiscardsStaleLoadMore() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let page2Gate = AsyncGate()

        await service.setHomeHandler { continuation in
            if continuation == "tok-page-2" {
                await page2Gate.arriveAndWaitForRelease()
                return FeedPage(
                    items: [VideoItem(id: "stale-page-2", title: "Stale Page 2", channelName: "Old")],
                    continuation: "stale-tok-3"
                )
            }
            return FeedPage(
                items: [VideoItem(id: "old-1", title: "Old 1", channelName: "Old")],
                continuation: "tok-page-2"
            )
        }

        let store = FeedStore(source: .home, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        await store.refresh(using: service)
        #expect(store.items.map(\.id) == ["old-1"])

        let loadMoreTask = Task {
            await store.loadMore(using: service)
        }
        await page2Gate.waitUntilArrived()

        // Switch home handler to fresh page 1 before refreshing while page 2 is still in flight.
        await service.setHomeHandler { continuation in
            if continuation == "tok-page-2" {
                await page2Gate.arriveAndWaitForRelease()
                return FeedPage(
                    items: [VideoItem(id: "stale-page-2", title: "Stale Page 2", channelName: "Old")],
                    continuation: "stale-tok-3"
                )
            }
            return FeedPage(
                items: [VideoItem(id: "fresh-1", title: "Fresh 1", channelName: "New")],
                continuation: "fresh-tok-2"
            )
        }

        await store.refresh(using: service)
        await page2Gate.release()
        await loadMoreTask.value
        await Task.yield()

        #expect(store.items.map(\.id) == ["fresh-1"])
        #expect(store.continuation == "fresh-tok-2")
        #expect(store.isLoadingMore == false)
    }

    @Test("WatchStore.reload refreshes visible comments and recovers cleanly when triggered mid-comment-load")
    func watchStoreReloadCommentsWhenVisibleAndMidLoad() async throws {
        let service = MockInnerTubeService()
        let initialCommentsGate = AsyncGate()

        await service.setWatchDetailsHandler { _ in
            WatchDetails(
                videoId: "vid-1",
                title: "Video 1",
                channelName: "Chan",
                commentsContinuation: "c-v1"
            )
        }
        await service.setCommentsHandler { token in
            if token == "c-v1" {
                await initialCommentsGate.arriveAndWaitForRelease()
                return CommentsPage(items: [
                    CommentItem(id: "old-c1", authorName: "Old", publishedText: "1h", contentText: "Stale comment")
                ])
            }
            return CommentsPage(items: [
                CommentItem(id: "new-c2", authorName: "New", publishedText: "1m", contentText: "Fresh comment")
            ])
        }

        let video = VideoItem(id: "vid-1", title: "Video 1", channelName: "Chan")
        let store = WatchStore(video: video)
        await store.loadDetails(using: service)

        // Start initial comments load and trigger reload WHILE it is still in flight.
        let firstCommentLoad = Task {
            await store.loadInitialCommentsIfNeeded(using: service)
        }
        await initialCommentsGate.waitUntilArrived()
        #expect(store.isLoadingComments == true)

        await service.setWatchDetailsHandler { _ in
            WatchDetails(
                videoId: "vid-1",
                title: "Video 1 Updated",
                channelName: "Chan",
                commentsContinuation: "c-v2"
            )
        }

        await store.reload(using: service)
        await initialCommentsGate.release()
        await firstCommentLoad.value
        await Task.yield()

        #expect(store.isLoadingComments == false)
        #expect(store.comments.map(\.id) == ["new-c2"])

        // Reload again while comments are already visible -> refreshes comments again automatically.
        await service.setCommentsHandler { _ in
            CommentsPage(items: [
                CommentItem(id: "third-c3", authorName: "Third", publishedText: "now", contentText: "Reloaded while visible")
            ])
        }
        await store.reload(using: service)

        #expect(store.comments.map(\.id) == ["third-c3"])
        #expect(store.isLoadingComments == false)
    }

    @Test("Metadata refresh preserves Watch Later IDs loaded from subsequent playlist pages")
    func watchLaterPageTwoPreservedAcrossMetadataRefresh() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        await service.setPlaylistFeedHandler { playlistId, continuation in
            guard playlistId == "WL" else { return FeedPage(items: []) }
            if continuation == "wl-p2" {
                return FeedPage(
                    items: [VideoItem(id: "wl-page2-vid", title: "Page 2 Video", channelName: "C")],
                    continuation: nil
                )
            }
            return FeedPage(
                items: [VideoItem(id: "wl-page1-vid", title: "Page 1 Video", channelName: "C")],
                continuation: "wl-p2"
            )
        }

        let auth = MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let appState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        let wlStore = appState.feedStore(for: .watchLater)
        await wlStore.refresh(using: service)
        await wlStore.loadMore(using: service)

        #expect(appState.isVideoInWatchLater("wl-page1-vid") == true)
        #expect(appState.isVideoInWatchLater("wl-page2-vid") == true)

        // Refreshing sidebar metadata fetches WL page 1 with continuation != nil; page 2 ID must stay tracked.
        await appState.loadSidebarMetadata()
        #expect(appState.isVideoInWatchLater("wl-page1-vid") == true)
        #expect(appState.isVideoInWatchLater("wl-page2-vid") == true)
    }

    @Test("Reading existing FeedStore twice triggers zero Observation notifications")
    func feedStoreRepeatedReadEmitsNoObservationChange() throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let appState = AppState(
            innerTube: MockInnerTubeService(),
            playerEngine: MockPlaybackEngine(),
            auth: MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs),
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        final class AtomicFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var flag = false
            func set() {
                lock.lock()
                flag = true
                lock.unlock()
            }
            var isSet: Bool {
                lock.lock()
                defer { lock.unlock() }
                return flag
            }
        }

        let firstHome = appState.feedStore(for: .home)
        let _ = appState.feedStore(for: .subscriptions)
        let didObserveMutation = AtomicFlag()

        let secondHome = withObservationTracking {
            appState.feedStore(for: .home)
        } onChange: {
            didObserveMutation.set()
        }

        #expect(secondHome === firstHome)
        #expect(didObserveMutation.isSet == false)
    }

    @Test("refreshPlaylists replaces stale playlist cover URL when server returns a new thumbnail")
    func refreshPlaylistsUpdatesThumbnailURLFromServer() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let oldURL = URL(string: "https://example.com/old.jpg")!
        let newURL = URL(string: "https://example.com/new.jpg")!
        let lazyFallbackURL = URL(string: "https://example.com/pl2-lazy.jpg")!

        await service.setPlaylistsHandler {
            [
                PlaylistSummary(id: "PL-1", title: "One", thumbnailURL: oldURL),
                PlaylistSummary(id: "PL-2", title: "Two", thumbnailURL: lazyFallbackURL)
            ]
        }

        let appState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs),
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        await appState.loadSidebarMetadata()
        #expect(appState.userPlaylists.map(\.thumbnailURL) == [oldURL, lazyFallbackURL])

        await service.setPlaylistsHandler {
            [
                PlaylistSummary(id: "PL-1", title: "One", thumbnailURL: newURL),
                PlaylistSummary(id: "PL-2", title: "Two", thumbnailURL: nil)
            ]
        }
        await appState.refreshPlaylists()

        #expect(appState.userPlaylists[0].thumbnailURL == newURL)
        #expect(appState.userPlaylists[1].thumbnailURL == lazyFallbackURL)
    }

    @Test("Home refresh started before or during signOut cookie deletion does not repopulate guest feed or disk cache")
    func signOutDiscardsFeedRefreshStartedDuringCookieDeletion() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let homeGate = AsyncGate()
        let cookieDeleteGate = AsyncGate()

        await service.setHomeHandler { _ in
            await homeGate.arriveAndWaitForRelease()
            return FeedPage(items: [VideoItem(id: "private-a-1", title: "Private A", channelName: "ChA")])
        }

        let credsA = AuthCredentials(cookieHeader: "SAPISID=sapiA", sapisid: "sapiA")
        let auth = MockAuthSession(credentials: credsA, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        auth.signOutBeforeClearHandler = {
            await cookieDeleteGate.arriveAndWaitForRelease()
        }

        let appState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        let preSignOutStore = appState.feedStore(for: .home)
        let preSignOutRefresh = Task {
            await preSignOutStore.refresh(using: service)
        }
        await homeGate.waitUntilArrived()

        let signOutTask = Task {
            await appState.signOut()
        }
        await cookieDeleteGate.waitUntilArrived()

        // While signOut is deleting cookies, also attempt a refresh on current guest home store.
        let duringSignOutRefresh = Task {
            await appState.feedStore(for: .home).refresh(using: service)
        }
        await Task.yield()

        await cookieDeleteGate.release()
        await signOutTask.value
        await homeGate.release()
        await preSignOutRefresh.value
        await duringSignOutRefresh.value
        await Task.yield()

        #expect(appState.feedStore(for: .home).items.isEmpty)
        #expect(preSignOutStore.items.isEmpty)
        let savedSnapshot = await snapshots.load(FeedPage.self, key: "feed_home", namespace: credsA.cacheNamespace)
        #expect(savedSnapshot == nil)
    }

    @Test("WatchView Watch Later action started in Account A does not mutate Account B cache on late completion")
    func watchStoreWatchLaterStartedInAccountADoesNotMutateAccountB() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let wlGate = AsyncGate()
        await service.setEditWatchLaterHandler { _, _ in
            await wlGate.arriveAndWaitForRelease()
        }

        let credsA = AuthCredentials(cookieHeader: "SAPISID=sapiA", sapisid: "sapiA")
        let credsB = AuthCredentials(cookieHeader: "SAPISID=sapiB", sapisid: "sapiB")
        let auth = MockAuthSession(credentials: credsA, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let appState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        let videoA = VideoItem(id: "vid-wl-late-a", title: "Video A", channelName: "ChA")
        let watchStoreA = appState.makeWatchStore(for: videoA)

        let toggleTask = Task {
            await watchStoreA.toggleWatchLater(using: service)
        }
        await wlGate.waitUntilArrived()

        // Switch to Account B before Account A's editWatchLater completes.
        auth.credentials = credsB
        await appState.onAuthenticated()

        await wlGate.release()
        await toggleTask.value
        await Task.yield()

        #expect(appState.isVideoInWatchLater("vid-wl-late-a") == false)
        let accountBCache = await snapshots.load(Set<String>.self, key: "watch_later_ids", namespace: credsB.cacheNamespace)
        #expect(accountBCache?.contains("vid-wl-late-a") != true)
    }

    @Test("Switching accounts or signing out resets personal sidebar playlist destination back to Home")
    func sessionChangeResetsSidebarPlaylistDestinationToHome() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let playlistA = PlaylistSummary(id: "PL-SECRET-A", title: "Secret List A")
        let playlistB = PlaylistSummary(id: "PL-SECRET-B", title: "Secret List B")

        let credsA = AuthCredentials(cookieHeader: "SAPISID=sapiA", sapisid: "sapiA")
        let credsB = AuthCredentials(cookieHeader: "SAPISID=sapiB", sapisid: "sapiB")
        let auth = MockAuthSession(credentials: credsA, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let appState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        appState.handleSidebarDestinationActivated(.playlist(playlistA))
        #expect(appState.selectedDestination == .playlist(playlistA))
        #expect(appState.currentScreenTitle == "Secret List A")

        auth.credentials = credsB
        await appState.onAuthenticated()

        #expect(appState.selectedDestination == .home)
        #expect(appState.currentScreenTitle == "Главная")
        let requestedPlaylistsAfterSwitch = await service.fetchedPlaylistFeedIDs
        #expect(!requestedPlaylistsAfterSwitch.contains("PL-SECRET-A"))

        appState.handleSidebarDestinationActivated(.playlist(playlistB))
        #expect(appState.currentScreenTitle == "Secret List B")

        await appState.signOut()
        #expect(appState.selectedDestination == .home)
        #expect(appState.currentScreenTitle == "Главная")
    }

    @Test("Home FeedStore created before bootstrap restores Account A offline snapshot after session restore")
    func homeFeedStoreCreatedBeforeBootstrapRestoresOfflineSnapshotAfterAuth() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let credsA = AuthCredentials(cookieHeader: "SAPISID=sapiA", sapisid: "sapiA")
        let cachedPage = FeedPage(
            items: [VideoItem(id: "offline-home-1", title: "Offline Home Video", channelName: "ChA")],
            continuation: "tok-offline"
        )
        await snapshots.save(cachedPage, key: "feed_home", namespace: credsA.cacheNamespace)

        let service = MockInnerTubeService()
        await service.setHomeHandler { _ in
            throw InnerTubeError.networkError("offline")
        }

        // Start signed out (just before bootstrap restores cookies) and pre-read Home FeedStore as HomeView does.
        let auth = MockAuthSession(credentials: AuthCredentials(cookieHeader: ""), snapshotCache: snapshots, thumbnailPipeline: thumbs)
        auth.restoreSessionHandler = {
            auth.credentials = credsA
        }

        let appState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        let preBootstrapStore = appState.feedStore(for: .home)
        #expect(preBootstrapStore.cacheNamespace == nil)

        await appState.bootstrap()

        let postBootstrapStore = appState.feedStore(for: .home)
        #expect(postBootstrapStore !== preBootstrapStore)
        #expect(postBootstrapStore.cacheNamespace == credsA.cacheNamespace)
        #expect(postBootstrapStore.items.map(\.id) == ["offline-home-1"])

        // When network returns, refresh updates the namespaced offline snapshot on disk.
        await service.setHomeHandler { _ in
            FeedPage(items: [VideoItem(id: "online-home-2", title: "Fresh Home", channelName: "ChA")])
        }
        await postBootstrapStore.refresh(using: service)
        #expect(postBootstrapStore.items.map(\.id) == ["online-home-2"])

        let updatedSnapshot = await snapshots.load(FeedPage.self, key: "feed_home", namespace: credsA.cacheNamespace)
        #expect(updatedSnapshot?.items.map(\.id) == ["online-home-2"])
    }

    @Test("Watch Later completions arriving between credential update and onAuthenticated do not write into Account B cache")
    func watchLaterDuringCredentialTransitionWindowDoesNotLeakToAccountB() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let watchGate = AsyncGate()
        let feedGate = AsyncGate()
        let service = MockInnerTubeService()
        await service.setEditWatchLaterHandler { videoId, _ in
            if videoId == "vid-wl-watch-gap" {
                await watchGate.arriveAndWaitForRelease()
            } else if videoId == "vid-wl-feed-gap" {
                await feedGate.arriveAndWaitForRelease()
            }
        }
        await service.setPlaylistFeedHandler { playlistId, _ in
            if playlistId == "WL" {
                return FeedPage(
                    items: [VideoItem(id: "vid-wl-b1", title: "Account B WL", channelName: "ChB")],
                    continuation: "wl-b-page-2"
                )
            }
            return FeedPage(items: [])
        }

        let credsA = AuthCredentials(cookieHeader: "SAPISID=sapiA", sapisid: "sapiA")
        let credsB = AuthCredentials(cookieHeader: "SAPISID=sapiB", sapisid: "sapiB")
        let auth = MockAuthSession(credentials: credsA, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let appState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        let watchStoreA = appState.makeWatchStore(for: VideoItem(id: "vid-wl-watch-gap", title: "A Watch", channelName: "ChA"))
        let watchTask = Task { await watchStoreA.toggleWatchLater(using: service) }
        let feedTask = Task { await appState.saveToWatchLater(videoId: "vid-wl-feed-gap") }

        await watchGate.waitUntilArrived()
        await feedGate.waitUntilArrived()

        // Reproduce login sheet updating credentials to Account B BEFORE onAuthenticated() advances sessionGeneration.
        auth.credentials = credsB

        await watchGate.release()
        await feedGate.release()
        await watchTask.value
        await feedTask.value
        await Task.yield()

        #expect(appState.isVideoInWatchLater("vid-wl-watch-gap") == false)
        #expect(appState.isVideoInWatchLater("vid-wl-feed-gap") == false)
        let premigrationCacheB = await snapshots.load(Set<String>.self, key: "watch_later_ids", namespace: credsB.cacheNamespace)
        #expect(premigrationCacheB == nil)

        // After onAuthenticated() loads Account B WL (page 1 with continuation), leaked Account A IDs must still be absent.
        await appState.onAuthenticated()
        #expect(appState.isVideoInWatchLater("vid-wl-b1") == true)
        #expect(appState.isVideoInWatchLater("vid-wl-watch-gap") == false)
        #expect(appState.isVideoInWatchLater("vid-wl-feed-gap") == false)
    }

    @Test("In-flight restoreSession completing during signOut cookie deletion cannot resurrect Account A credentials")
    func unfinishedRestoreSessionCannotUndoSignOut() async throws {
        @MainActor
        final class MockCookieStore: CookieStoreProviding {
            var cookies: [HTTPCookie]
            var onFirstAllCookies: (@MainActor () async -> Void)?
            var onDeleteCookie: (@MainActor () async -> Void)?
            private var allCookiesCalls = 0

            init(cookies: [HTTPCookie]) {
                self.cookies = cookies
            }

            func allCookies() async -> [HTTPCookie] {
                allCookiesCalls += 1
                let snapshot = cookies
                if allCookiesCalls == 1, let hook = onFirstAllCookies {
                    await hook()
                }
                return snapshot
            }

            func deleteCookie(_ cookie: HTTPCookie) async {
                if let hook = onDeleteCookie {
                    await hook()
                }
                cookies.removeAll { $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path }
            }
        }

        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let restoreGate = AsyncGate()
        let deleteGate = AsyncGate()
        let cookieA = try #require(HTTPCookie(properties: [
            .domain: ".youtube.com", .path: "/", .name: "SAPISID", .value: "sapiA", .secure: "TRUE"
        ]))
        let cookieStore = MockCookieStore(cookies: [cookieA])
        cookieStore.onFirstAllCookies = {
            await restoreGate.arriveAndWaitForRelease()
        }
        cookieStore.onDeleteCookie = {
            await deleteGate.arriveAndWaitForRelease()
        }

        let service = MockInnerTubeService()
        let manager = AuthSessionManager(
            innerTube: service,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs,
            cookieStore: cookieStore
        )

        let restoreTask = Task {
            await manager.restoreSession()
        }
        await restoreGate.waitUntilArrived()

        let signOutTask = Task {
            await manager.signOut()
        }
        await deleteGate.waitUntilArrived()

        // Release old restoreSession while signOut is mid-deletion.
        await restoreGate.release()
        await restoreTask.value

        #expect(manager.isAuthenticated == false)
        #expect(manager.credentials.sapisid == nil)
        #expect(manager.isCheckingSession == false)
        #expect(await service.lastUpdatedCredentials?.isAuthenticated == false)

        await deleteGate.release()
        await signOutTask.value

        #expect(manager.isAuthenticated == false)
        #expect(manager.credentials.sapisid == nil)
        #expect(manager.isCheckingSession == false)
        #expect(cookieStore.cookies.isEmpty)
        #expect(await service.lastUpdatedCredentials?.isAuthenticated == false)

        // Signing in afterwards as Account B still works cleanly.
        let cookieB = try #require(HTTPCookie(properties: [
            .domain: ".youtube.com", .path: "/", .name: "SAPISID", .value: "sapiB", .secure: "TRUE"
        ]))
        cookieStore.onDeleteCookie = nil
        cookieStore.cookies = [cookieB]
        await manager.restoreSession()

        #expect(manager.isAuthenticated == true)
        #expect(manager.credentials.sapisid == "sapiB")
        #expect(await service.lastUpdatedCredentials?.sapisid == "sapiB")
    }

    @Test("Refreshing Subscriptions after credential switch does not merge Account A Watch Later IDs into Account B")
    func subscriptionsRefreshAfterCredentialSwitchDoesNotMergePreviousAccountWatchLater() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        await service.setPlaylistFeedHandler { playlistId, _ in
            guard playlistId == "WL" else { return FeedPage(items: []) }
            return FeedPage(
                items: [VideoItem(id: "only-A", title: "Only Account A", channelName: "ChA")],
                continuation: nil
            )
        }

        let credsA = AuthCredentials(cookieHeader: "SID=subA; SAPISID=sapiSubA", sapisid: "sapiSubA")
        let credsB = AuthCredentials(cookieHeader: "SID=subB; SAPISID=sapiSubB", sapisid: "sapiSubB")
        let auth = MockAuthSession(credentials: credsA, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let appState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        await appState.loadSidebarMetadata()
        #expect(appState.watchLaterVideoIDs == ["only-A"])
        #expect(appState.isVideoInWatchLater("only-A") == true)

        appState.selectedDestination = .subscriptions

        // Reproduce the credential transition window: credentials switch to Account B before onAuthenticated() runs.
        auth.credentials = credsB
        #expect(appState.isVideoInWatchLater("only-A") == false)

        await service.setPlaylistFeedHandler { playlistId, _ in
            guard playlistId == "WL" else { return FeedPage(items: []) }
            return FeedPage(
                items: [VideoItem(id: "only-B", title: "Only Account B", channelName: "ChB")],
                continuation: "wl-b-page-2"
            )
        }

        await appState.refreshActiveFeed()

        #expect(appState.watchLaterVideoIDs == ["only-B"])
        #expect(appState.isVideoInWatchLater("only-B") == true)
        #expect(appState.isVideoInWatchLater("only-A") == false)
        let immediateCacheB = await snapshots.load(Set<String>.self, key: "watch_later_ids", namespace: credsB.cacheNamespace)
        #expect(immediateCacheB == ["only-B"])

        await appState.onAuthenticated()

        #expect(appState.watchLaterVideoIDs == ["only-B"])
        #expect(appState.isVideoInWatchLater("only-B") == true)
        #expect(appState.isVideoInWatchLater("only-A") == false)
        let finalCacheB = await snapshots.load(Set<String>.self, key: "watch_later_ids", namespace: credsB.cacheNamespace)
        #expect(finalCacheB == ["only-B"])
        let cacheA = await snapshots.load(Set<String>.self, key: "watch_later_ids", namespace: credsA.cacheNamespace)
        #expect(cacheA == ["only-A"])
    }

    @Test("Credential transition gap preserves Account B cached Watch Later pages while isolating WL feed, playlists, and search history")
    func credentialSwitchGapPreservesAccountBOwnCacheAndIsolatesCollections() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let credsA = AuthCredentials(cookieHeader: "SID=gapA; SAPISID=sapiGapA", sapisid: "sapiGapA")
        let credsB = AuthCredentials(cookieHeader: "SID=gapB; SAPISID=sapiGapB", sapisid: "sapiGapB")
        await snapshots.save(Set(["cached-b-p2"]), key: "watch_later_ids", namespace: credsB.cacheNamespace)

        let thumbA = URL(string: "https://i.ytimg.com/vi/thumbA/hqdefault.jpg")!
        let service = MockInnerTubeService()
        await service.setPlaylistFeedHandler { playlistId, _ in
            guard playlistId == "WL" else { return FeedPage(items: []) }
            return FeedPage(
                items: [VideoItem(id: "only-A", title: "Only A", channelName: "ChA")],
                continuation: nil
            )
        }
        await service.setPlaylistsHandler {
            [PlaylistSummary(id: "shared-pl", title: "Shared Playlist", thumbnailURL: thumbA)]
        }

        let auth = MockAuthSession(credentials: credsA, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let appState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        await appState.loadSidebarMetadata()
        appState.submitSearch(query: "secret-query-A")
        appState.clearSearch()
        try await Task.sleep(for: .milliseconds(30))
        #expect(appState.searchHistory.queries == ["secret-query-A"])
        #expect(appState.userPlaylists.first(where: { $0.id == "shared-pl" })?.thumbnailURL == thumbA)

        // Transition credentials to Account B before onAuthenticated().
        auth.credentials = credsB
        await service.setPlaylistFeedHandler { playlistId, _ in
            guard playlistId == "WL" else { return FeedPage(items: []) }
            return FeedPage(
                items: [VideoItem(id: "only-B", title: "Only B", channelName: "ChB")],
                continuation: "wl-b-page-2"
            )
        }
        await service.setPlaylistsHandler {
            [PlaylistSummary(id: "shared-pl", title: "Shared Playlist", thumbnailURL: nil)]
        }

        appState.selectedDestination = .subscriptions
        await appState.refreshActiveFeed()
        appState.submitSearch(query: "query-B")
        try await Task.sleep(for: .milliseconds(30))
        await appState.onAuthenticated()

        #expect(appState.watchLaterVideoIDs == ["only-B", "cached-b-p2"])
        #expect(appState.isVideoInWatchLater("only-A") == false)
        let persistedWLB = await snapshots.load(Set<String>.self, key: "watch_later_ids", namespace: credsB.cacheNamespace)
        #expect(persistedWLB == ["only-B", "cached-b-p2"])
        #expect(appState.userPlaylists.first(where: { $0.id == "shared-pl" })?.thumbnailURL == nil)
        #expect(appState.searchHistory.queries == ["query-B"])
        let persistedHistoryB = await snapshots.load(SearchHistory.self, key: "search_history", namespace: credsB.cacheNamespace)
        #expect(persistedHistoryB?.queries == ["query-B"])

        // Independently verify Watch Later FeedStore refresh in the transition gap before loadSidebarMetadata runs.
        let service2 = MockInnerTubeService()
        await service2.setPlaylistFeedHandler { playlistId, _ in
            guard playlistId == "WL" else { return FeedPage(items: []) }
            return FeedPage(items: [VideoItem(id: "feed-A", title: "Feed A", channelName: "ChA")])
        }
        let auth2 = MockAuthSession(credentials: credsA, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let appState2 = AppState(
            innerTube: service2,
            playerEngine: MockPlaybackEngine(),
            auth: auth2,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )
        await appState2.loadSidebarMetadata()
        #expect(appState2.isVideoInWatchLater("feed-A") == true)

        auth2.credentials = credsB
        await service2.setPlaylistFeedHandler { playlistId, _ in
            guard playlistId == "WL" else { return FeedPage(items: []) }
            return FeedPage(
                items: [VideoItem(id: "feed-B", title: "Feed B", channelName: "ChB")],
                continuation: "wl-b-feed-p2"
            )
        }
        appState2.selectedDestination = .watchLater
        await appState2.refreshActiveFeed()
        try await Task.sleep(for: .milliseconds(30))

        #expect(appState2.watchLaterVideoIDs == ["feed-B", "only-B", "cached-b-p2"])
        #expect(appState2.isVideoInWatchLater("feed-A") == false)
        let persistedWL2B = await snapshots.load(Set<String>.self, key: "watch_later_ids", namespace: credsB.cacheNamespace)
        #expect(persistedWL2B == ["feed-B", "only-B", "cached-b-p2"])
    }

    @Test("Cold launch bootstrap notifies Home observers when feedStore replaces pre-restore store and auto-refreshes Home")
    func coldLaunchBootstrapNotifiesHomeFeedStoreObserversAndAutoRefreshesHome() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        final class AtomicFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var flag = false
            func set() {
                lock.lock()
                flag = true
                lock.unlock()
            }
            var isSet: Bool {
                lock.lock()
                defer { lock.unlock() }
                return flag
            }
        }

        let credsA = AuthCredentials(cookieHeader: "SID=coldA; SAPISID=sapiColdA", sapisid: "sapiColdA")
        let service = MockInnerTubeService()
        await service.setHomeHandler { _ in
            FeedPage(items: [VideoItem(id: "launch-home-1", title: "Launch Video", channelName: "ChA")])
        }

        let auth = MockAuthSession(
            credentials: AuthCredentials(cookieHeader: ""),
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )
        let appState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        var midBootstrapStore: FeedStore?
        let didObserveStoreReplacement = AtomicFlag()
        auth.restoreSessionHandler = { [weak appState] in
            auth.credentials = credsA
            if let appState {
                midBootstrapStore = withObservationTracking {
                    appState.feedStore(for: .home)
                } onChange: {
                    didObserveStoreReplacement.set()
                }
            }
        }

        await appState.bootstrap()

        let activeHomeStore = appState.feedStore(for: .home)
        #expect(didObserveStoreReplacement.isSet == true)
        #expect(midBootstrapStore != nil)
        #expect(activeHomeStore !== midBootstrapStore)
        #expect(activeHomeStore.items.map(\.id) == ["launch-home-1"])
        #expect(await service.fetchedHomeCount == 1)
        #expect(appState.isBootstrapping == false)
    }

    @Test("WatchStore.toggleWatchLater during in-flight loadDetails is not reverted when loadDetails completes")
    func watchLaterToggleDuringInFlightLoadDetailsPreserved() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let detailsGate = AsyncGate()
        let service = MockInnerTubeService()
        await service.setWatchDetailsHandler { videoId in
            await detailsGate.arriveAndWaitForRelease()
            return WatchDetails(
                videoId: videoId,
                title: "Video 1",
                channelName: "Chan 1",
                isSavedToWatchLater: false
            )
        }

        let creds = AuthCredentials(cookieHeader: "SID=wlUser; SAPISID=sapiWL", sapisid: "sapiWL")
        let auth = MockAuthSession(credentials: creds, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let appState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        let video = VideoItem(id: "vid-race-wl", title: "Video 1", channelName: "Chan 1")
        let watchStore = appState.makeWatchStore(for: video)
        let loadTask = Task {
            await watchStore.loadDetails(using: service)
        }
        await detailsGate.waitUntilArrived()

        await watchStore.toggleWatchLater(using: service)
        #expect(watchStore.isSavedToWatchLater == true)
        #expect(appState.isVideoInWatchLater("vid-race-wl") == true)

        await detailsGate.release()
        await loadTask.value

        #expect(watchStore.isSavedToWatchLater == true)
        #expect(appState.isVideoInWatchLater("vid-race-wl") == true)
    }

    @Test("Picture-in-Picture preserves playback across navigation, restores watch route, and closes cleanly")
    func pictureInPictureNavigationAndSessionLifecycle() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let credsA = AuthCredentials(cookieHeader: "SID=pipA; SAPISID=sapiPipA", sapisid: "sapiPipA")
        let credsB = AuthCredentials(cookieHeader: "SID=pipB; SAPISID=sapiPipB", sapisid: "sapiPipB")
        let auth = MockAuthSession(credentials: credsA, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let player = MockPlaybackEngine()
        let service = MockInnerTubeService()
        let appState = AppState(
            innerTube: service,
            playerEngine: player,
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        let video1 = VideoItem(id: "pip-v1", title: "PiP Video 1", channelName: "Ch1")
        appState.openVideo(video1)

        appState.togglePictureInPicture()
        #expect(player.isPictureInPictureActive == true)
        #expect(player.enterPictureInPictureCallCount == 1)

        // Browsing back while PiP is active must keep playback and the live tab alive.
        appState.navigateBack()
        #expect(appState.activeVideoTabID == nil)
        #expect(appState.activePlayerTabID != nil)
        #expect(player.isPictureInPictureActive == true)
        #expect(player.stopCallCount == 0)
        #expect(player.state == .playing)

        // Restoring PiP brings the video tab back into focus and exits PiP cleanly.
        appState.restoreFromPictureInPicture()
        #expect(player.isPictureInPictureActive == false)
        #expect(player.exitPictureInPictureCallCount == 1)
        #expect(appState.activeVideoTab?.video.id == video1.id)

        // Closing PiP while its video tab IS focused pauses and exits PiP without tearing down state.
        appState.togglePictureInPicture()
        #expect(player.isPictureInPictureActive == true)
        appState.handlePictureInPictureClosed()
        #expect(player.isPictureInPictureActive == false)
        #expect(player.state == .paused)
        #expect(appState.activePlayerTabID != nil)

        // Closing PiP while on Browse stops playback while keeping the tab and its saved position.
        player.play()
        player.seek(to: 75)
        appState.togglePictureInPicture()
        appState.navigateBack()
        appState.handlePictureInPictureClosed()
        #expect(player.isPictureInPictureActive == false)
        #expect(player.state == .idle)
        #expect(player.stopCallCount == 1)
        #expect(appState.activePlayerTabID == nil)
        #expect(appState.openVideoTabs.first?.session.currentTime == 75)

        // Opening another video while PiP is active exits PiP before switching.
        let video2 = VideoItem(id: "pip-v2", title: "PiP Video 2", channelName: "Ch2")
        appState.openVideo(video1)
        appState.togglePictureInPicture()
        appState.openVideo(video2)
        #expect(player.isPictureInPictureActive == false)
        #expect(appState.activePlayerTab?.video.id == video2.id)

        // Account switch and sign-out always exit PiP, clear tabs, and stop playback.
        appState.togglePictureInPicture()
        auth.credentials = credsB
        await appState.onAuthenticated()
        #expect(player.isPictureInPictureActive == false)
        #expect(player.state == .idle)
        #expect(appState.openVideoTabs.isEmpty)

        appState.openVideo(video2)
        appState.togglePictureInPicture()
        await appState.signOut()
        #expect(player.isPictureInPictureActive == false)
        #expect(player.state == .idle)
        #expect(appState.openVideoTabs.isEmpty)
    }

    @Test("PlayerWKWebView forwards scrollWheel events to enclosing NSScrollView inline and enables first-mouse in PiP")
    func playerWebViewForwardsScrollEventsInlineAndEnablesFirstMouseInPiP() throws {
        @MainActor
        final class SpyScrollView: NSScrollView {
            private(set) var forwardedScrollCount = 0

            override func scrollWheel(with event: NSEvent) {
                forwardedScrollCount += 1
            }
        }

        let scrollView = SpyScrollView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        let container = PlayerContainerNSView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        let webView = PlayerWKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 360), configuration: WKWebViewConfiguration())
        scrollView.documentView = container
        container.addSubview(webView)

        #expect(webView.findEnclosingScrollView() === scrollView)
        #expect(webView.isInPictureInPicture == false)

        let cgScroll = try #require(
            CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -12, wheel2: 0, wheel3: 0)
        )
        let scrollEvent = try #require(NSEvent(cgEvent: cgScroll))

        webView.scrollWheel(with: scrollEvent)
        #expect(scrollView.forwardedScrollCount == 1)

        webView.isInPictureInPicture = true
        #expect(webView.acceptsFirstMouse(for: nil) == true)

        webView.scrollWheel(with: scrollEvent)
        #expect(scrollView.forwardedScrollCount == 1)
    }

    @Test("PiP drag swallows mouse events so video does not pause, while short clicks replay and controls/edges pass through")
    func pipDragSwallowsMouseEventsWithoutPausingAndReplaysShortClicks() throws {
        let _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 480, height: 270),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        try #require(window.windowNumber > 0)
        let container = PlayerContainerNSView(frame: NSRect(x: 0, y: 0, width: 480, height: 270))
        let webView = PlayerWKWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 270), configuration: WKWebViewConfiguration())
        window.contentView = container
        container.attach(webView: webView)
        container.layoutSubtreeIfNeeded()
        webView.isInPictureInPicture = true

        var draggedDownEvents: [NSEvent] = []
        var replayedClicks: [(down: NSEvent, up: NSEvent)] = []
        webView.onPerformWindowDrag = { _, downEvent in
            draggedDownEvents.append(downEvent)
        }
        webView.onReplayClickEvents = { _, downEvent, upEvent in
            replayedClicks.append((downEvent, upEvent))
        }

        func makeMouseEvent(
            _ type: NSEvent.EventType,
            point: NSPoint,
            timestamp: TimeInterval,
            eventNumber: Int,
            clickCount: Int = 1
        ) throws -> NSEvent {
            try #require(
                NSEvent.mouseEvent(
                    with: type,
                    location: point,
                    modifierFlags: [],
                    timestamp: timestamp,
                    windowNumber: window.windowNumber,
                    context: nil,
                    eventNumber: eventNumber,
                    clickCount: clickCount,
                    pressure: type == .leftMouseUp ? 0 : 1
                )
            )
        }

        // 1. Drag gesture inside PiP video area must swallow down/drag/up and invoke window drag.
        let dragDown = try makeMouseEvent(.leftMouseDown, point: NSPoint(x: 240, y: 150), timestamp: 10.0, eventNumber: 1)
        let smallDrag = try makeMouseEvent(.leftMouseDragged, point: NSPoint(x: 241, y: 150), timestamp: 10.02, eventNumber: 1)
        let thresholdDrag = try makeMouseEvent(.leftMouseDragged, point: NSPoint(x: 246, y: 150), timestamp: 10.05, eventNumber: 1)
        let dragUp = try makeMouseEvent(.leftMouseUp, point: NSPoint(x: 246, y: 150), timestamp: 10.20, eventNumber: 1)

        #expect(webView.handleLocalEvent(dragDown) == nil)
        #expect(webView.handleLocalEvent(smallDrag) == nil)
        #expect(draggedDownEvents.isEmpty)
        #expect(webView.handleLocalEvent(thresholdDrag) == nil)
        try #require(draggedDownEvents.count == 1)
        let firstDragged = try #require(draggedDownEvents.first)
        #expect(firstDragged === dragDown)
        #expect(webView.handleLocalEvent(dragUp) == nil)
        #expect(replayedClicks.isEmpty)

        // 2. Short tap inside PiP video area must defer down/up and replay the click on mouseUp.
        let tapDown = try makeMouseEvent(.leftMouseDown, point: NSPoint(x: 240, y: 150), timestamp: 20.0, eventNumber: 2)
        let tapUp = try makeMouseEvent(.leftMouseUp, point: NSPoint(x: 240, y: 150), timestamp: 20.12, eventNumber: 2)

        #expect(webView.handleLocalEvent(tapDown) == nil)
        #expect(replayedClicks.isEmpty)
        #expect(webView.handleLocalEvent(tapUp) == nil)
        try #require(draggedDownEvents.count == 1)
        try #require(replayedClicks.count == 1)
        let firstReplay = try #require(replayedClicks.first)
        #expect(firstReplay.down === tapDown)
        #expect(firstReplay.up === tapUp)

        // 3. Long press without dragging does not drag and does not toggle playback on release.
        let holdDown = try makeMouseEvent(.leftMouseDown, point: NSPoint(x: 240, y: 150), timestamp: 30.0, eventNumber: 3)
        let holdUp = try makeMouseEvent(.leftMouseUp, point: NSPoint(x: 240, y: 150), timestamp: 30.6, eventNumber: 3)
        #expect(webView.handleLocalEvent(holdDown) == nil)
        #expect(webView.handleLocalEvent(holdUp) == nil)
        #expect(draggedDownEvents.count == 1)
        #expect(replayedClicks.count == 1)

        // 4. Bottom controls (bottomY <= 54) and left/right resize margins (<= 10) pass through directly.
        let bottomControlDown = try makeMouseEvent(.leftMouseDown, point: NSPoint(x: 240, y: 24), timestamp: 40.0, eventNumber: 4)
        let leftEdgeDown = try makeMouseEvent(.leftMouseDown, point: NSPoint(x: 4, y: 150), timestamp: 41.0, eventNumber: 5)
        let rightEdgeDown = try makeMouseEvent(.leftMouseDown, point: NSPoint(x: 476, y: 150), timestamp: 42.0, eventNumber: 6)
        #expect(webView.handleLocalEvent(bottomControlDown) === bottomControlDown)
        #expect(webView.handleLocalEvent(leftEdgeDown) === leftEdgeDown)
        #expect(webView.handleLocalEvent(rightEdgeDown) === rightEdgeDown)

        // 5. Non-PiP inline mode passes mouseDown straight through.
        webView.isInPictureInPicture = false
        let inlineDown = try makeMouseEvent(.leftMouseDown, point: NSPoint(x: 240, y: 150), timestamp: 50.0, eventNumber: 7)
        #expect(webView.handleLocalEvent(inlineDown) === inlineDown)
    }

    @Test("Sidebar playlists start collapsed, reset on session change, and compact rail exposes only primary screens")
    func sidebarPlaylistsCollapsedByDefaultAndCompactRailDestinations() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let credsA = AuthCredentials(cookieHeader: "SID=sbA; SAPISID=sapiSbA", sapisid: "sapiSbA")
        let credsB = AuthCredentials(cookieHeader: "SID=sbB; SAPISID=sapiSbB", sapisid: "sapiSbB")
        let auth = MockAuthSession(credentials: credsA, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let appState = AppState(
            innerTube: MockInnerTubeService(),
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        #expect(appState.isSidebarPlaylistsExpanded == false)

        appState.isSidebarPlaylistsExpanded = true
        auth.credentials = credsB
        await appState.onAuthenticated()
        #expect(appState.isSidebarPlaylistsExpanded == false)

        appState.isSidebarPlaylistsExpanded = true
        await appState.signOut()
        #expect(appState.isSidebarPlaylistsExpanded == false)

        let compact = SidebarDestination.compactSidebarDestinations
        #expect(compact == [.home, .subscriptions, .history, .liked, .watchLater, .playlists])
        for destination in compact {
            if case .playlist = destination {
                Issue.record("Compact sidebar rail must not include individual playlists")
            }
        }

        appState.openVideo(VideoItem(id: "sb-v1", title: "Test", channelName: "Ch"))
        #expect(appState.activeVideoTabID != nil)

        appState.handleSidebarDestinationActivated(.playlists)
        #expect(appState.selectedDestination == .playlists)
        #expect(appState.activeVideoTabID == nil)
        #expect(appState.navigationPath.isEmpty)

        appState.handleSidebarDestinationActivated(.subscriptions)
        #expect(appState.selectedDestination == .subscriptions)
    }

    @Test("C1: In-flight sidebar Watch Later response does not clobber confirmed saveToWatchLater mutation")
    func staleSidebarWatchLaterResponseDoesNotOverwriteConfirmedSave() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let creds = AuthCredentials(cookieHeader: "SID=c1; SAPISID=sapiC1", sapisid: "sapiC1")
        let wlFetchGate = AsyncGate()
        let service = MockInnerTubeService()
        await service.setPlaylistFeedHandler { playlistId, _ in
            guard playlistId == "WL" else { return FeedPage(items: []) }
            await wlFetchGate.arriveAndWaitForRelease()
            return FeedPage(
                items: [VideoItem(id: "wl-existing", title: "Existing WL", channelName: "Ch")],
                continuation: nil
            )
        }

        let auth = MockAuthSession(credentials: creds, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let appState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        let sidebarTask = Task {
            await appState.loadSidebarMetadata()
        }
        await wlFetchGate.waitUntilArrived()

        // Confirm adding a new Watch Later video while the sidebar WL fetch is still in flight.
        await appState.saveToWatchLater(videoId: "wl-confirmed")
        #expect(appState.isVideoInWatchLater("wl-confirmed") == true)

        // Stale sidebar response completes without "wl-confirmed".
        await wlFetchGate.release()
        await sidebarTask.value

        #expect(appState.isVideoInWatchLater("wl-confirmed") == true)
        #expect(appState.isVideoInWatchLater("wl-existing") == true)
        let persisted = await snapshots.load(Set<String>.self, key: "watch_later_ids", namespace: creds.cacheNamespace)
        #expect(persisted == Set(["wl-existing", "wl-confirmed"]))
    }

    @Test("C2: loadDetails finishing while toggleWatchLater edit is in flight does not revert button state")
    func loadDetailsDuringInFlightWatchLaterToggleDoesNotRevertButtonState() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let detailsGate = AsyncGate()
        let editGate = AsyncGate()
        let service = MockInnerTubeService()
        await service.setWatchDetailsHandler { videoId in
            await detailsGate.arriveAndWaitForRelease()
            return WatchDetails(
                videoId: videoId,
                title: "Video C2",
                channelName: "Chan C2",
                isSavedToWatchLater: false
            )
        }
        await service.setEditWatchLaterHandler { _, _ in
            await editGate.arriveAndWaitForRelease()
        }

        let creds = AuthCredentials(cookieHeader: "SID=c2; SAPISID=sapiC2", sapisid: "sapiC2")
        let auth = MockAuthSession(credentials: creds, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let appState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        let video = VideoItem(id: "vid-c2", title: "Video C2", channelName: "Chan C2")
        let watchStore = appState.makeWatchStore(for: video)

        let detailsTask = Task {
            await watchStore.loadDetails(using: service)
        }
        await detailsGate.waitUntilArrived()

        let toggleTask = Task {
            await watchStore.toggleWatchLater(using: service)
        }
        await editGate.waitUntilArrived()
        #expect(watchStore.isSavedToWatchLater == true)

        // Details arrive from server with stale isSavedToWatchLater=false while edit is still in flight.
        await detailsGate.release()
        await detailsTask.value
        #expect(watchStore.isSavedToWatchLater == true)

        await editGate.release()
        await toggleTask.value
        #expect(watchStore.isSavedToWatchLater == true)
        #expect(appState.isVideoInWatchLater("vid-c2") == true)
    }

    @Test("C4: Submitting first search right after returning to an account preserves its previously saved history")
    func searchHistoryOnAccountReturnMergesWithSavedHistory() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let credsA = AuthCredentials(cookieHeader: "SID=histA; SAPISID=sapiHistA", sapisid: "sapiHistA")
        let credsB = AuthCredentials(cookieHeader: "SID=histB; SAPISID=sapiHistB", sapisid: "sapiHistB")
        await snapshots.save(SearchHistory(queries: ["alpha", "beta"]), key: "search_history", namespace: credsA.cacheNamespace)

        let service = MockInnerTubeService()
        let auth = MockAuthSession(credentials: credsB, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let appState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        await appState.onAuthenticated()
        #expect(appState.searchHistory.queries.isEmpty)

        // Return to Account A and submit a search with ZERO delay before onAuthenticated() runs.
        auth.credentials = credsA
        appState.submitSearch(query: "gamma")
        await appState.onAuthenticated()

        #expect(appState.searchHistory.queries == ["gamma", "alpha", "beta"])
        let persisted = await snapshots.load(SearchHistory.self, key: "search_history", namespace: credsA.cacheNamespace)
        #expect(persisted?.queries == ["gamma", "alpha", "beta"])
    }

    @Test("Clearing search history, running a new search, and bootstrapping again in the same session preserves the new query")
    func clearSearchHistoryFollowedByNewSearchSurvivesBootstrap() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let creds = AuthCredentials(cookieHeader: "SID=clr; SAPISID=sapiClr", sapisid: "sapiClr")
        await snapshots.save(SearchHistory(queries: ["old-1", "old-2"]), key: "search_history", namespace: creds.cacheNamespace)

        let service = MockInnerTubeService()
        let auth = MockAuthSession(credentials: creds, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let appState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        await appState.bootstrap()
        #expect(appState.searchHistory.queries == ["old-1", "old-2"])

        appState.clearSearchHistory()
        #expect(appState.searchHistory.queries.isEmpty)

        appState.submitSearch(query: "after-clear")
        try await Task.sleep(for: .milliseconds(50))

        #expect(appState.searchHistory.queries == ["after-clear"])
        let savedBeforeBootstrap = await snapshots.load(SearchHistory.self, key: "search_history", namespace: creds.cacheNamespace)
        #expect(savedBeforeBootstrap?.queries == ["after-clear"])

        // Re-running bootstrap() in the same session must NOT wipe the query added after clearSearchHistory().
        await appState.bootstrap()
        #expect(appState.searchHistory.queries == ["after-clear"])
        let savedAfterBootstrap = await snapshots.load(SearchHistory.self, key: "search_history", namespace: creds.cacheNamespace)
        #expect(savedAfterBootstrap?.queries == ["after-clear"])
    }

    @Test("WatchStore preserves confirmed Watch Later saved state when a subsequent removal fails")
    func failedWatchLaterRemovalPreservesConfirmedAddedState() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        enum RemovalFailure: Error { case networkOffline }

        let service = MockInnerTubeService()
        await service.setWatchDetailsHandler { videoId in
            WatchDetails(
                videoId: videoId,
                title: "Video WL Fail",
                channelName: "Chan",
                isSavedToWatchLater: false
            )
        }

        let creds = AuthCredentials(cookieHeader: "SID=wlfail; SAPISID=sapiWlFail", sapisid: "sapiWlFail")
        let auth = MockAuthSession(credentials: creds, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let appState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        let video = VideoItem(id: "vid-wl-rm-fail", title: "Video WL Fail", channelName: "Chan")
        let watchStore = appState.makeWatchStore(for: video)
        await watchStore.loadDetails(using: service)
        #expect(watchStore.isSavedToWatchLater == false)

        // Add succeeds -> button and AppState reflect saved == true.
        await watchStore.toggleWatchLater(using: service)
        #expect(watchStore.isSavedToWatchLater == true)
        #expect(appState.isVideoInWatchLater("vid-wl-rm-fail") == true)

        // Subsequent removal fails -> video remains in Watch Later, so button must stay saved == true (not revert to stale details false).
        await service.setEditWatchLaterHandler { _, _ in
            throw RemovalFailure.networkOffline
        }
        await watchStore.toggleWatchLater(using: service)
        #expect(watchStore.isSavedToWatchLater == true)
        #expect(appState.isVideoInWatchLater("vid-wl-rm-fail") == true)
    }

    @Test("C5: AuthSessionManager.signOut deletes only YouTube/Google auth domains and preserves third-party cookies")
    func signOutDeletesOnlyAuthSessionDomains() async throws {
        @MainActor
        final class FakeCookieStore: CookieStoreProviding {
            var stored: [HTTPCookie]
            private(set) var deletedDomains: [String] = []

            init(stored: [HTTPCookie]) {
                self.stored = stored
            }

            func allCookies() async -> [HTTPCookie] {
                stored
            }

            func deleteCookie(_ cookie: HTTPCookie) async {
                deletedDomains.append(cookie.domain)
                stored.removeAll { $0 === cookie }
            }
        }

        func makeCookie(domain: String) throws -> HTTPCookie {
            enum CookieInitError: Error { case invalid }
            guard let cookie = HTTPCookie(properties: [
                .domain: domain,
                .path: "/",
                .name: "SID",
                .value: "val-\(domain)",
                .secure: "TRUE"
            ]) else {
                throw CookieInitError.invalid
            }
            return cookie
        }

        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = FakeCookieStore(stored: [
            try makeCookie(domain: ".youtube.com"),
            try makeCookie(domain: "accounts.google.com"),
            try makeCookie(domain: "youtu.be"),
            try makeCookie(domain: "evil-youtube.com"),
            try makeCookie(domain: "notgoogle.com"),
            try makeCookie(domain: "google.com.evil.test"),
            try makeCookie(domain: "myyoutu.be")
        ])

        let manager = AuthSessionManager(
            innerTube: MockInnerTubeService(),
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs,
            cookieStore: store
        )

        await manager.signOut()

        #expect(Set(store.deletedDomains) == Set([".youtube.com", "accounts.google.com", "youtu.be"]))
        #expect(Set(store.stored.map(\.domain)) == Set([
            "evil-youtube.com",
            "notgoogle.com",
            "google.com.evil.test",
            "myyoutu.be"
        ]))
    }

    @Test("C6: Cold launch shows cached Home snapshot immediately before bootstrapClientContext finishes")
    func coldLaunchShowsCachedHomeBeforeNetworkBootstrap() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let creds = AuthCredentials(cookieHeader: "SID=c6; SAPISID=sapiC6", sapisid: "sapiC6")
        let cachedPage = FeedPage(
            items: [VideoItem(id: "offline-home-1", title: "Cached Offline Video", channelName: "OfflineCh")],
            continuation: "cached-cont-1"
        )
        await snapshots.save(cachedPage, key: "feed_home", namespace: creds.cacheNamespace)

        let bootstrapGate = AsyncGate()
        let service = MockInnerTubeService()
        await service.setBootstrapContextHandler {
            await bootstrapGate.arriveAndWaitForRelease()
        }
        await service.setHomeHandler { _ in
            throw URLError(.notConnectedToInternet)
        }

        let auth = MockAuthSession(credentials: creds, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let appState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        let bootstrapTask = Task {
            await appState.bootstrap()
        }
        await bootstrapGate.waitUntilArrived()

        // Even while bootstrapClientContext() is still blocked on offline network, the Home snapshot is already visible.
        #expect(appState.feedStore(for: .home).items.map(\.id) == ["offline-home-1"])

        await bootstrapGate.release()
        await bootstrapTask.value
        #expect(appState.feedStore(for: .home).items.map(\.id) == ["offline-home-1"])
    }

    @Test("AuthSessionManager.syncSessionCookies refreshes same-account cookies without resetting UI and detects account change")
    func syncSessionCookiesPreservesUIForSameAccountAndDetectsAccountSwitch() async throws {
        @MainActor
        final class MutableCookieStore: CookieStoreProviding {
            var stored: [HTTPCookie]
            init(stored: [HTTPCookie]) { self.stored = stored }
            func allCookies() async -> [HTTPCookie] { stored }
            func deleteCookie(_ cookie: HTTPCookie) async { stored.removeAll { $0 === cookie } }
        }

        enum YouTubeCookieError: Error { case invalid }
        func makeYouTubeCookie(name: String, value: String) throws -> HTTPCookie {
            guard let cookie = HTTPCookie(properties: [
                .domain: ".youtube.com",
                .path: "/",
                .name: name,
                .value: value,
                .secure: "TRUE"
            ]) else {
                throw YouTubeCookieError.invalid
            }
            return cookie
        }

        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let cookieStore = MutableCookieStore(stored: [
            try makeYouTubeCookie(name: "SAPISID", value: "sapi-acct-1"),
            try makeYouTubeCookie(name: "__Secure-1PSIDTS", value: "ts-initial"),
            try makeYouTubeCookie(name: "SIDCC", value: "cc-initial")
        ])

        let auth = AuthSessionManager(
            innerTube: service,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs,
            cookieStore: cookieStore
        )

        let appState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )
        await appState.bootstrap()

        appState.openVideo(VideoItem(id: "vid-active", title: "Active", channelName: "Chan"))
        appState.submitSearch(query: "keep my ui")
        let initialGeneration = appState.sessionGeneration

        // Rotate short-lived cookies for the SAME account.
        cookieStore.stored = [
            try makeYouTubeCookie(name: "SAPISID", value: "sapi-acct-1"),
            try makeYouTubeCookie(name: "__Secure-1PSIDTS", value: "ts-rotated"),
            try makeYouTubeCookie(name: "SIDCC", value: "cc-rotated")
        ]

        let sameAccountResult = await auth.syncSessionCookies()
        #expect(sameAccountResult == .cookiesRefreshed)
        #expect(appState.sessionGeneration == initialGeneration)
        #expect(appState.submittedSearchQuery == "keep my ui")
        let updatedHeader = await service.lastUpdatedCredentials?.cookieHeader(
            for: URL(string: "https://www.youtube.com/youtubei/v1/browse")!
        )
        #expect(updatedHeader?.contains("__Secure-1PSIDTS=ts-rotated") == true)
        #expect(updatedHeader?.contains("SIDCC=cc-rotated") == true)

        // Repeated sync with unchanged cookies reports .unchanged.
        let unchangedResult = await auth.syncSessionCookies()
        #expect(unchangedResult == .unchanged)

        // Switching SAPISID in cookie store reports .accountChanged and AppState resets cleanly.
        cookieStore.stored = [
            try makeYouTubeCookie(name: "SAPISID", value: "sapi-acct-2"),
            try makeYouTubeCookie(name: "__Secure-1PSIDTS", value: "ts-acct-2")
        ]
        await appState.syncSessionCookiesIfNeeded()
        #expect(appState.sessionGeneration > initialGeneration)
        #expect(appState.submittedSearchQuery == nil)
        #expect(auth.credentials.sapisid == "sapi-acct-2")
    }

    @Test("FeedStore.refresh(force: true) unsticks hung refresh and failure on populated store sets refreshErrorMessage")
    func feedStoreForceRefreshUnsticksAndPreservesItemsOnError() async throws {
        enum RefreshErr: Error, LocalizedError {
            case failed
            var errorDescription: String? { "Ошибка обновления" }
        }

        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let hungGate = AsyncGate()

        let store = FeedStore(source: .home, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        await service.setHomeHandler { _ in
            FeedPage(items: [VideoItem(id: "initial-1", title: "Initial", channelName: "Chan")])
        }
        await store.refresh(using: service)
        #expect(store.items.map(\.id) == ["initial-1"])
        #expect(store.isStale(maxAge: 60) == false)

        store.markStale()
        #expect(store.isStale(maxAge: 60) == true)

        // Failure while populated sets refreshErrorMessage without wiping items.
        await service.setHomeHandler { _ in throw RefreshErr.failed }
        await store.refresh(using: service)
        #expect(store.items.map(\.id) == ["initial-1"])
        #expect(store.errorMessage == nil)
        #expect(store.refreshErrorMessage == "Ошибка обновления")
        store.dismissRefreshError()
        #expect(store.refreshErrorMessage == nil)

        // Start a hung refresh, verify non-forced refresh is ignored, then force: true recovers immediately.
        await service.setHomeHandler { _ in
            await hungGate.arriveAndWaitForRelease()
            return FeedPage(items: [VideoItem(id: "stale-hung", title: "Hung", channelName: "Chan")])
        }
        let hungTask = Task { await store.refresh(using: service) }
        await hungGate.waitUntilArrived()
        #expect(store.isLoading == true)

        await store.refresh(using: service, force: false)
        #expect(await service.fetchedHomeCount == 3)

        await service.setHomeHandler { _ in
            FeedPage(items: [VideoItem(id: "fresh-2", title: "Fresh", channelName: "Chan")])
        }
        await store.refresh(using: service, force: true)
        #expect(store.items.map(\.id) == ["fresh-2"])
        #expect(store.isLoading == false)

        await hungGate.release()
        await hungTask.value
        #expect(store.items.map(\.id) == ["fresh-2"])
    }

    @Test("AppState.refreshActiveFeed and handleSystemWakeOrNetworkRecovery reset session, sync cookies, and unstick hung feed")
    func appStateRecoveryUnsticksHungFeedAndResetsSession() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let creds = AuthCredentials(cookieHeader: "SAPISID=sapi-rec", sapisid: "sapi-rec")
        let service = MockInnerTubeService()
        let hungGate = AsyncGate()

        let auth = MockAuthSession(credentials: creds, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        var syncCount = 0
        auth.syncSessionCookiesHandler = {
            syncCount += 1
            return .cookiesRefreshed
        }

        let appState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )
        let store = appState.feedStore(for: .home)

        await service.setHomeHandler { _ in
            await hungGate.arriveAndWaitForRelease()
            return FeedPage(items: [VideoItem(id: "hung-item", title: "Hung", channelName: "Chan")])
        }

        let hungTask = Task { await store.refresh(using: service) }
        await hungGate.waitUntilArrived()
        #expect(appState.isActiveFeedRefreshing == true)

        // Manual refreshActiveFeed syncs cookies, refreshes client context if stale, and recovers hung feed.
        await service.setHomeHandler { _ in
            FeedPage(items: [VideoItem(id: "recovered-1", title: "Recovered 1", channelName: "Chan")])
        }
        await appState.refreshActiveFeed()
        #expect(store.items.map(\.id) == ["recovered-1"])
        #expect(syncCount >= 1)
        #expect(await service.bootstrapIfStaleCount >= 1)

        await hungGate.release()
        await hungTask.value

        // Mark stale and trigger wake recovery -> resets network session, syncs cookies, and refreshes active feed.
        store.markStale()
        await service.setHomeHandler { _ in
            FeedPage(items: [VideoItem(id: "wake-2", title: "After Wake", channelName: "Chan")])
        }
        await appState.handleSystemWakeOrNetworkRecovery()
        #expect(await service.resetNetworkSessionCount == 1)
        #expect(store.items.map(\.id) == ["wake-2"])
    }

    @Test("Tiny PiP panel allows 128x72 sizing, toggles compact hover controls, and scales drag/edge hit zones")
    func tinyPictureInPictureWindowControlsAndHitZones() throws {
        let _ = NSApplication.shared

        #expect(PictureInPictureWindowController.minimumPanelSize == NSSize(width: 128, height: 72))

        let controller = PictureInPictureWindowController()
        let hostedWebView = WKWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 270), configuration: WKWebViewConfiguration())
        controller.show(webView: hostedWebView, title: "Mini PiP")
        defer { controller.hide() }

        let panel = try #require(controller.activePanel)
        #expect(panel.minSize == NSSize(width: 128, height: 72))
        panel.contentView?.layoutSubtreeIfNeeded()
        #expect(controller.isCompactHoverBarActive == false)

        panel.setContentSize(PictureInPictureWindowController.minimumPanelSize)
        panel.contentView?.layoutSubtreeIfNeeded()
        #expect(panel.frame.size == NSSize(width: 128, height: 72))
        #expect(controller.isCompactHoverBarActive == true)

        // Hit margins remain 54/10 at 480x270 and shrink proportionally at 128x72.
        let standardMargins = PlayerWKWebView.pictureInPictureHitMargins(for: NSSize(width: 480, height: 270))
        #expect(standardMargins.bottomControlHeight == 54)
        #expect(standardMargins.resizeMargin == 10)

        let tinyMargins = PlayerWKWebView.pictureInPictureHitMargins(for: NSSize(width: 128, height: 72))
        #expect(tinyMargins.resizeMargin < 10)
        #expect(tinyMargins.bottomControlHeight == tinyMargins.resizeMargin)

        // Verify dragging the interior of a 128x72 PiP window performs window drag without pausing video, while edges pass through.
        let tinyWindow = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 128, height: 72),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        try #require(tinyWindow.windowNumber > 0)
        let container = PlayerContainerNSView(frame: NSRect(x: 0, y: 0, width: 128, height: 72))
        let playerWebView = PlayerWKWebView(frame: NSRect(x: 0, y: 0, width: 128, height: 72), configuration: WKWebViewConfiguration())
        tinyWindow.contentView = container
        container.attach(webView: playerWebView)
        container.layoutSubtreeIfNeeded()
        playerWebView.isInPictureInPicture = true

        var draggedCount = 0
        var replayedClicks = 0
        playerWebView.onPerformWindowDrag = { _, _ in draggedCount += 1 }
        playerWebView.onReplayClickEvents = { _, _, _ in replayedClicks += 1 }

        func makeMouseEvent(_ type: NSEvent.EventType, point: NSPoint, eventNumber: Int) throws -> NSEvent {
            try #require(
                NSEvent.mouseEvent(
                    with: type,
                    location: point,
                    modifierFlags: [],
                    timestamp: 10.0,
                    windowNumber: tinyWindow.windowNumber,
                    context: nil,
                    eventNumber: eventNumber,
                    clickCount: 1,
                    pressure: type == .leftMouseUp ? 0 : 1
                )
            )
        }

        // Center-ish point (64, 24) would be inside bottomY <= 54 on large PiP, but in tiny 128x72 PiP it is draggable!
        let down = try makeMouseEvent(.leftMouseDown, point: NSPoint(x: 64, y: 24), eventNumber: 1)
        let drag = try makeMouseEvent(.leftMouseDragged, point: NSPoint(x: 70, y: 24), eventNumber: 1)
        let up = try makeMouseEvent(.leftMouseUp, point: NSPoint(x: 70, y: 24), eventNumber: 1)
        #expect(playerWebView.handleLocalEvent(down) == nil)
        #expect(playerWebView.handleLocalEvent(drag) == nil)
        #expect(playerWebView.handleLocalEvent(up) == nil)
        #expect(draggedCount == 1)
        #expect(replayedClicks == 0)

        // Left resize edge at x = 3 passes straight through to window resizing.
        let leftEdge = try makeMouseEvent(.leftMouseDown, point: NSPoint(x: 3, y: 36), eventNumber: 2)
        #expect(playerWebView.handleLocalEvent(leftEdge) === leftEdge)
    }

    @Test("Returning to an account drains two rapid searches submitted while onAuthenticated awaits the first save")
    func twoRapidSearchesDuringOnAuthenticatedSurviveInMemoryAndOnDisk() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let credsA = AuthCredentials(cookieHeader: "SID=rapidA; SAPISID=sapiRapidA", sapisid: "sapiRapidA")
        let credsB = AuthCredentials(cookieHeader: "SID=rapidB; SAPISID=sapiRapidB", sapisid: "sapiRapidB")
        await snapshots.save(SearchHistory(queries: ["alpha", "beta"]), key: "search_history", namespace: credsA.cacheNamespace)

        let service = MockInnerTubeService()
        let auth = MockAuthSession(credentials: credsB, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let appState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        await appState.onAuthenticated()
        #expect(appState.searchHistory.queries.isEmpty)

        // Return to Account A, submit first rapid search, start onAuthenticated(), and submit second rapid search mid-await.
        auth.credentials = credsA
        appState.submitSearch(query: "rapid-first")
        let authTask = Task { @MainActor in
            await appState.onAuthenticated()
        }
        await Task.yield()
        appState.submitSearch(query: "rapid-second")
        await authTask.value

        #expect(appState.searchHistory.queries == ["rapid-second", "rapid-first", "alpha", "beta"])
        let persisted = await snapshots.load(SearchHistory.self, key: "search_history", namespace: credsA.cacheNamespace)
        #expect(persisted?.queries == ["rapid-second", "rapid-first", "alpha", "beta"])
    }

    @Test("Disappearing WebKit auth cookies transitions AuthSessionManager and AppState out of authenticated state")
    func missingWebKitAuthCookiesExpiresSessionInAuthManagerAndAppState() async throws {
        @MainActor
        final class VanishingCookieStore: CookieStoreProviding {
            var stored: [HTTPCookie]
            init(stored: [HTTPCookie]) { self.stored = stored }
            func allCookies() async -> [HTTPCookie] { stored }
            func deleteCookie(_ cookie: HTTPCookie) async { stored.removeAll { $0 === cookie } }
        }

        enum CookieErr: Error { case invalid }
        func makeCookie(name: String, value: String) throws -> HTTPCookie {
            guard let cookie = HTTPCookie(properties: [
                .domain: ".youtube.com",
                .path: "/",
                .name: name,
                .value: value,
                .secure: "TRUE"
            ]) else {
                throw CookieErr.invalid
            }
            return cookie
        }

        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        await service.setPlaylistsHandler { [PlaylistSummary(id: "PL-EXP", title: "Private")] }
        let cookieStore = VanishingCookieStore(stored: [
            try makeCookie(name: "SAPISID", value: "sapi-exp"),
            try makeCookie(name: "SIDCC", value: "cc-exp")
        ])

        let auth = AuthSessionManager(
            innerTube: service,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs,
            cookieStore: cookieStore
        )
        let appState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        await appState.bootstrap()
        #expect(auth.isAuthenticated == true)
        #expect(appState.userPlaylists.map(\.id) == ["PL-EXP"])

        // Simulate WebKit losing all authentication cookies while session was active.
        cookieStore.stored = [try makeCookie(name: "PREF", value: "tz=UTC")]
        let directSync = await auth.syncSessionCookies()
        #expect(directSync == .sessionExpired)
        #expect(auth.isAuthenticated == false)
        #expect(auth.credentials.cookieHeader.isEmpty)
        #expect(await service.lastUpdatedCredentials?.isAuthenticated == false)

        // Verify AppState.syncSessionCookiesIfNeeded() also tears down personal session state on .sessionExpired.
        cookieStore.stored = [try makeCookie(name: "SAPISID", value: "sapi-exp-2")]
        await auth.restoreSession()
        await appState.onAuthenticated()
        appState.submitSearch(query: "temp-search")
        #expect(auth.isAuthenticated == true)
        #expect(appState.userPlaylists.map(\.id) == ["PL-EXP"])
        #expect(appState.searchHistory.queries == ["temp-search"])

        cookieStore.stored = []
        await appState.syncSessionCookiesIfNeeded()
        #expect(auth.isAuthenticated == false)
        #expect(appState.userPlaylists.isEmpty)
        #expect(appState.searchHistory.queries.isEmpty)
    }

    @Test("Server-expired session is not restored across restart even with leftover cookies and hides offline cache until fresh login")
    func serverExpiredSessionBlocksRestartRestoreAndOfflineCache() async throws {
        @MainActor
        final class PersistentStubCookieStore: CookieStoreProviding {
            var stored: [HTTPCookie]
            var deletedNames: [String] = []
            init(stored: [HTTPCookie]) { self.stored = stored }
            func allCookies() async -> [HTTPCookie] { stored }
            func deleteCookie(_ cookie: HTTPCookie) async {
                deletedNames.append(cookie.name)
                stored.removeAll { $0 === cookie || ($0.name == cookie.name && $0.domain == cookie.domain) }
            }
        }

        enum CookieErr: Error { case invalid }
        func makeCookie(name: String, value: String, domain: String = ".youtube.com") throws -> HTTPCookie {
            guard let cookie = HTTPCookie(properties: [
                .domain: domain,
                .path: "/",
                .name: name,
                .value: value,
                .secure: "TRUE"
            ]) else {
                throw CookieErr.invalid
            }
            return cookie
        }

        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let oldSAPISID = try makeCookie(name: "SAPISID", value: "sapi-revoked-A")
        let oldSIDCC = try makeCookie(name: "SIDCC", value: "cc-revoked-A")
        let thirdPartyCookie = try makeCookie(name: "THEME", value: "dark", domain: "example.com")
        let credsA = AuthSessionManager.extractCredentials(from: [oldSAPISID, oldSIDCC])

        let service1 = MockInnerTubeService()
        await service1.setAccountHandler { AccountInfo(displayName: "Revoked A") }
        await service1.setChannelsHandler { [ChannelSummary(id: "CH-A", title: "Channel A")] }
        await service1.setPlaylistsHandler { [PlaylistSummary(id: "PL-PRIV-A", title: "Private A")] }
        await service1.setHomeHandler { _ in
            FeedPage(items: [VideoItem(id: "vid-priv-A", title: "Private Video A", channelName: "Channel A")])
        }

        let cookieStore = PersistentStubCookieStore(stored: [oldSAPISID, oldSIDCC, thirdPartyCookie])
        let auth1 = AuthSessionManager(
            innerTube: service1,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs,
            cookieStore: cookieStore
        )
        let appState1 = AppState(
            innerTube: service1,
            playerEngine: MockPlaybackEngine(),
            auth: auth1,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        await appState1.bootstrap()
        await appState1.feedStore(for: .home).loadIfNeeded(using: service1)
        appState1.submitSearch(query: "private-search-A")
        try await Task.sleep(for: .milliseconds(30))

        #expect(auth1.isAuthenticated == true)
        #expect(appState1.userPlaylists.map(\.id) == ["PL-PRIV-A"])
        #expect(appState1.feedStore(for: .home).items.map(\.id) == ["vid-priv-A"])
        #expect(appState1.searchHistory.queries == ["private-search-A"])

        // Expire session A as on server revocation. Auth cookies are removed, third-party preserved.
        let expired = await auth1.expireSession(expectedNamespace: credsA.cacheNamespace)
        #expect(expired == true)
        #expect(auth1.isAuthenticated == false)
        #expect(auth1.isCheckingSession == false)
        #expect(cookieStore.stored.map(\.domain) == ["example.com"])

        // Simulate WebKit failing to flush deletions before relaunch while device is offline.
        cookieStore.stored = [oldSAPISID, oldSIDCC, thirdPartyCookie]
        let service2 = MockInnerTubeService()
        await service2.setHomeHandler { _ in throw URLError(.notConnectedToInternet) }
        await service2.setPlaylistsHandler { throw URLError(.notConnectedToInternet) }
        await service2.setChannelsHandler { throw URLError(.notConnectedToInternet) }
        await service2.setAccountHandler { throw URLError(.notConnectedToInternet) }

        let auth2 = AuthSessionManager(
            innerTube: service2,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs,
            cookieStore: cookieStore
        )
        let appState2 = AppState(
            innerTube: service2,
            playerEngine: MockPlaybackEngine(),
            auth: auth2,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        await appState2.bootstrap()
        await appState2.feedStore(for: .home).loadIfNeeded(using: service2)

        #expect(auth2.isAuthenticated == false)
        #expect(auth2.isCheckingSession == false)
        #expect(appState2.userPlaylists.isEmpty)
        #expect(appState2.subscribedChannels.isEmpty)
        #expect(appState2.searchHistory.queries.isEmpty)
        #expect(appState2.feedStore(for: .home).items.isEmpty)
        #expect(cookieStore.stored.map(\.domain) == ["example.com"])

        // Fresh sign-in with new SAPISID still succeeds cleanly.
        let freshSAPISID = try makeCookie(name: "SAPISID", value: "sapi-fresh-login")
        cookieStore.stored = [freshSAPISID, thirdPartyCookie]
        await service2.setPlaylistsHandler { [PlaylistSummary(id: "PL-FRESH", title: "Fresh")] }
        await auth2.restoreSession()
        await appState2.onAuthenticated()
        #expect(auth2.isAuthenticated == true)
        #expect(appState2.userPlaylists.map(\.id) == ["PL-FRESH"])
    }

    @Test("Expiring session during in-flight restoreSession blocks stale credential commit and clears isCheckingSession")
    func expireDuringSuspendedRestoreSessionPreventsStaleCommitAndStuckLoading() async throws {
        @MainActor
        final class GatedCookieStore: CookieStoreProviding {
            var stored: [HTTPCookie]
            var suspendNextRead = false
            private var arrivalContinuation: CheckedContinuation<Void, Never>?
            private var releaseContinuation: CheckedContinuation<Void, Never>?
            private var didArrive = false

            init(stored: [HTTPCookie]) { self.stored = stored }

            func allCookies() async -> [HTTPCookie] {
                if suspendNextRead {
                    suspendNextRead = false
                    let snapshot = stored
                    didArrive = true
                    arrivalContinuation?.resume()
                    arrivalContinuation = nil
                    await withCheckedContinuation { continuation in
                        releaseContinuation = continuation
                    }
                    return snapshot
                }
                return stored
            }

            func deleteCookie(_ cookie: HTTPCookie) async {
                stored.removeAll { $0 === cookie || ($0.name == cookie.name && $0.domain == cookie.domain) }
            }

            func waitUntilReadSuspended() async {
                if didArrive { return }
                await withCheckedContinuation { continuation in
                    arrivalContinuation = continuation
                }
            }

            func releaseSuspendedRead() {
                didArrive = false
                releaseContinuation?.resume()
                releaseContinuation = nil
            }
        }

        enum CookieErr: Error { case invalid }
        func makeSAPISID(_ value: String) throws -> HTTPCookie {
            guard let cookie = HTTPCookie(properties: [
                .domain: ".youtube.com",
                .path: "/",
                .name: "SAPISID",
                .value: value,
                .secure: "TRUE"
            ]) else {
                throw CookieErr.invalid
            }
            return cookie
        }

        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let cookieA = try makeSAPISID("sapi-race-A")
        let cookieStore = GatedCookieStore(stored: [cookieA])
        let auth = AuthSessionManager(
            innerTube: service,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs,
            cookieStore: cookieStore
        )

        // Sub-case 1: WebKit loses cookies while restoreSession() is mid-flight.
        await auth.restoreSession()
        #expect(auth.isAuthenticated == true)

        cookieStore.suspendNextRead = true
        let restoreDuringCookieLoss = Task { @MainActor in
            await auth.restoreSession()
        }
        await cookieStore.waitUntilReadSuspended()
        #expect(auth.isCheckingSession == true)

        cookieStore.stored = []
        let syncResult = await auth.syncSessionCookies()
        #expect(syncResult == .sessionExpired)
        #expect(auth.isAuthenticated == false)
        #expect(auth.isCheckingSession == false)

        cookieStore.releaseSuspendedRead()
        await restoreDuringCookieLoss.value
        #expect(auth.isAuthenticated == false)
        #expect(auth.credentials.cookieHeader.isEmpty)
        #expect(auth.isCheckingSession == false)

        // Sub-case 2: Server expires session while restoreSession() is mid-flight.
        let cookieA2 = try makeSAPISID("sapi-race-A2")
        let credsA2 = AuthSessionManager.extractCredentials(from: [cookieA2])
        cookieStore.stored = [cookieA2]
        await auth.restoreSession()
        #expect(auth.isAuthenticated == true)

        cookieStore.suspendNextRead = true
        let restoreDuringServerExpire = Task { @MainActor in
            await auth.restoreSession()
        }
        await cookieStore.waitUntilReadSuspended()
        #expect(auth.isCheckingSession == true)

        let expired = await auth.expireSession(expectedNamespace: credsA2.cacheNamespace)
        #expect(expired == true)
        #expect(auth.isAuthenticated == false)
        #expect(auth.isCheckingSession == false)

        cookieStore.releaseSuspendedRead()
        await restoreDuringServerExpire.value
        #expect(auth.isAuthenticated == false)
        #expect(auth.credentials.cookieHeader.isEmpty)
        #expect(auth.isCheckingSession == false)
    }

    @Test("Delayed server expiration for old account does not clear newly switched account state or cookies")
    func delayedServerExpirationIgnoresSwitchedAccount() async throws {
        @MainActor
        final class AccountCookieStore: CookieStoreProviding {
            var stored: [HTTPCookie]
            init(stored: [HTTPCookie]) { self.stored = stored }
            func allCookies() async -> [HTTPCookie] { stored }
            func deleteCookie(_ cookie: HTTPCookie) async {
                stored.removeAll { $0 === cookie || ($0.name == cookie.name && $0.domain == cookie.domain) }
            }
        }

        enum CookieErr: Error { case invalid }
        func makeSAPISID(_ value: String) throws -> HTTPCookie {
            guard let cookie = HTTPCookie(properties: [
                .domain: ".youtube.com",
                .path: "/",
                .name: "SAPISID",
                .value: value,
                .secure: "TRUE"
            ]) else {
                throw CookieErr.invalid
            }
            return cookie
        }

        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let cookieA = try makeSAPISID("sapi-switch-A")
        let cookieB = try makeSAPISID("sapi-switch-B")
        let credsA = AuthSessionManager.extractCredentials(from: [cookieA])
        let credsB = AuthSessionManager.extractCredentials(from: [cookieB])

        let service = MockInnerTubeService()
        await service.setPlaylistsHandler { [PlaylistSummary(id: "PL-A", title: "Account A")] }
        let cookieStore = AccountCookieStore(stored: [cookieA])

        let auth = AuthSessionManager(
            innerTube: service,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs,
            cookieStore: cookieStore
        )
        let appState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        await appState.bootstrap()
        appState.submitSearch(query: "query-A")
        #expect(auth.credentials.cacheNamespace == credsA.cacheNamespace)

        // Switch active session to Account B.
        cookieStore.stored = [cookieB]
        await service.setPlaylistsHandler { [PlaylistSummary(id: "PL-B", title: "Account B")] }
        await auth.restoreSession()
        await appState.onAuthenticated()
        appState.submitSearch(query: "query-B")

        #expect(auth.credentials.cacheNamespace == credsB.cacheNamespace)
        #expect(appState.userPlaylists.map(\.id) == ["PL-B"])
        #expect(appState.searchHistory.queries == ["query-B"])

        // Delayed expiration event queued for Account A arrives after switching to Account B.
        await appState.handleServerSessionExpired(expiredNamespace: credsA.cacheNamespace)

        #expect(auth.isAuthenticated == true)
        #expect(auth.credentials.cacheNamespace == credsB.cacheNamespace)
        #expect(auth.isCheckingSession == false)
        #expect(appState.userPlaylists.map(\.id) == ["PL-B"])
        #expect(appState.searchHistory.queries == ["query-B"])
        #expect(cookieStore.stored.map(\.value) == ["sapi-switch-B"])

        // Expiration scoped to the active Account B namespace does expire B.
        await appState.handleServerSessionExpired(expiredNamespace: credsB.cacheNamespace)
        #expect(auth.isAuthenticated == false)
        #expect(appState.userPlaylists.isEmpty)
        #expect(appState.searchHistory.queries.isEmpty)
    }

    @Test("Background video tabs deduplicate by video ID without starting player and enforce LRU cap")
    func backgroundTabOpeningDeduplicatesAndEnforcesLimit() throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let auth = MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let player = MockPlaybackEngine()
        let appState = AppState(
            innerTube: service,
            playerEngine: player,
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        let v1 = VideoItem(id: "bg-1", title: "Video 1", channelName: "Ch1")
        let t1 = appState.openVideoInBackgroundTab(v1)
        let t1Dup = appState.openVideoInBackgroundTab(v1)

        #expect(t1.id == t1Dup.id)
        #expect(appState.openVideoTabs.count == 1)
        #expect(appState.activeVideoTabID == nil)
        #expect(appState.activePlayerTabID == nil)
        #expect(player.loadCallCount == 0)

        // Make bg-1 the live player tab and ensure eviction never removes the live/pinned tab.
        appState.selectVideoTab(t1.id)
        #expect(appState.activePlayerTabID == t1.id)
        #expect(player.loadCallCount == 1)
        appState.selectBrowseTab()

        for idx in 2...16 {
            _ = appState.openVideoInBackgroundTab(
                VideoItem(id: "bg-\(idx)", title: "Video \(idx)", channelName: "Ch")
            )
        }

        #expect(appState.openVideoTabs.count == 15)
        #expect(appState.openVideoTabs.contains(where: { $0.id == t1.id }))
        #expect(!appState.openVideoTabs.contains(where: { $0.video.id == "bg-2" }))
        #expect(appState.openVideoTabs.last?.video.id == "bg-16")
    }

    @Test("Live tab state stays loaded across browse and parallel tab inspection until parallel playback starts, then saves and restores full session")
    func multiTabLiveStateRetainedUntilParallelPlaybackAndSessionRestored() throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let auth = MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let player = MockPlaybackEngine()
        let appState = AppState(
            innerTube: service,
            playerEngine: player,
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        let video1 = VideoItem(id: "live-1", title: "First Video", channelName: "Channel 1")
        let video2 = VideoItem(id: "live-2", title: "Second Video", channelName: "Channel 2")

        appState.openVideo(video1)
        let tab1 = try #require(appState.activeVideoTab)
        let tab2 = appState.openVideoInBackgroundTab(video2)

        #expect(appState.activeVideoTabID == tab1.id)
        #expect(appState.activePlayerTabID == tab1.id)
        #expect(player.loadCallCount == 1)

        // Mutate Tab 1 player state (position, duration, rate, mute, mode).
        player.seek(to: 125)
        player.duration = 600
        player.setPlaybackRate(1.5)
        player.setMuted(true)
        player.switchToEmbedMode()

        // Navigate back to Browse / Subscriptions — Tab 1 must stay live without stopping or reloading.
        appState.selectBrowseTab()
        #expect(appState.activeVideoTabID == nil)
        #expect(appState.activePlayerTabID == tab1.id)
        #expect(player.stopCallCount == 0)
        #expect(player.loadCallCount == 1)

        appState.handleSidebarDestinationActivated(.subscriptions)
        #expect(appState.activePlayerTabID == tab1.id)
        #expect(player.stopCallCount == 0)

        // Inspect parallel Tab 2 without starting playback — Tab 1 remains live in playerEngine!
        appState.selectVideoTab(tab2.id)
        #expect(appState.activeVideoTabID == tab2.id)
        #expect(appState.activePlayerTabID == tab1.id)
        #expect(!appState.isTabLoadedInPlayer(tab2.id))
        #expect(player.loadCallCount == 1)
        #expect(player.stopCallCount == 0)

        // Returning to Tab 1 reattaches live WebView with zero reload.
        appState.selectVideoTab(tab1.id)
        #expect(appState.activeVideoTabID == tab1.id)
        #expect(appState.activePlayerTabID == tab1.id)
        #expect(player.loadCallCount == 1)

        // Switch back to Tab 2 and explicitly start parallel playback -> Tab 1's full session is saved and unloaded.
        appState.selectVideoTab(tab2.id)
        appState.activatePlayback(for: tab2.id)

        #expect(appState.activePlayerTabID == tab2.id)
        #expect(appState.isTabLoadedInPlayer(tab2.id))
        #expect(player.loadCallCount == 2)
        #expect(player.currentVideoId == video2.id)
        #expect(player.lastLoadedStartSeconds == 0)
        #expect(player.lastLoadedPlaybackRate == 1.0)
        #expect(player.lastLoadedMuted == false)
        #expect(player.lastLoadedMode == .minimalFallback)

        let savedTab1 = try #require(appState.openVideoTabs.first(where: { $0.id == tab1.id }))
        #expect(savedTab1.session.currentTime == 125)
        #expect(savedTab1.session.duration == 600)
        #expect(savedTab1.session.playbackRate == 1.5)
        #expect(savedTab1.session.isMuted == true)
        #expect(savedTab1.session.mode == .embed)
        #expect(savedTab1.session.wasPlaying == true)

        // Advance Tab 2 to 42s and pause, inspect Tab 1 without starting playback (Tab 2 stays live), then start Tab 1.
        player.seek(to: 42)
        player.pause()
        appState.selectVideoTab(tab1.id)
        #expect(appState.activePlayerTabID == tab2.id)
        #expect(player.loadCallCount == 2)

        appState.activatePlayback(for: tab1.id)
        #expect(appState.activePlayerTabID == tab1.id)
        #expect(player.loadCallCount == 3)
        #expect(player.currentVideoId == video1.id)
        #expect(player.lastLoadedStartSeconds == 125)
        #expect(player.lastLoadedPlaybackRate == 1.5)
        #expect(player.lastLoadedMuted == true)
        #expect(player.lastLoadedMode == .embed)

        let savedTab2 = try #require(appState.openVideoTabs.first(where: { $0.id == tab2.id }))
        #expect(savedTab2.session.currentTime == 42)
        #expect(savedTab2.session.wasPlaying == false)
    }

    @Test("Closing active tab stops player without auto-playing neighbor, WatchStore is cached per tab, and tab cycling works")
    func multiTabClosingWatchStoreCachingAndCycling() throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let auth = MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let player = MockPlaybackEngine()
        let appState = AppState(
            innerTube: service,
            playerEngine: player,
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        let v1 = VideoItem(id: "tab-1", title: "Tab 1", channelName: "Ch1")
        let v2 = VideoItem(id: "tab-2", title: "Tab 2", channelName: "Ch2")

        let t1 = appState.openVideoInBackgroundTab(v1)
        let t2 = appState.openVideoInBackgroundTab(v2)

        // When player is idle, clicking a background tab starts playback automatically.
        appState.selectVideoTab(t1.id)
        #expect(appState.activeVideoTabID == t1.id)
        #expect(appState.activePlayerTabID == t1.id)
        #expect(player.loadCallCount == 1)

        // WatchStore instances are cached per tab.
        let store1a = appState.watchStore(for: t1)
        let store1b = appState.watchStore(for: t1)
        let store2 = appState.watchStore(for: t2)
        #expect(store1a === store1b)
        #expect(store1a !== store2)

        // Tab cycling traverses [Browse (nil), t1, t2] without tearing down activePlayerTabID.
        appState.selectNextTab()
        #expect(appState.activeVideoTabID == t2.id)
        #expect(appState.activePlayerTabID == t1.id)
        appState.selectNextTab()
        #expect(appState.activeVideoTabID == nil)
        #expect(appState.activePlayerTabID == t1.id)
        appState.selectPreviousTab()
        #expect(appState.activeVideoTabID == t2.id)
        appState.selectPreviousTab()
        #expect(appState.activeVideoTabID == t1.id)

        // Closing the active live tab stops playback and focuses neighbor t2 WITHOUT auto-starting audio.
        appState.closeActiveVideoTab()
        #expect(appState.openVideoTabs.map(\.id) == [t2.id])
        #expect(appState.activeVideoTabID == t2.id)
        #expect(appState.activePlayerTabID == nil)
        #expect(player.stopCallCount == 1)
        #expect(player.loadCallCount == 1)

        // Seeking on an unloaded tab activates playback cleanly at the requested timestamp.
        appState.seekInTab(t2.id, to: 88)
        #expect(appState.activePlayerTabID == t2.id)
        #expect(player.loadCallCount == 2)
        #expect(player.lastLoadedStartSeconds == 88)
    }

    @Test("Cancelled sidebar refresh during account switch still completes switch and hydrates Account B", arguments: [false, true])
    func cancelledSidebarRefreshStillCompletesAccountSwitchAndHydration(cancelRefresh: Bool) async throws {
        @MainActor
        final class SwitchCookieJar: CookieStoreProviding {
            var cookies: [HTTPCookie]
            init(_ cookies: [HTTPCookie]) { self.cookies = cookies }
            func allCookies() async -> [HTTPCookie] { cookies }
            func deleteCookie(_ cookie: HTTPCookie) async {
                cookies.removeAll { $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path }
            }
        }

        actor Gate {
            private(set) var didStart = false
            private var continuation: CheckedContinuation<Void, Never>?
            func hold() async {
                await withCheckedContinuation { cont in
                    didStart = true
                    continuation = cont
                }
            }
            func release() {
                continuation?.resume()
                continuation = nil
            }
        }

        actor SwitchingService: InnerTubeService {
            private(set) var appliedSAPISID: String?
            private(set) var editedBySAPISID: String?
            let gate = Gate()
            private var shouldHoldBravo = true

            func updateCredentials(_ credentials: AuthCredentials) async {
                appliedSAPISID = credentials.sapisid
                if appliedSAPISID == "bravo", shouldHoldBravo {
                    shouldHoldBravo = false
                    await gate.hold()
                }
            }
            func bootstrapClientContext() async {}
            func fetchHome(continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchSubscriptionsFeed(continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchSubscribedChannels() async throws -> [ChannelSummary] { [] }
            func fetchChannelVideos(channelId: String, continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchHistory(continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchPlaylist(playlistId: String, continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchUserPlaylists() async throws -> [PlaylistSummary] { [] }
            func fetchPlaylistLatestThumbnail(playlistId: String) async throws -> URL? { nil }
            func fetchAccountInfo() async throws -> AccountInfo { AccountInfo(displayName: appliedSAPISID) }
            func searchVideos(query: String, continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchWatchDetails(videoId: String) async throws -> WatchDetails { WatchDetails(videoId: videoId, title: "First", channelName: "Author") }
            func fetchComments(continuation: String) async throws -> CommentsPage { CommentsPage(items: []) }
            func setLikeStatus(videoId: String, liked: Bool) async throws { editedBySAPISID = appliedSAPISID }
            func editWatchLater(videoId: String, add: Bool) async throws { editedBySAPISID = appliedSAPISID }
            func setSubscription(channelId: String, subscribe: Bool) async throws { editedBySAPISID = appliedSAPISID }
        }

        func cookie(_ name: String, _ value: String) -> HTTPCookie {
            HTTPCookie(properties: [.name: name, .value: value, .domain: ".youtube.com", .path: "/", .secure: "TRUE"])!
        }

        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let jar = SwitchCookieJar([cookie("SAPISID", "alpha"), cookie("PREF", "tz=UTC")])
        let client = SwitchingService()
        let auth = AuthSessionManager(innerTube: client, snapshotCache: snapshots, thumbnailPipeline: thumbs, cookieStore: jar)
        let player = MockPlaybackEngine()
        let appState = AppState(innerTube: client, playerEngine: player, auth: auth, snapshotCache: snapshots, thumbnailPipeline: thumbs)

        let bravoCreds = AuthCredentials(cookieHeader: "SAPISID=bravo", sapisid: "bravo")
        if let bravoNS = bravoCreds.cacheNamespace {
            await snapshots.save(SearchHistory(queries: ["bravo-search"]), key: "search_history", namespace: bravoNS)
        }

        await appState.bootstrap()
        appState.submitSearch(query: "alpha-private")
        appState.openVideo(VideoItem(id: "vid-A", title: "Alpha", channelName: "ChA"))
        let tab = try #require(appState.activeVideoTab)
        await appState.watchStore(for: tab).loadDetails(using: client)
        let beforeGeneration = appState.sessionGeneration

        jar.cookies = [cookie("SAPISID", "bravo")]
        appState.handleSidebarDestinationActivated(.home)
        for _ in 0..<200 {
            if await client.gate.didStart { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(await client.gate.didStart)
        if cancelRefresh {
            appState.handleSidebarDestinationActivated(.liked)
        }
        await client.gate.release()
        try await Task.sleep(for: .milliseconds(90))
        await appState.syncSessionCookiesIfNeeded()

        #expect(await client.appliedSAPISID == "bravo")
        #expect(appState.sessionGeneration > beforeGeneration)
        #expect(appState.searchHistory.queries == ["bravo-search"])
        #expect(appState.accountInfo?.displayName == "bravo")
        #expect(appState.openVideoTabs.isEmpty)
        #expect(player.currentVideoId == nil)
    }

    @Test("Delayed expiry after account switch revokes old account while ordinary expiry preserves PREF")
    func delayedExpiryAfterAccountSwitchRevokesOldAccountAndOrdinaryExpiryPreservesPrefs() async throws {
        @MainActor
        final class MutableCookieJar: CookieStoreProviding {
            var cookies: [HTTPCookie]
            init(_ cookies: [HTTPCookie]) { self.cookies = cookies }
            func allCookies() async -> [HTTPCookie] { cookies }
            func deleteCookie(_ cookie: HTTPCookie) async {
                cookies.removeAll { $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path }
            }
        }

        func cookie(_ name: String, _ value: String) -> HTTPCookie {
            HTTPCookie(properties: [.name: name, .value: value, .domain: ".youtube.com", .path: "/", .secure: "TRUE"])!
        }

        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let jar = MutableCookieJar([cookie("SAPISID", "alpha"), cookie("PREF", "tz=UTC")])
        let service = MockInnerTubeService()
        let auth = AuthSessionManager(innerTube: service, snapshotCache: snapshots, thumbnailPipeline: thumbs, cookieStore: jar)
        let appState = AppState(innerTube: service, playerEngine: MockPlaybackEngine(), auth: auth, snapshotCache: snapshots, thumbnailPipeline: thumbs)

        await appState.bootstrap()
        let alphaCookies = jar.cookies
        let alphaNamespace = try #require(auth.credentials.cacheNamespace)
        await snapshots.save(SearchHistory(queries: ["alpha-secret"]), key: "search_history", namespace: alphaNamespace)

        // Switch to Bravo, then deliver delayed expiry for Alpha.
        jar.cookies = [cookie("SAPISID", "bravo"), cookie("PREF", "tz=UTC")]
        await appState.syncSessionCookiesIfNeeded()
        #expect(auth.credentials.sapisid == "bravo")

        await appState.handleServerSessionExpired(expiredNamespace: alphaNamespace)
        #expect(auth.credentials.sapisid == "bravo")
        #expect(jar.cookies.contains { $0.name == "SAPISID" && $0.value == "bravo" })

        // Cold offline restart using leftover Alpha cookies must still treat Alpha as revoked.
        let offlineAuth = AuthSessionManager(innerTube: service, snapshotCache: snapshots, thumbnailPipeline: thumbs, cookieStore: MutableCookieJar(alphaCookies))
        let offlineApp = AppState(innerTube: service, playerEngine: MockPlaybackEngine(), auth: offlineAuth, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        await offlineApp.bootstrap()
        #expect(!offlineAuth.isAuthenticated)
        #expect(offlineApp.searchHistory.queries.isEmpty)

        // Ordinary server expiry removes SAPISID while preserving PREF; explicit signOut clears PREF too.
        let expiryJar = MutableCookieJar([cookie("SAPISID", "gamma"), cookie("PREF", "tz=UTC")])
        let expiryAuth = AuthSessionManager(innerTube: service, snapshotCache: snapshots, thumbnailPipeline: thumbs, cookieStore: expiryJar)
        let expiryApp = AppState(innerTube: service, playerEngine: MockPlaybackEngine(), auth: expiryAuth, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        await expiryApp.bootstrap()
        await expiryApp.handleServerSessionExpired(expiredNamespace: expiryAuth.credentials.cacheNamespace)
        #expect(!expiryAuth.isAuthenticated)
        #expect(!expiryJar.cookies.contains { $0.name == "SAPISID" })
        #expect(expiryJar.cookies.contains { $0.name == "PREF" && $0.value == "tz=UTC" })

        expiryJar.cookies = [cookie("SAPISID", "gamma2"), cookie("PREF", "tz=UTC")]
        await expiryAuth.restoreSession()
        await expiryApp.signOut()
        #expect(!expiryJar.cookies.contains { $0.name == "PREF" })
    }

    @Test("Background autoplay retargets cached WatchStore, WatchStore.reload preserves Watch Later, and loadDetails preserves early like/subscribe")
    func backgroundAutoplayRetargetsCachedWatchStoreAndReloadPreservesWatchLater() async throws {
        actor Gate {
            private(set) var didStart = false
            private var continuation: CheckedContinuation<Void, Never>?
            func hold() async {
                await withCheckedContinuation { cont in
                    didStart = true
                    continuation = cont
                }
            }
            func release() {
                continuation?.resume()
                continuation = nil
            }
        }

        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let auth = MockAuthSession(credentials: AuthCredentials(cookieHeader: "SAPISID=wlTest", sapisid: "wlTest"), snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let player = MockPlaybackEngine()
        let appState = AppState(innerTube: service, playerEngine: player, auth: auth, snapshotCache: snapshots, thumbnailPipeline: thumbs)

        let a = VideoItem(id: "vid-A", title: "First", channelName: "One", channelId: "C1")
        let b = VideoItem(id: "vid-B", title: "Second", channelName: "Two", channelId: "C2")
        await appState.bootstrap()

        // 1. Background autoplay transition updates cached WatchStore target.
        appState.openVideo(a)
        let tab = try #require(appState.activeVideoTab)
        let initialStore = appState.watchStore(for: tab)
        await initialStore.loadDetails(using: service)
        appState.selectBrowseTab()

        player.currentVideoId = b.id
        player.currentTitle = b.title
        player.currentChannelName = b.channelName
        appState.selectVideoTab(tab.id)

        let returnedTab = try #require(appState.activeVideoTab)
        #expect(returnedTab.video.id == b.id)
        let returnedStore = appState.watchStore(for: returnedTab)
        await returnedStore.toggleLike(using: service)
        await returnedStore.toggleWatchLater(using: service)
        #expect(returnedStore.activeVideoId == b.id)
        #expect(await service.likedActions.last?.videoId == b.id)
        #expect(await service.watchLaterActions.last?.videoId == b.id)

        // 2. WatchStore.reload during in-flight toggleWatchLater preserves confirmed state.
        let wlGate = Gate()
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "Second", channelName: "Two", channelId: "C2", isSavedToWatchLater: false)
        }
        await service.setEditWatchLaterHandler { _, _ in await wlGate.hold() }
        let saveStore = appState.makeWatchStore(for: a)
        await saveStore.loadDetails(using: service)
        let saving = Task { await saveStore.toggleWatchLater(using: service) }
        for _ in 0..<200 {
            if await wlGate.didStart { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(await wlGate.didStart)
        await saveStore.reload(using: service)
        await wlGate.release()
        await saving.value
        #expect(saveStore.isSavedToWatchLater == true)
        #expect(appState.isVideoInWatchLater(a.id))

        // 3. Early toggleLike and toggleSubscribe survive slower loadDetails response.
        let detailsGate = Gate()
        await service.setWatchDetailsHandler { id in
            await detailsGate.hold()
            return WatchDetails(videoId: id, title: "First", channelName: "One", channelId: "C1", isSubscribed: false, isLiked: false)
        }
        let earlyStore = appState.makeWatchStore(for: a)
        let loading = Task { await earlyStore.loadDetails(using: service) }
        for _ in 0..<200 {
            if await detailsGate.didStart { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(await detailsGate.didStart)
        await earlyStore.toggleLike(using: service)
        await earlyStore.toggleSubscribe(using: service)
        await detailsGate.release()
        await loading.value
        #expect(earlyStore.isLiked == true)
        #expect(earlyStore.isSubscribed == true)
    }

    @Test("Watch Later removal preserves other list items and grid save syncs cached tab stores")
    func watchLaterRemovalPreservesOtherItemsAndGridSaveSyncsCachedTab() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let a = VideoItem(id: "wl-A", title: "WL A", channelName: "Ch A", channelId: "C1")
        let b = VideoItem(id: "wl-B", title: "WL B", channelName: "Ch B", channelId: "C2")
        let service = MockInnerTubeService()
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [a, b]) }
        let auth = MockAuthSession(credentials: AuthCredentials(cookieHeader: "SAPISID=wlGrid", sapisid: "wlGrid"), snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let appState = AppState(innerTube: service, playerEngine: MockPlaybackEngine(), auth: auth, snapshotCache: snapshots, thumbnailPipeline: thumbs)

        await appState.bootstrap()
        appState.selectedDestination = .watchLater
        let list = appState.feedStore(for: .watchLater)
        await list.loadIfNeeded(using: service)
        #expect(list.items.map(\.id) == [a.id, b.id])

        appState.openVideo(a)
        let tabA = try #require(appState.activeVideoTab)
        let storeA = appState.watchStore(for: tabA)
        await storeA.loadDetails(using: service)
        #expect(storeA.isSavedToWatchLater == true)

        await storeA.toggleWatchLater(using: service)
        appState.selectBrowseTab()
        try await Task.sleep(for: .milliseconds(25))
        #expect(!appState.isVideoInWatchLater(a.id))
        #expect(appState.isVideoInWatchLater(b.id))
        #expect(list.items.map(\.id) == [b.id])

        // Now save from grid while tab A is cached; cached WatchStore must reflect saved state.
        await appState.saveToWatchLater(videoId: a.id)
        #expect(appState.isVideoInWatchLater(a.id))
        #expect(storeA.isSavedToWatchLater == true)
    }

    @Test("Re-opening active card preserves live playback position/mute/rate and overflow uses LRU eviction")
    func reopeningActiveVideoPreservesLiveSessionAndTabEvictionUsesLRU() throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let player = MockPlaybackEngine()
        let appState = AppState(
            innerTube: MockInnerTubeService(),
            playerEngine: player,
            auth: MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs),
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        let a = VideoItem(id: "reopen-A", title: "Alpha", channelName: "Author")
        appState.openVideo(a)
        player.seek(to: 15)
        appState.selectBrowseTab()
        player.seek(to: 91)
        player.setMuted(true)
        player.setPlaybackRate(1.5)
        appState.openVideo(a)
        #expect(player.currentTime == 91)
        #expect(player.isMuted == true)
        #expect(player.playbackRate == 1.5)

        appState.closeAllVideoTabs()
        let all = (1...15).map { appState.openVideoInBackgroundTab(VideoItem(id: "bg-\($0)", title: "Video \($0)", channelName: "Author")) }
        appState.selectVideoTab(all[0].id)
        appState.selectVideoTab(all[1].id)
        appState.selectBrowseTab()
        _ = appState.openVideoInBackgroundTab(VideoItem(id: "bg-16", title: "New", channelName: "Author"))
        let evicted = Set(all.map(\.video.id)).subtracting(appState.openVideoTabs.map(\.video.id))
        #expect(evicted == Set(["bg-3"]))
    }

    @Test("Updater rollback preserves target bundle when backup directory is missing")
    func rollbackPreservesTargetWhenBackupIsMissing() throws {
        let fileManager = FileManager.default
        let sandbox = fileManager.temporaryDirectory.appendingPathComponent("vela-rollback-missing-\(UUID().uuidString)", isDirectory: true)
        let working = sandbox.appendingPathComponent("work", isDirectory: true)
        let staged = working.appendingPathComponent("Vela.app", isDirectory: true)
        let target = sandbox.appendingPathComponent("Vela.app", isDirectory: true)
        try fileManager.createDirectory(at: staged, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: sandbox) }

        try Data("new".utf8).write(to: staged.appendingPathComponent("new"))
        try Data("old".utf8).write(to: target.appendingPathComponent("old"))

        let script = working.appendingPathComponent("apply_update.sh")
        try DefaultAppUpdateInstaller.makeApplyUpdateScript().write(to: script, atomically: true, encoding: .utf8)

        let launcher = sandbox.appendingPathComponent("simulate-missing-backup.sh")
        try """
        #!/bin/sh
        set -eu
        [ -f "$1/new" ]
        /bin/mv "$1".vela-new.* "$1.moved"
        exit 1
        """.write(to: launcher, atomically: true, encoding: .utf8)
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script.path, "0", target.path, staged.path, working.path]
        process.environment = ["VELA_UPDATE_LAUNCH_CMD": launcher.path, "VELA_UPDATE_LAUNCH_TICKS": "2"]
        try process.run()
        process.waitUntilExit()

        #expect(process.terminationStatus != 0)
        #expect(fileManager.fileExists(atPath: target.path))
        #expect(!fileManager.fileExists(atPath: working.path))
    }

    @Test("Actions triggered in account-switch window or via observation never hit Account B")
    func actionsInSwitchWindowAndGridSaveIsolateAccount() async throws {
        @MainActor
        final class SwitchWindowCookieJar: CookieStoreProviding {
            var cookies: [HTTPCookie]
            init(_ cookies: [HTTPCookie]) { self.cookies = cookies }
            func allCookies() async -> [HTTPCookie] { cookies }
            func deleteCookie(_ cookie: HTTPCookie) async {
                cookies.removeAll { $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path }
            }
        }

        actor Gate {
            private(set) var didStart = false
            private var cont: CheckedContinuation<Void, Never>?
            func hold() async {
                await withCheckedContinuation { c in
                    didStart = true
                    cont = c
                }
            }
            func release() {
                cont?.resume()
                cont = nil
            }
        }

        actor GatedActionService: InnerTubeService {
            private(set) var applied: String?
            private(set) var sent: [String] = []
            let gate = Gate()
            private var holdBravo = true

            func updateCredentials(_ value: AuthCredentials) async {
                applied = value.sapisid
                if applied == "bravo", holdBravo {
                    holdBravo = false
                    await gate.hold()
                }
            }
            func bootstrapClientContext() async {}
            func fetchHome(continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchSubscriptionsFeed(continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchSubscribedChannels() async throws -> [ChannelSummary] { [] }
            func fetchChannelVideos(channelId: String, continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchHistory(continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchPlaylist(playlistId: String, continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchUserPlaylists() async throws -> [PlaylistSummary] { [] }
            func fetchPlaylistLatestThumbnail(playlistId: String) async throws -> URL? { nil }
            func fetchAccountInfo() async throws -> AccountInfo { AccountInfo(displayName: applied) }
            func searchVideos(query: String, continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchWatchDetails(videoId: String) async throws -> WatchDetails { WatchDetails(videoId: videoId, title: "A", channelName: "Ch") }
            func fetchComments(continuation: String) async throws -> CommentsPage { CommentsPage(items: []) }
            func setLikeStatus(videoId: String, liked: Bool) async throws { sent.append("like-\(applied ?? "")") }
            func editWatchLater(videoId: String, add: Bool) async throws { sent.append("wl-\(applied ?? "")") }
            func setSubscription(channelId: String, subscribe: Bool) async throws { sent.append("sub-\(applied ?? "")") }
        }

        func cookie(_ name: String, _ value: String) -> HTTPCookie {
            HTTPCookie(properties: [.name: name, .value: value, .domain: ".youtube.com", .path: "/", .secure: "TRUE"])!
        }

        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let a = VideoItem(id: "win-A", title: "A", channelName: "ChA", channelId: "C1")
        let jar = SwitchWindowCookieJar([cookie("SAPISID", "alpha"), cookie("PREF", "tz=UTC")])
        let service = GatedActionService()
        let auth = AuthSessionManager(innerTube: service, snapshotCache: snapshots, thumbnailPipeline: thumbs, cookieStore: jar)
        let app = AppState(innerTube: service, playerEngine: MockPlaybackEngine(), auth: auth, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        await app.bootstrap()
        app.openVideo(a)
        let tab = try #require(app.activeVideoTab)
        let oldStore = app.watchStore(for: tab)
        await oldStore.loadDetails(using: service)

        // Fire observation on auth.credentials AND direct calls inside the transition window.
        let (stream, continuation) = AsyncStream<Bool>.makeStream()
        withObservationTracking {
            _ = auth.credentials
        } onChange: {
            Task { @MainActor in
                let stillVisible = app.activeVideoTab?.id == tab.id
                await oldStore.toggleWatchLater(using: service)
                await oldStore.toggleLike(using: service)
                await oldStore.toggleSubscribe(using: service)
                await app.saveToWatchLater(videoId: a.id)
                continuation.yield(stillVisible)
                continuation.finish()
            }
        }

        jar.cookies = [cookie("SAPISID", "bravo"), cookie("PREF", "tz=UTC")]
        let switchTask = Task { await app.syncSessionCookiesIfNeeded() }
        for _ in 0..<200 {
            if await service.gate.didStart { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(await service.gate.didStart)

        // Even while updateCredentials is suspended, old UI & actions are already invalidated.
        #expect(app.activeVideoTab == nil)
        await oldStore.toggleWatchLater(using: service)
        await oldStore.toggleLike(using: service)
        await oldStore.toggleSubscribe(using: service)
        await app.saveToWatchLater(videoId: a.id)

        for await stillVisible in stream {
            #expect(stillVisible == false)
        }
        await service.gate.release()
        await switchTask.value

        #expect(await service.sent.isEmpty)
        #expect(app.accountInfo?.displayName == "bravo")
    }

    @Test("Concurrent handleServerSessionExpired calls preserve all revoked namespaces atomically")
    func concurrentServerSessionExpiriesPreserveAllRevocations() async throws {
        @MainActor
        final class OverlapCookieJar: CookieStoreProviding {
            var cookies: [HTTPCookie]
            init(_ cookies: [HTTPCookie]) { self.cookies = cookies }
            func allCookies() async -> [HTTPCookie] { cookies }
            func deleteCookie(_ cookie: HTTPCookie) async {
                cookies.removeAll { $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path }
            }
        }

        func cookie(_ name: String, _ value: String) -> HTTPCookie {
            HTTPCookie(properties: [.name: name, .value: value, .domain: ".youtube.com", .path: "/", .secure: "TRUE"])!
        }

        for reverseOrder in [false, true] {
            let (root, snapshots, thumbs) = try Self.makeCaches()
            defer { try? FileManager.default.removeItem(at: root) }

            let service = MockInnerTubeService()
            let alphaCookies = [cookie("SAPISID", "alpha"), cookie("PREF", "tz=UTC")]
            let jar = OverlapCookieJar(alphaCookies)
            let auth = AuthSessionManager(innerTube: service, snapshotCache: snapshots, thumbnailPipeline: thumbs, cookieStore: jar)
            let app = AppState(innerTube: service, playerEngine: MockPlaybackEngine(), auth: auth, snapshotCache: snapshots, thumbnailPipeline: thumbs)
            await app.bootstrap()
            let nsA = try #require(auth.credentials.cacheNamespace)
            await snapshots.save(SearchHistory(queries: ["alpha-history"]), key: "search_history", namespace: nsA)

            jar.cookies = [cookie("SAPISID", "bravo")]
            await app.syncSessionCookiesIfNeeded()
            let nsB = try #require(auth.credentials.cacheNamespace)

            let first = Task { @MainActor in
                await app.handleServerSessionExpired(expiredNamespace: reverseOrder ? nsB : nsA)
            }
            let second = Task { @MainActor in
                await app.handleServerSessionExpired(expiredNamespace: reverseOrder ? nsA : nsB)
            }
            await first.value
            await second.value

            let revoked = await snapshots.load([String].self, key: "revoked_session_namespaces") ?? []
            #expect(revoked.contains(nsA))
            #expect(revoked.contains(nsB))

            let offlineAuth = AuthSessionManager(
                innerTube: service,
                snapshotCache: snapshots,
                thumbnailPipeline: thumbs,
                cookieStore: OverlapCookieJar(alphaCookies)
            )
            let offlineApp = AppState(
                innerTube: service,
                playerEngine: MockPlaybackEngine(),
                auth: offlineAuth,
                snapshotCache: snapshots,
                thumbnailPipeline: thumbs
            )
            await offlineApp.bootstrap()
            #expect(!offlineAuth.isAuthenticated)
            #expect(offlineApp.searchHistory.queries.isEmpty)
        }
    }

    @Test("Watch Later removal during refresh/loadMore stays deleted, authoritative refresh updates tab, reload keeps pending like/subscribe, and autoplay keeps Watch Later confirmation")
    func watchLaterVersioningAndPendingWatchStoreMutations() async throws {
        actor Gate {
            private(set) var didStart = false
            private var cont: CheckedContinuation<Void, Never>?
            func hold() async {
                await withCheckedContinuation { c in
                    didStart = true
                    cont = c
                }
            }
            func release() {
                cont?.resume()
                cont = nil
            }
        }

        let a = VideoItem(id: "edge-A", title: "A", channelName: "One", channelId: "C1")
        let b = VideoItem(id: "edge-B", title: "B", channelName: "Two", channelId: "C2")
        let c = VideoItem(id: "edge-C", title: "C", channelName: "Three", channelId: "C3")

        // 1. Remove A while both FeedStore.refresh and FeedStore.loadMore are in flight.
        for useLoadMore in [false, true] {
            let (root, snapshots, thumbs) = try Self.makeCaches()
            defer { try? FileManager.default.removeItem(at: root) }
            let service = MockInnerTubeService()
            let first = FeedPage(items: [a, b], continuation: "p2")
            let second = FeedPage(items: [c])
            await service.setPlaylistFeedHandler { _, _ in first }
            let auth = MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs)
            let app = AppState(innerTube: service, playerEngine: MockPlaybackEngine(), auth: auth, snapshotCache: snapshots, thumbnailPipeline: thumbs)
            await app.bootstrap()
            let feed = app.feedStore(for: .watchLater)
            await feed.loadIfNeeded(using: service)

            let gate = Gate()
            await service.setPlaylistFeedHandler { _, token in
                await gate.hold()
                return token == nil ? first : second
            }
            let fetchTask = Task {
                if useLoadMore { await feed.loadMore(using: service) }
                else { await feed.refresh(using: service) }
            }
            for _ in 0..<200 {
                if await gate.didStart { break }
                try await Task.sleep(for: .milliseconds(2))
            }
            try #require(await gate.didStart)

            app.openVideo(a)
            let store = app.watchStore(for: try #require(app.activeVideoTab))
            #expect(store.isSavedToWatchLater == true)
            await store.toggleWatchLater(using: service)
            #expect(feed.items.map(\.id) == [b.id])
            #expect(!app.isVideoInWatchLater(a.id))

            await gate.release()
            await fetchTask.value
            #expect(!feed.items.map(\.id).contains(a.id))
            #expect(!app.isVideoInWatchLater(a.id))
            #expect(!store.isSavedToWatchLater)
        }

        // 2. Subsequent authoritative empty WL refresh clears local & cached tab state, and autoplay keeps saved A.
        do {
            let (root, snapshots, thumbs) = try Self.makeCaches()
            defer { try? FileManager.default.removeItem(at: root) }
            let service = MockInnerTubeService()
            let auth = MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs)
            let player = MockPlaybackEngine()
            let app = AppState(innerTube: service, playerEngine: player, auth: auth, snapshotCache: snapshots, thumbnailPipeline: thumbs)
            await app.bootstrap()

            app.openVideo(a)
            let store = app.watchStore(for: try #require(app.activeVideoTab))
            await store.toggleWatchLater(using: service)
            #expect(store.isSavedToWatchLater && app.isVideoInWatchLater(a.id))

            // Partial page (with continuation) must NOT clear a saved item absent from page 1.
            await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [c], continuation: "more") }
            await app.loadSidebarMetadata(force: true)
            #expect(app.isVideoInWatchLater(a.id))
            #expect(store.isSavedToWatchLater)

            // Authoritative full WL refresh (continuation == nil) + WatchDetails false clears it.
            await service.setWatchDetailsHandler { id in
                WatchDetails(videoId: id, title: "A", channelName: "One", channelId: "C1", isSavedToWatchLater: false)
            }
            await service.setPlaylistFeedHandler { _, _ in FeedPage(items: []) }
            await app.loadSidebarMetadata(force: true)
            await store.reload(using: service)
            #expect(!app.isVideoInWatchLater(a.id))
            #expect(!store.isSavedToWatchLater)

            // Start saving A, retarget store to B via autoplay mid-flight, then finish save A.
            let wlGate = Gate()
            await service.setEditWatchLaterHandler { _, _ in await wlGate.hold() }
            let saveTask = Task { await store.toggleWatchLater(using: service) }
            for _ in 0..<200 {
                if await wlGate.didStart { break }
                try await Task.sleep(for: .milliseconds(2))
            }
            try #require(await wlGate.didStart)
            player.currentVideoId = b.id
            player.currentTitle = b.title
            app.selectBrowseTab()
            #expect(store.activeVideoId == b.id)

            await wlGate.release()
            await saveTask.value
            #expect(app.isVideoInWatchLater(a.id))
            #expect(!app.isVideoInWatchLater(b.id))
            #expect(!store.isSavedToWatchLater)
        }

        // 3. Reload while like and subscribe requests are in flight preserves confirmed liked/subscribed states.
        do {
            actor DelayedLikeSubService: InnerTubeService {
                let likeGate = Gate()
                let subGate = Gate()
                func updateCredentials(_ value: AuthCredentials) async {}
                func bootstrapClientContext() async {}
                func fetchHome(continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
                func fetchSubscriptionsFeed(continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
                func fetchSubscribedChannels() async throws -> [ChannelSummary] { [] }
                func fetchChannelVideos(channelId: String, continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
                func fetchHistory(continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
                func fetchPlaylist(playlistId: String, continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
                func fetchUserPlaylists() async throws -> [PlaylistSummary] { [] }
                func fetchPlaylistLatestThumbnail(playlistId: String) async throws -> URL? { nil }
                func fetchAccountInfo() async throws -> AccountInfo { AccountInfo() }
                func searchVideos(query: String, continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
                func fetchWatchDetails(videoId: String) async throws -> WatchDetails {
                    WatchDetails(videoId: videoId, title: "A", channelName: "One", channelId: "C1", isSubscribed: false, isLiked: false)
                }
                func fetchComments(continuation: String) async throws -> CommentsPage { CommentsPage(items: []) }
                func setLikeStatus(videoId: String, liked: Bool) async throws { await likeGate.hold() }
                func editWatchLater(videoId: String, add: Bool) async throws {}
                func setSubscription(channelId: String, subscribe: Bool) async throws { await subGate.hold() }
            }

            let delayed = DelayedLikeSubService()
            let store = WatchStore(video: a)
            await store.loadDetails(using: delayed)
            let likeTask = Task { await store.toggleLike(using: delayed) }
            let subTask = Task { await store.toggleSubscribe(using: delayed) }
            for _ in 0..<200 {
                if await delayed.likeGate.didStart, await delayed.subGate.didStart { break }
                try await Task.sleep(for: .milliseconds(2))
            }
            let likeStarted = await delayed.likeGate.didStart
            let subStarted = await delayed.subGate.didStart
            try #require(likeStarted && subStarted)

            await store.reload(using: delayed)
            await delayed.likeGate.release()
            await delayed.subGate.release()
            await likeTask.value
            await subTask.value
            #expect(store.isLiked)
            #expect(store.isSubscribed)
        }
    }

    @Test("Unsuccessful restoreSession losing or switching accounts clears prior user tabs, playback, and state while same-account preserves tabs")
    func unsuccessfulRestoreSessionClearsPriorPresentationAndSameAccountPreservesTabs() async throws {
        @MainActor
        final class MutableCookieJar: CookieStoreProviding {
            var values: [HTTPCookie] = []
            func allCookies() async -> [HTTPCookie] { values }
            func deleteCookie(_ cookie: HTTPCookie) async { values.removeAll { $0 === cookie } }
        }

        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        await service.setPlaylistsHandler { [PlaylistSummary(id: "PL1", title: "Example")] }

        let jar = MutableCookieJar()
        jar.values = [try #require(HTTPCookie(properties: [
            .name: "SAPISID", .value: "acct-one", .domain: ".youtube.com", .path: "/", .secure: "TRUE"
        ]))]

        let auth = AuthSessionManager(
            innerTube: service,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs,
            cookieStore: jar
        )
        let app = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        await app.bootstrap()
        try #require(auth.isAuthenticated && !app.userPlaylists.isEmpty)
        let video = VideoItem(id: "VID_SESS", title: "Session Video", channelName: "Ch", channelId: "C1")
        app.submitSearch(query: "Session Query")
        app.openVideo(video)

        // Same-account restoreSession must keep open tabs and playback intact.
        await auth.restoreSession()
        #expect(auth.isAuthenticated)
        #expect(app.openVideoTabs.count == 1)

        // Losing session cookies during restoreSession must clear prior presentation even without onAuthenticated().
        auth.isShowingLoginSheet = true
        jar.values = []
        await auth.restoreSession()
        if auth.isAuthenticated {
            await app.onAuthenticated()
        }
        auth.isShowingLoginSheet = false
        await app.handleAppDidBecomeActive()

        #expect(!auth.isAuthenticated)
        #expect(app.openVideoTabs.isEmpty)
        #expect(app.playerEngine.state == .idle)
        #expect(app.searchHistory.queries.isEmpty)
        #expect(app.userPlaylists.isEmpty)
    }

    @Test("API HTTP 200 error response fails refresh, retains existing items and Watch Later IDs, and surfaces refreshErrorMessage")
    func failedFeedResponseRetainsExistingItemsAndWatchLaterIDs() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let videoA = VideoItem(id: "WL_ERR_A", title: "Saved Video", channelName: "Ch")
        let auth = MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let app = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )
        let feed = app.feedStore(for: .watchLater)
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [videoA]) }
        await feed.refresh(using: service)
        try #require(feed.items == [videoA] && app.isVideoInWatchLater(videoA.id))

        await service.setPlaylistFeedHandler { _, _ in
            try InnerTubeParsers.parseFeed(
                data: Data(#"{"error":{"code":500,"message":"backend error"}}"#.utf8),
                allowShelfSections: true
            )
        }
        await feed.refresh(using: service)
        #expect(feed.items == [videoA])
        #expect(app.isVideoInWatchLater(videoA.id))
        #expect(feed.refreshErrorMessage != nil)
    }

    @Test("WatchStore rapid double toggles converge to confirmed state in all completion orders and reload after confirmation keeps confirmed buttons")
    func watchStoreConcurrentMutationsAndReloadEdgeCases() async throws {
        actor OutcomeMatrixService: InnerTubeService {
            let firstLikeGate = AsyncGate()
            let firstSubGate = AsyncGate()
            let detailsGate = AsyncGate()
            var firstLikeError: Error?
            var secondLikeError: Error?
            var firstSubError: Error?
            var secondSubError: Error?

            func configure(
                firstLikeError: Error? = nil,
                secondLikeError: Error? = nil,
                firstSubError: Error? = nil,
                secondSubError: Error? = nil
            ) {
                self.firstLikeError = firstLikeError
                self.secondLikeError = secondLikeError
                self.firstSubError = firstSubError
                self.secondSubError = secondSubError
            }

            func updateCredentials(_ value: AuthCredentials) async {}
            func bootstrapClientContext() async {}
            func fetchHome(continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchSubscriptionsFeed(continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchSubscribedChannels() async throws -> [ChannelSummary] { [] }
            func fetchChannelVideos(channelId: String, continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchHistory(continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchPlaylist(playlistId: String, continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchUserPlaylists() async throws -> [PlaylistSummary] { [] }
            func fetchPlaylistLatestThumbnail(playlistId: String) async throws -> URL? { nil }
            func fetchAccountInfo() async throws -> AccountInfo { AccountInfo() }
            func searchVideos(query: String, continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchComments(continuation: String) async throws -> CommentsPage { CommentsPage(items: []) }
            func fetchWatchDetails(videoId: String) async throws -> WatchDetails {
                let snapshot = WatchDetails(
                    videoId: videoId,
                    title: "Updated Title",
                    channelName: "One",
                    channelId: "C1",
                    isSubscribed: false,
                    isLiked: false,
                    isSavedToWatchLater: false
                )
                await detailsGate.arriveAndWaitForRelease()
                return snapshot
            }
            func setLikeStatus(videoId: String, liked: Bool) async throws {
                if liked {
                    await firstLikeGate.arriveAndWaitForRelease()
                    if let firstLikeError { throw firstLikeError }
                } else if let secondLikeError {
                    throw secondLikeError
                }
            }
            func editWatchLater(videoId: String, add: Bool) async throws {}
            func setSubscription(channelId: String, subscribe: Bool) async throws {
                if subscribe {
                    await firstSubGate.arriveAndWaitForRelease()
                    if let firstSubError { throw firstSubError }
                } else if let secondSubError {
                    throw secondSubError
                }
            }
        }

        let video = VideoItem(id: "VID_CONC", title: "Alpha", channelName: "One", channelId: "C1")

        // 1. Both toggles fail (second finishes first, then first finishes) -> both revert to false.
        do {
            let client = OutcomeMatrixService()
            await client.configure(
                firstLikeError: URLError(.notConnectedToInternet),
                secondLikeError: URLError(.notConnectedToInternet),
                firstSubError: URLError(.notConnectedToInternet),
                secondSubError: URLError(.notConnectedToInternet)
            )
            let store = WatchStore(video: video)
            let t1 = Task { await store.toggleLike(using: client) }
            let s1 = Task { await store.toggleSubscribe(using: client) }
            await client.firstLikeGate.waitUntilArrived()
            await client.firstSubGate.waitUntilArrived()
            await store.toggleLike(using: client)
            await store.toggleSubscribe(using: client)
            await client.firstLikeGate.release()
            await client.firstSubGate.release()
            await t1.value
            await s1.value
            #expect(!store.isLiked)
            #expect(!store.isSubscribed)
        }

        // 2. First (true) succeeds AFTER second (false) already failed -> confirmed server state (true) wins.
        do {
            let client = OutcomeMatrixService()
            await client.configure(
                firstLikeError: nil,
                secondLikeError: URLError(.notConnectedToInternet),
                firstSubError: nil,
                secondSubError: URLError(.notConnectedToInternet)
            )
            let store = WatchStore(video: video)
            let t1 = Task { await store.toggleLike(using: client) }
            let s1 = Task { await store.toggleSubscribe(using: client) }
            await client.firstLikeGate.waitUntilArrived()
            await client.firstSubGate.waitUntilArrived()
            await store.toggleLike(using: client)
            await store.toggleSubscribe(using: client)
            await client.firstLikeGate.release()
            await client.firstSubGate.release()
            await t1.value
            await s1.value
            #expect(store.isLiked)
            #expect(store.isSubscribed)
        }

        // 3. Reload started while mutations are pending and finishing AFTER they confirm keeps all 3 buttons and updates title.
        do {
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
            app.openVideo(video)
            let store = app.watchStore(for: try #require(app.activeVideoTab))
            await store.loadDetails(using: service)

            let delayed = OutcomeMatrixService()
            let wlGate = AsyncGate()
            await service.setWatchDetailsHandler { id in
                await delayed.detailsGate.arriveAndWaitForRelease()
                return WatchDetails(
                    videoId: id,
                    title: "Fresh Details Title",
                    channelName: "One",
                    channelId: "C1",
                    isSubscribed: false,
                    isLiked: false,
                    isSavedToWatchLater: false
                )
            }
            await service.setEditWatchLaterHandler { _, _ in
                await wlGate.arriveAndWaitForRelease()
            }
            let likeTask = Task { await store.toggleLike(using: delayed) }
            let subTask = Task { await store.toggleSubscribe(using: delayed) }
            let wlTask = Task { await store.toggleWatchLater(using: service) }
            await delayed.firstLikeGate.waitUntilArrived()
            await delayed.firstSubGate.waitUntilArrived()
            await wlGate.waitUntilArrived()

            let secondReload = Task { await store.reload(using: service) }
            await delayed.detailsGate.waitUntilArrived()

            await delayed.firstLikeGate.release()
            await delayed.firstSubGate.release()
            await wlGate.release()
            await likeTask.value
            await subTask.value
            await wlTask.value

            await delayed.detailsGate.release()
            await secondReload.value

            #expect(store.details?.title == "Fresh Details Title")
            #expect(store.isLiked)
            #expect(store.isSubscribed)
            #expect(store.isSavedToWatchLater)
            #expect(app.isVideoInWatchLater(video.id))
        }
    }

    @Test("Closing last tab, closing all tabs, and late confirmation all refresh Watch Later feed")
    func closingLastOrAllTabsRefreshesWatchLater() async throws {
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
        let videoA = VideoItem(id: "WL_CLOSE_A", title: "A", channelName: "Ch", channelId: "C1")
        let videoB = VideoItem(id: "WL_CLOSE_B", title: "B", channelName: "Ch", channelId: "C2")
        let videoC = VideoItem(id: "WL_CLOSE_C", title: "C", channelName: "Ch", channelId: "C3")

        // 1. closeActiveVideoTab on last tab triggers Watch Later refresh.
        let tab1 = app.openVideoInBackgroundTab(videoA)
        app.handleSidebarDestinationActivated(.watchLater)
        let feed = app.feedStore(for: .watchLater)
        await feed.loadIfNeeded(using: service)
        app.selectVideoTab(tab1.id)
        await app.watchStore(for: tab1).toggleWatchLater(using: service)
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [videoA]) }
        app.closeActiveVideoTab()
        try #require(app.activeVideoTab == nil && app.activeFeedSource == .watchLater)
        for _ in 0..<100 where feed.items.isEmpty {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(feed.items == [videoA])

        // 2. closeAllVideoTabs also triggers Watch Later refresh.
        let tab2 = app.openVideoInBackgroundTab(videoB)
        app.selectVideoTab(tab2.id)
        await app.watchStore(for: tab2).toggleWatchLater(using: service)
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [videoB, videoA]) }
        app.closeAllVideoTabs()
        for _ in 0..<100 where feed.items.count < 2 {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(feed.items == [videoB, videoA])

        // 3. Watch Later confirmation arriving AFTER returning to Browse also refreshes the feed.
        let saveGate = AsyncGate()
        await service.setEditWatchLaterHandler { _, _ in
            await saveGate.arriveAndWaitForRelease()
        }
        let tab3 = app.openVideoInBackgroundTab(videoC)
        app.selectVideoTab(tab3.id)
        let saveTask = Task { await app.watchStore(for: tab3).toggleWatchLater(using: service) }
        await saveGate.waitUntilArrived()
        app.closeActiveVideoTab()
        try #require(app.activeVideoTab == nil && app.activeFeedSource == .watchLater)
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [videoC, videoB, videoA]) }
        await saveGate.release()
        await saveTask.value
        for _ in 0..<100 where feed.items.count < 3 {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(feed.items == [videoC, videoB, videoA])
    }

    @Test("Multi-page Watch Later traversal reconciles externally removed videos while failed pagination does not")
    func multiPageWatchLaterReconciliation() async throws {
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
        let vA = VideoItem(id: "MP_A", title: "A", channelName: "Ch")
        let vB = VideoItem(id: "MP_B", title: "B", channelName: "Ch")
        let vC = VideoItem(id: "MP_C", title: "C", channelName: "Ch")
        let vD = VideoItem(id: "MP_D", title: "D", channelName: "Ch")

        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [vA]) }
        let feed = app.feedStore(for: .watchLater)
        await feed.refresh(using: service)
        app.openVideo(vA)
        let watchA = app.watchStore(for: try #require(app.activeVideoTab))
        try #require(watchA.isSavedToWatchLater)

        // Start full traversal: page 1 returns [vB], user saves vD mid-traversal, page 2 fails first.
        await service.setPlaylistFeedHandler { _, token in
            if token == nil {
                return FeedPage(items: [vB], continuation: "p2")
            }
            throw URLError(.notConnectedToInternet)
        }
        await feed.refresh(using: service)
        await feed.loadMore(using: service)
        #expect(app.isVideoInWatchLater(vA.id))
        #expect(watchA.isSavedToWatchLater)

        // Now complete a clean traversal (page 1 -> page 2) while saving vD during page 2 fetch.
        let gate = AsyncGate()
        await service.setPlaylistFeedHandler { _, token in
            if token == nil {
                return FeedPage(items: [vB], continuation: "p2")
            }
            await gate.arriveAndWaitForRelease()
            return FeedPage(items: [vC])
        }
        await feed.refresh(using: service)
        let loadMoreTask = Task { await feed.loadMore(using: service) }
        await gate.waitUntilArrived()
        await app.saveToWatchLater(videoId: vD.id)
        await gate.release()
        await loadMoreTask.value

        #expect(!app.isVideoInWatchLater(vA.id))
        #expect(!watchA.isSavedToWatchLater)
        #expect(app.isVideoInWatchLater(vB.id))
        #expect(app.isVideoInWatchLater(vC.id))
        #expect(app.isVideoInWatchLater(vD.id))
    }

    @Test("Slow sidebar metadata cannot overwrite newer refreshPlaylists")
    func slowSidebarMetadataDoesNotOverwriteNewerPlaylists() async throws {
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
        let oldList = PlaylistSummary(id: "PL1", title: "Old")
        let newList = PlaylistSummary(id: "PL1", title: "New")
        let gate = AsyncGate()
        await service.setPlaylistsHandler {
            await gate.arriveAndWaitForRelease()
            return [oldList]
        }
        let slowTask = Task { await app.loadSidebarMetadata() }
        await gate.waitUntilArrived()
        await service.setPlaylistsHandler { [newList] in [newList] }
        await app.refreshPlaylists(force: true)
        try #require(app.userPlaylists == [newList])
        await gate.release()
        await slowTask.value
        #expect(app.userPlaylists == [newList])
    }

    @Test("Confirmed subscription syncs between already-loaded video tabs for the same channel")
    func subscriptionSyncsAcrossOpenVideoTabs() async throws {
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
        let tab1 = app.openVideoInBackgroundTab(VideoItem(id: "SUB_1", title: "One", channelName: "Ch", channelId: "CH_SHARED"))
        let tab2 = app.openVideoInBackgroundTab(VideoItem(id: "SUB_2", title: "Two", channelName: "Ch", channelId: "CH_SHARED"))
        let store1 = app.watchStore(for: tab1)
        let store2 = app.watchStore(for: tab2)
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: id, channelName: "Ch", channelId: "CH_SHARED", isSubscribed: false)
        }
        await store1.loadDetails(using: service)
        await store2.loadDetails(using: service)
        await store1.toggleSubscribe(using: service)
        #expect(store1.isSubscribed)
        #expect(store2.isSubscribed)
    }

    @Test("Pause inside player during ad survives ad end and velaWakePlayback while trusted user play resumes")
    func pauseInPlayerDuringAdSurvivesWakePlaybackUntilTrustedPlay() throws {
        let ctx = try #require(JSContext())
        var jsError: String?
        ctx.exceptionHandler = { _, error in
            jsError = String(describing: error)
        }
        ctx.evaluateScript("""
        var window = this, ad = false, events = [], hooks = {}, input = {}, ticks = {};
        var location = { protocol:'https:', hostname:'www.youtube.com', pathname:'/watch', search:'?v=A' };
        var webkit = {messageHandlers:{velaPlayer:{postMessage:function(m){events.push(m)}}}};
        function setTimeout(fn,ms){return 1}
        function setInterval(fn,ms){ticks[ms]=fn;return ms}
        function clearInterval(ms){delete ticks[ms]}
        function addEventListener(){}
        function dispatchEvent(){}
        function Event(){}
        function MutationObserver(){this.observe=function(){}}
        var vid = {
          currentTime:10, duration:120, muted:false, playbackRate:1, paused:false,
          ended:false, seeking:false, readyState:4, dataset:{},
          play:function(){this.paused=false; if(hooks.play) hooks.play(); if(hooks.playing) hooks.playing(); return Promise.resolve()},
          pause:function(){this.paused=true; if(hooks.pause) hooks.pause()},
          addEventListener:function(k,fn){hooks[k]=fn}
        };
        var player = {
          classList:{contains:function(name){return ad && name==='ad-showing'}},
          querySelector:function(){return vid},
          getVideoData:function(){return {video_id:'A', title:'Alpha', author:'One'}}
        };
        var document = {
          documentElement:{}, readyState:'complete',
          addEventListener:function(k,fn){input[k]=fn},
          querySelectorAll:function(){return []},
          querySelector:function(s){return s.includes('video')?vid:null},
          getElementById:function(k){return k==='movie_player'?player:{}}
        };
        """)
        ctx.evaluateScript(YouTubeAdBlockRules.adBlockUserScript)
        ctx.evaluateScript(YouTubeEmbedPlayerEngine.playerBridgeUserScript)
        ctx.evaluateScript("""
        ad=true; vid.duration=15; ticks[250]();
        input.pointerdown({isTrusted:true}); vid.pause();
        ad=false; vid.duration=120; vid.currentTime=10; ticks[250]();
        """)
        #expect(jsError == nil)
        try #require(ctx.evaluateScript("vid.paused")?.toBool() == true)
        ctx.evaluateScript("velaWakePlayback()")
        #expect(ctx.evaluateScript("vid.paused")?.toBool() == true)

        // Trusted click to resume play clears pause intent so subsequent wake calls stay unblocked.
        ctx.evaluateScript("input.pointerdown({isTrusted:true}); vid.play();")
        #expect(ctx.evaluateScript("vid.paused")?.toBool() == false)
        #expect(ctx.evaluateScript("window.__velaExplicitlyPaused")?.toBool() == false)
    }

    @Test("Failed WatchStore reload keeps existing comments and continuation alongside detailsError")
    func failedWatchReloadRetainsCommentsAndContinuation() async throws {
        let service = MockInnerTubeService()
        let video = VideoItem(id: "REL_1", title: "Alpha", channelName: "One")
        let watch = WatchStore(video: video)
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "Alpha", channelName: "One", commentsContinuation: "initial")
        }
        await service.setCommentsHandler { _ in
            CommentsPage(
                items: [CommentItem(id: "c1", authorName: "User", publishedText: "", contentText: "Hello")],
                continuation: "next_comments"
            )
        }
        await watch.loadDetails(using: service)
        await watch.loadInitialCommentsIfNeeded(using: service)
        try #require(watch.comments.count == 1)

        await service.setWatchDetailsHandler { _ in throw URLError(.notConnectedToInternet) }
        await watch.reload(using: service)
        try #require(watch.details != nil && watch.detailsError != nil)
        #expect(watch.comments.count == 1)
        #expect(watch.commentsContinuation == "next_comments")
    }

    @Test("Unauthenticated user opening a channel selects channel source and loads channel videos")
    func guestCanOpenAndLoadChannelFeed() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let channel = ChannelSummary(id: "CH_GUEST", title: "Public Channel")
        let channelVideo = VideoItem(id: "VID_CH", title: "Channel Upload", channelName: "Public Channel", channelId: "CH_GUEST")
        await service.setChannelVideosHandler { channelId, _ in
            channelId == channel.id ? FeedPage(items: [channelVideo]) : FeedPage(items: [])
        }
        let auth = MockAuthSession(
            credentials: AuthCredentials(cookieHeader: ""),
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )
        let app = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )
        app.openChannel(channel)
        #expect(!app.auth.isAuthenticated)
        #expect(app.selectedSubscriptionChannel == channel)
        #expect(app.activeFeedSource == .channel(channel))

        let store = app.feedStore(for: try #require(app.activeFeedSource))
        await store.loadIfNeeded(using: service)
        #expect(store.items == [channelVideo])
    }

    @Test("Cancelled playlist thumbnail request can be retried and clears circular continuation tokens without hiding fresh tokens")
    func cancelledThumbnailRetryAndCircularPaginationTokens() async throws {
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

        let playlist = PlaylistSummary(id: "PL_RETRY", title: "Retry List")
        let cover = URL(string: "https://example.invalid/cover.jpg")!
        let gate = AsyncGate()
        await service.setPlaylistsHandler { [playlist] in [playlist] }
        await app.refreshPlaylists()
        await service.setPlaylistThumbnailHandler { _ in
            await gate.arriveAndWaitForRelease()
            return cover
        }
        let firstTask = Task { await app.loadLatestThumbnailIfNeeded(for: playlist) }
        await gate.waitUntilArrived()
        firstTask.cancel()
        await gate.release()
        await firstTask.value

        await app.loadLatestThumbnailIfNeeded(for: playlist)
        #expect(app.userPlaylists.first?.thumbnailURL == cover)

        // Circular token stops pagination.
        let home = app.feedStore(for: .home)
        let video = VideoItem(id: "CIRC_1", title: "Circular", channelName: "Ch")
        await service.setHomeHandler { _ in FeedPage(items: [video], continuation: "same") }
        await home.refresh(using: service)
        await home.loadMore(using: service)
        #expect(home.continuation == nil)

        // Distinct continuation after consecutive empty/filtered pages stays available.
        let history = app.feedStore(for: .history)
        await service.setHistoryHandler { token in
            switch token {
            case nil: return FeedPage(items: [video], continuation: "e1")
            case "e1": return FeedPage(items: [], continuation: "e2")
            case "e2": return FeedPage(items: [], continuation: "e3")
            case "e3": return FeedPage(items: [], continuation: "e4")
            case "e4": return FeedPage(items: [], continuation: "e5")
            case "e5": return FeedPage(items: [], continuation: "fresh_next")
            default: return FeedPage(items: [])
            }
        }
        await history.refresh(using: service)
        await history.loadMore(using: service)
        #expect(history.continuation == "fresh_next")
    }

    @Test("Error alert alongside empty contents preserves existing Watch Later items and IDs")
    func errorAlertWithContentsPreservesWatchLater() async throws {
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
        let feed = app.feedStore(for: .watchLater)
        let video = VideoItem(id: "WL_ALERT", title: "Saved", channelName: "Ch")
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [video]) }
        await feed.refresh(using: service)
        try #require(app.isVideoInWatchLater(video.id))

        await service.setPlaylistFeedHandler { _, _ in
            let json = #"""
            {
              "alerts": [{"alertRenderer":{"type":"ERROR","text":{"simpleText":"Unable to load playlist"}}}],
              "contents": {"twoColumnBrowseResultsRenderer":{"tabs":[]}}
            }
            """#
            return try InnerTubeParsers.parseFeed(data: Data(json.utf8), allowShelfSections: true)
        }
        await feed.refresh(using: service)
        #expect(feed.items == [video])
        #expect(app.isVideoInWatchLater(video.id))
        #expect(feed.refreshErrorMessage != nil)
    }

    @Test("Failed WatchStore reload leaves active initial and pagination comments loads unlocked")
    func failedReloadDoesNotLockInitialOrMoreComments() async throws {
        let service = MockInnerTubeService()
        let video = VideoItem(id: "CMT_LOCK", title: "Alpha", channelName: "One")
        let store = WatchStore(video: video)
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "Alpha", channelName: "One", commentsContinuation: "first")
        }
        await store.loadDetails(using: service)

        // 1. Initial comments load active while reload fails.
        let initialGate = AsyncGate()
        await service.setCommentsHandler { token in
            if token == "first" {
                await initialGate.arriveAndWaitForRelease()
                return CommentsPage(
                    items: [CommentItem(id: "c1", authorName: "X", publishedText: "", contentText: "Hello")],
                    continuation: "next"
                )
            }
            return CommentsPage(items: [])
        }
        let initialTask = Task { await store.loadInitialCommentsIfNeeded(using: service) }
        await initialGate.waitUntilArrived()
        await service.setWatchDetailsHandler { _ in throw URLError(.notConnectedToInternet) }
        await store.reload(using: service)
        await initialGate.release()
        await initialTask.value
        try #require(store.detailsError != nil)
        #expect(!store.isLoadingComments)
        #expect(store.comments.count == 1)

        // 2. loadMoreComments active while reload fails.
        let moreGate = AsyncGate()
        await service.setCommentsHandler { token in
            await moreGate.arriveAndWaitForRelease()
            return CommentsPage(items: [CommentItem(id: token, authorName: "Y", publishedText: "", contentText: "More")])
        }
        let moreTask = Task { await store.loadMoreComments(using: service) }
        await moreGate.waitUntilArrived()
        await store.reload(using: service)
        await moreGate.release()
        await moreTask.value
        #expect(!store.isLoadingMoreComments)
        #expect(store.comments.count == 2)
    }

    @Test("Watch Later removal between pages stays excluded across stale continuation pages and late sidebar reads")
    func watchLaterBetweenPageRemovalAndLateSidebarOrdering() async throws {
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
        let feed = app.feedStore(for: .watchLater)
        let old = VideoItem(id: "WL_OLD", title: "Old", channelName: "Ch", channelId: "C1")
        let first = VideoItem(id: "WL_FIRST", title: "First", channelName: "Ch", channelId: "C2")
        let last = VideoItem(id: "WL_LAST", title: "Last", channelName: "Ch", channelId: "C3")

        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [old]) }
        await feed.refresh(using: service)
        app.openVideo(old)
        let store = app.watchStore(for: try #require(app.activeVideoTab))
        try #require(store.isSavedToWatchLater)

        await service.setPlaylistFeedHandler { _, token in
            switch token {
            case nil: return FeedPage(items: [first], continuation: "p2")
            case "p2": return FeedPage(items: [old], continuation: "p3")
            default: return FeedPage(items: [last])
            }
        }
        await feed.refresh(using: service)
        await store.toggleWatchLater(using: service)
        try #require(!app.isVideoInWatchLater(old.id))

        await feed.loadMore(using: service)
        #expect(!feed.items.contains(old))
        #expect(!app.isVideoInWatchLater(old.id))
        #expect(!store.isSavedToWatchLater)

        if feed.continuation != nil {
            await feed.loadMore(using: service)
        }
        try #require(feed.continuation == nil)
        #expect(feed.items == [first, last])
        #expect(!app.isVideoInWatchLater(old.id))
        #expect(!store.isSavedToWatchLater)

        // Late sidebar WL read started before a newer WL feed refresh must not overwrite newer WL IDs.
        let gate = AsyncGate()
        await service.setPlaylistFeedHandler { _, _ in
            await gate.arriveAndWaitForRelease()
            return FeedPage(items: [])
        }
        let slowSidebar = Task { await app.loadSidebarMetadata() }
        await gate.waitUntilArrived()
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [first]) }
        await feed.refresh(using: service, force: true)
        try #require(app.isVideoInWatchLater(first.id))
        await gate.release()
        await slowSidebar.value
        #expect(app.isVideoInWatchLater(first.id))
    }

    @Test("Subscription sync survives concurrent tab failure and slow sidebar reconciles both subscribe and unsubscribe")
    func concurrentTabSubscriptionAndChannelReconciliation() async throws {
        actor DelayedFailSubService: InnerTubeService {
            let gate = AsyncGate()
            func setSubscription(channelId: String, subscribe: Bool) async throws {
                await gate.arriveAndWaitForRelease()
                throw URLError(.timedOut)
            }
            func setLikeStatus(videoId: String, liked: Bool) async throws {}
            func editWatchLater(videoId: String, add: Bool) async throws {}
            func fetchWatchDetails(videoId: String) async throws -> WatchDetails {
                WatchDetails(videoId: videoId, title: videoId, channelName: "One")
            }
            func updateCredentials(_ newCredentials: AuthCredentials) async {}
            func bootstrapClientContext() async {}
            func fetchHome(continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchSubscriptionsFeed(continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchSubscribedChannels() async throws -> [ChannelSummary] { [] }
            func fetchChannelVideos(channelId: String, continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchHistory(continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchPlaylist(playlistId: String, continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchUserPlaylists() async throws -> [PlaylistSummary] { [] }
            func fetchPlaylistLatestThumbnail(playlistId: String) async throws -> URL? { nil }
            func fetchAccountInfo() async throws -> AccountInfo { AccountInfo() }
            func searchVideos(query: String, continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchComments(continuation: String) async throws -> CommentsPage { CommentsPage(items: []) }
        }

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

        let channel1 = ChannelSummary(id: "C_SYNC_1", title: "Channel One")
        let channel2 = ChannelSummary(id: "C_SYNC_2", title: "Channel Two")
        let t1 = app.openVideoInBackgroundTab(VideoItem(id: "S1", title: "S1", channelName: "Channel One", channelId: channel1.id))
        let t2 = app.openVideoInBackgroundTab(VideoItem(id: "S2", title: "S2", channelName: "Channel One", channelId: channel1.id))
        let t3 = app.openVideoInBackgroundTab(VideoItem(id: "S3", title: "S3", channelName: "Channel Two", channelId: channel2.id))
        let store1 = app.watchStore(for: t1)
        let store2 = app.watchStore(for: t2)
        let store3 = app.watchStore(for: t3)
        await service.setWatchDetailsHandler { id in
            if id == "S3" {
                return WatchDetails(videoId: id, title: "S3", channelName: "Channel Two", channelId: channel2.id, isSubscribed: false)
            }
            return WatchDetails(videoId: id, title: id, channelName: "Channel One", channelId: channel1.id, isSubscribed: false)
        }
        await store1.loadDetails(using: service)
        await store2.loadDetails(using: service)
        await store3.loadDetails(using: service)

        // 1. First tab subscribe fails after second tab confirms subscribe -> both end subscribed.
        let delayedFail = DelayedFailSubService()
        let pendingFirst = Task { await store1.toggleSubscribe(using: delayedFail) }
        await delayedFail.gate.waitUntilArrived()
        await store2.toggleSubscribe(using: service)
        await delayedFail.gate.release()
        await pendingFirst.value
        #expect(store2.isSubscribed)
        #expect(store1.isSubscribed)

        // 2. Slow sidebar returning [channel1] cannot undo unsubscribe(channel1) or lose subscribe(channel2).
        let channelGate = AsyncGate()
        await service.setChannelsHandler {
            await channelGate.arriveAndWaitForRelease()
            return [channel1]
        }
        let sidebarTask = Task { await app.loadSidebarMetadata(force: true) }
        await channelGate.waitUntilArrived()
        await store2.toggleSubscribe(using: service) // unsubscribe C_SYNC_1
        await store3.toggleSubscribe(using: service) // subscribe C_SYNC_2
        #expect(!app.subscribedChannels.contains(channel1))
        #expect(app.subscribedChannels.contains(where: { $0.id == channel2.id }))
        await channelGate.release()
        await sidebarTask.value
        #expect(!app.subscribedChannels.contains(where: { $0.id == channel1.id }))
        #expect(app.subscribedChannels.contains(where: { $0.id == channel2.id }))
    }

    @Test("Reappearing playlist card awaiting unwinding cancelled fetch receives its cover URL")
    func reappearingPlaylistCardWhileUnwindingCancellationLoadsCover() async throws {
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
        let playlist = PlaylistSummary(id: "PL_REAPPEAR", title: "Favorites")
        let cover = URL(string: "https://example.invalid/reappear.jpg")!
        let gate = AsyncGate()
        await service.setPlaylistsHandler { [playlist] in [playlist] }
        await app.refreshPlaylists()
        await service.setPlaylistThumbnailHandler { _ in
            await gate.arriveAndWaitForRelease()
            return cover
        }
        let first = Task { await app.loadLatestThumbnailIfNeeded(for: playlist) }
        await gate.waitUntilArrived()
        first.cancel()
        await service.setPlaylistThumbnailHandler { _ in cover }
        let releaseTask = Task { @MainActor in await gate.release() }
        await app.loadLatestThumbnailIfNeeded(for: playlist)
        await releaseTask.value
        await first.value
        #expect(app.userPlaylists.first?.thumbnailURL == cover)
    }

    @Test("Partial sidebar Watch Later read between feed pages still indexes page 2 items")
    func partialSidebarWatchLaterReadBetweenPagesStillIndexesSecondPage() async throws {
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

        let v1 = VideoItem(id: "WL-P1-VID", title: "Page 1 Video", channelName: "Ch1")
        let v2 = VideoItem(id: "WL-P2-VID", title: "Page 2 Video", channelName: "Ch2")

        await service.setPlaylistFeedHandler { playlistId, continuation in
            #expect(playlistId == "WL")
            if continuation == "WL-P2" {
                return FeedPage(items: [v2], continuation: nil)
            }
            return FeedPage(items: [v1], continuation: "WL-P2")
        }

        let wlFeed = app.feedStore(for: .watchLater)
        await wlFeed.refresh(using: service)
        #expect(wlFeed.items == [v1])
        #expect(wlFeed.continuation == "WL-P2")
        #expect(app.isVideoInWatchLater(v1.id))

        await service.setPlaylistFeedHandler { _, continuation in
            if continuation == "WL-P2" {
                return FeedPage(items: [v2], continuation: nil)
            }
            return FeedPage(items: [v1], continuation: "SIDEBAR-P2")
        }
        await app.loadSidebarMetadata(force: true)

        await wlFeed.loadMore(using: service)
        #expect(wlFeed.items == [v1, v2])
        #expect(wlFeed.continuation == nil)
        #expect(app.isVideoInWatchLater(v2.id))

        let store2 = app.makeWatchStore(for: v2)
        #expect(store2.isSavedToWatchLater)
        await store2.toggleWatchLater(using: service)
        #expect(!store2.isSavedToWatchLater)
        #expect(!app.isVideoInWatchLater(v2.id))
        let wlActions = await service.watchLaterActions
        #expect(wlActions.last?.videoId == v2.id)
        #expect(wlActions.last?.add == false)
    }

    @Test("Complete sidebar Watch Later read protects existing grid from slower older refresh")
    func completeSidebarWatchLaterReadProtectsGridFromStaleSlowRefresh() async throws {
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

        let existingVideo = VideoItem(id: "WL-EXISTING", title: "Existing", channelName: "Ch1")
        let sidebarVideo = VideoItem(id: "WL-SIDEBAR", title: "Sidebar New", channelName: "Ch2")

        let wlFeed = app.feedStore(for: .watchLater)
        await service.setPlaylistFeedHandler { _, _ in
            FeedPage(items: [existingVideo], continuation: "NEXT-PAGE")
        }
        await wlFeed.refresh(using: service)
        let refreshedAtBefore = wlFeed.lastRefreshedAt
        try #require(refreshedAtBefore != nil)

        let slowGate = AsyncGate()
        await service.setPlaylistFeedHandler { _, _ in
            await slowGate.arriveAndWaitForRelease()
            return FeedPage(items: [], continuation: nil)
        }
        let slowRefresh = Task { await wlFeed.refresh(using: service, force: true) }
        await slowGate.waitUntilArrived()

        await service.setPlaylistFeedHandler { _, _ in
            FeedPage(items: [sidebarVideo], continuation: nil)
        }
        await app.loadSidebarMetadata(force: true)
        #expect(app.isVideoInWatchLater(sidebarVideo.id))

        await slowGate.release()
        await slowRefresh.value

        #expect(wlFeed.items == [existingVideo])
        #expect(wlFeed.continuation == "NEXT-PAGE")
        #expect(wlFeed.lastRefreshedAt == refreshedAtBefore)
        #expect(app.isVideoInWatchLater(sidebarVideo.id))

        // The next read must consume the newer complete page, not retry the stale token.
        let reads = await service.fetchedPlaylistFeedIDs.count
        await wlFeed.loadMore(using: service)
        #expect(wlFeed.items == [sidebarVideo])
        #expect(wlFeed.continuation == nil)
        #expect(await service.fetchedPlaylistFeedIDs.count == reads)
    }

    @Test("Failed force refresh preserves removal filters and read sequence for retained continuation")
    func failedForceRefreshPreservesRemovalFiltersForRetainedContinuation() async throws {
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

        let v1 = VideoItem(id: "FR-V1", title: "V1", channelName: "Ch")
        let v2 = VideoItem(id: "FR-V2", title: "V2", channelName: "Ch")
        let locallyRemoved = VideoItem(id: "FR-LOCAL-DEL", title: "Local Del", channelName: "Ch")
        let externallyRemoved = VideoItem(id: "FR-EXT-DEL", title: "Ext Del", channelName: "Ch")
        let vKeep = VideoItem(id: "FR-KEEP", title: "Keep", channelName: "Ch")

        let wlFeed = app.feedStore(for: .watchLater)
        await service.setPlaylistFeedHandler { _, continuation in
            if continuation == "P2" {
                return FeedPage(items: [locallyRemoved, externallyRemoved, vKeep], continuation: nil)
            }
            return FeedPage(items: [v1, v2], continuation: "P2")
        }
        await wlFeed.refresh(using: service)
        wlFeed.removeVideo(id: locallyRemoved.id)
        app.updateWatchLaterStatus(videoId: externallyRemoved.id, saved: false)

        await service.setPlaylistFeedHandler { _, continuation in
            if continuation == "P2" {
                return FeedPage(items: [locallyRemoved, externallyRemoved, vKeep], continuation: nil)
            }
            throw URLError(.timedOut)
        }
        await wlFeed.refresh(using: service, force: true)
        #expect(wlFeed.items == [v1, v2])
        #expect(wlFeed.continuation == "P2")

        await wlFeed.loadMore(using: service)
        #expect(wlFeed.items == [v1, v2, vKeep])
        #expect(!wlFeed.items.contains(locallyRemoved))
        #expect(!wlFeed.items.contains(externallyRemoved))
        #expect(app.isVideoInWatchLater(vKeep.id))
        #expect(!app.isVideoInWatchLater(externallyRemoved.id))
    }

    @Test("Retry of failed loadMore finishes full multi-page reconciliation")
    func retryOfFailedLoadMoreCompletesMultiPageReconciliation() async throws {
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

        let v1 = VideoItem(id: "RM-V1", title: "V1", channelName: "Ch")
        let v2 = VideoItem(id: "RM-V2", title: "V2", channelName: "Ch")
        let stale = VideoItem(id: "RM-STALE", title: "Stale", channelName: "Ch")

        await service.setPlaylistFeedHandler { _, _ in
            FeedPage(items: [v1, stale], continuation: nil)
        }
        await app.loadSidebarMetadata(force: true)
        try #require(app.isVideoInWatchLater(stale.id))

        let wlFeed = app.feedStore(for: .watchLater)
        await service.setPlaylistFeedHandler { _, continuation in
            if continuation == "P2" {
                throw URLError(.networkConnectionLost)
            }
            return FeedPage(items: [v1], continuation: "P2")
        }
        await wlFeed.refresh(using: service)
        #expect(app.isVideoInWatchLater(stale.id))

        await wlFeed.loadMore(using: service)
        #expect(wlFeed.continuation == "P2")
        #expect(app.isVideoInWatchLater(stale.id))

        await service.setPlaylistFeedHandler { _, continuation in
            if continuation == "P2" {
                return FeedPage(items: [v2], continuation: nil)
            }
            return FeedPage(items: [v1], continuation: "P2")
        }
        await wlFeed.loadMore(using: service)
        #expect(wlFeed.items == [v1, v2])
        #expect(wlFeed.continuation == nil)
        #expect(app.isVideoInWatchLater(v1.id))
        #expect(app.isVideoInWatchLater(v2.id))
        #expect(!app.isVideoInWatchLater(stale.id))
    }

    @Test("Delayed subscribe confirmation in Tab 1 cannot replay over newer subscribe+unsubscribe in Tab 2")
    func delayedSubscribeConfirmationCannotReplayOverNewerTabUnsubscribe() async throws {
        actor DelayedSuccessSubService: InnerTubeService {
            let gate = AsyncGate()
            func setSubscription(channelId: String, subscribe: Bool) async throws {
                await gate.arriveAndWaitForRelease()
            }
            func setLikeStatus(videoId: String, liked: Bool) async throws {}
            func editWatchLater(videoId: String, add: Bool) async throws {}
            func fetchWatchDetails(videoId: String) async throws -> WatchDetails {
                WatchDetails(videoId: videoId, title: videoId, channelName: "One")
            }
            func updateCredentials(_ newCredentials: AuthCredentials) async {}
            func bootstrapClientContext() async {}
            func fetchHome(continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchSubscriptionsFeed(continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchSubscribedChannels() async throws -> [ChannelSummary] { [] }
            func fetchChannelVideos(channelId: String, continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchHistory(continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchPlaylist(playlistId: String, continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchUserPlaylists() async throws -> [PlaylistSummary] { [] }
            func fetchPlaylistLatestThumbnail(playlistId: String) async throws -> URL? { nil }
            func fetchAccountInfo() async throws -> AccountInfo { AccountInfo() }
            func searchVideos(query: String, continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
            func fetchComments(continuation: String) async throws -> CommentsPage { CommentsPage(items: []) }
        }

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

        let channelId = "C_RACE_1"
        let t1 = app.openVideoInBackgroundTab(VideoItem(id: "RS1", title: "RS1", channelName: "Channel One", channelId: channelId))
        let t2 = app.openVideoInBackgroundTab(VideoItem(id: "RS2", title: "RS2", channelName: "Channel One", channelId: channelId))
        let store1 = app.watchStore(for: t1)
        let store2 = app.watchStore(for: t2)

        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: id, channelName: "Channel One", channelId: channelId, isSubscribed: false)
        }
        await store1.loadDetails(using: service)
        await store2.loadDetails(using: service)

        let delayedSuccess = DelayedSuccessSubService()
        let pendingTab1 = Task { await store1.toggleSubscribe(using: delayedSuccess) }
        await delayedSuccess.gate.waitUntilArrived()

        await store2.toggleSubscribe(using: service)
        #expect(store2.isSubscribed)
        #expect(app.subscribedChannels.contains(where: { $0.id == channelId }))

        await store2.toggleSubscribe(using: service)
        #expect(!store2.isSubscribed)
        #expect(!app.subscribedChannels.contains(where: { $0.id == channelId }))

        await delayedSuccess.gate.release()
        await pendingTab1.value

        #expect(!app.subscribedChannels.contains(where: { $0.id == channelId }))
        #expect(!store2.isSubscribed)
        #expect(!store1.isSubscribed)
    }
}
