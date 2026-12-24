import Foundation
import Testing
import WebKit
@testable import VelaCore
@testable import VelaState
@testable import VelaPlayback

@Suite @MainActor
struct AccountLibraryIntegrationTests {
    private let service = MockInnerTubeService()
    private let engine = MockPlaybackEngine()
    private let a = VideoItem(id: "A", title: "Alpha", channelName: "One", channelId: "UC1")
    private let b = VideoItem(id: "B", title: "Beta", channelName: "One", channelId: "UC1")
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    private func makeApp() -> AppState {
        let snapshots = SnapshotCache(directory: root.appendingPathComponent("cache"))
        let thumbs = ThumbnailPipeline(diskDirectory: root.appendingPathComponent("images"))
        return AppState(innerTube: service, playerEngine: engine,
            auth: MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs),
            snapshotCache: snapshots, thumbnailPipeline: thumbs)
    }

    // The first tab plays A. Autoplay changes it to B while B is already open.
    private func twoTabsForB(_ app: AppState) throws -> (WatchStore, WatchStore) {
        app.openVideo(a)
        let first = app.watchStore(for: try #require(app.activeVideoTab))
        let second = app.watchStore(for: app.openVideoInBackgroundTab(b))
        engine.currentVideoId = b.id
        engine.currentTitle = b.title
        app.selectBrowseTab()
        try #require(app.openVideoTabs.map(\.video.id) == ["B", "B"])
        try #require(first.activeVideoId == "B" && second.activeVideoId == "B")
        return (first, second)
    }

    @Test(arguments: [true, false], [true, false])
    func oppositeDetailsAcrossTabs(newValue: Bool, newerFinishesFirst: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let (first, second) = try twoTabsForB(app)
        let older = AsyncGate()
        let newer = AsyncGate()
        await service.setWatchDetailsHandler { id in
            await older.arriveAndWaitForRelease()
            return WatchDetails(videoId: id, title: id, channelName: "One", channelId: "UC1",
                                isSubscribed: !newValue, isLiked: !newValue, isSavedToWatchLater: !newValue)
        }
        let task1 = Task { await first.loadDetails(using: service) }
        await older.waitUntilArrived()
        await service.setWatchDetailsHandler { id in
            await newer.arriveAndWaitForRelease()
            return WatchDetails(videoId: id, title: id, channelName: "One", channelId: "UC1",
                                isSubscribed: newValue, isLiked: newValue, isSavedToWatchLater: newValue)
        }
        let task2 = Task { await second.loadDetails(using: service) }
        await newer.waitUntilArrived()
        if newerFinishesFirst {
            await newer.release()
            await task2.value
            await older.release()
            await task1.value
        } else {
            await older.release()
            await task1.value
            await newer.release()
            await task2.value
        }
        for tab in [first, second] {
            #expect(tab.isSavedToWatchLater == newValue)
            #expect(tab.isSubscribed == newValue)
            #expect(tab.isLiked == newValue)
        }
        #expect(app.isVideoInWatchLater("B") == newValue)
        #expect(app.subscribedChannels.contains(where: { $0.id == "UC1" }) == newValue)
        await first.toggleWatchLater(using: service)
        await first.toggleLike(using: service)
        await first.toggleSubscribe(using: service)
        #expect(await service.watchLaterActions.map(\.add) == [!newValue])
        #expect(await service.likedActions.map(\.liked) == [!newValue])
        #expect(await service.subscriptionActions.map(\.subscribe) == [!newValue])
        #expect(second.isSavedToWatchLater != newValue)
        #expect(second.isLiked != newValue)
        #expect(second.isSubscribed != newValue)
    }

    @Test func switchingAccountsDiscardsAllPendingDetails() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshots = SnapshotCache(directory: root.appendingPathComponent("cache"))
        let thumbs = ThumbnailPipeline(diskDirectory: root.appendingPathComponent("images"))
        let auth = MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let app = AppState(innerTube: service, playerEngine: engine, auth: auth,
                           snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let old = app.watchStore(for: app.openVideoInBackgroundTab(a))
        let gate = AsyncGate()
        await service.setWatchDetailsHandler { id in
            await gate.arriveAndWaitForRelease()
            return WatchDetails(videoId: id, title: id, channelName: "One", channelId: "UC1",
                                isSubscribed: true, isLiked: true, isSavedToWatchLater: true)
        }
        let loading = Task { await old.loadDetails(using: service) }
        await gate.waitUntilArrived()
        auth.credentials = AuthCredentials(cookieHeader: "SAPISID=next", sapisid: "next")
        await app.onAuthenticated()
        let fresh = app.watchStore(for: app.openVideoInBackgroundTab(a))
        await gate.release()
        await loading.value
        #expect(!fresh.isLiked && !fresh.isSubscribed && !fresh.isSavedToWatchLater)
        #expect(app.subscribedChannels.isEmpty && app.watchLaterVideoIDs.isEmpty)
        await fresh.toggleLike(using: service)
        #expect(fresh.isLiked && !old.isLiked)
    }

    @Test(arguments: [true, false])
    func onlyLatestLikedReadUpdatesBothViews(pageIsNewer: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let watch = app.watchStore(for: app.openVideoInBackgroundTab(a))
        let feed = app.feedStore(for: .liked)
        let gate = AsyncGate()
        let item = a
        await service.setPlaylistFeedHandler { _, _ in
            if !pageIsNewer { await gate.arriveAndWaitForRelease() }
            return FeedPage(items: [item])
        }
        await service.setWatchDetailsHandler { id in
            if pageIsNewer { await gate.arriveAndWaitForRelease() }
            return WatchDetails(videoId: id, title: id, channelName: "One", isLiked: false)
        }
        let stale = Task {
            if pageIsNewer { await watch.loadDetails(using: service) }
            else { await feed.refresh(using: service) }
        }
        await gate.waitUntilArrived()
        if pageIsNewer { await feed.refresh(using: service) }
        else { await watch.loadDetails(using: service) }
        await gate.release()
        await stale.value
        #expect(watch.isLiked == pageIsNewer)
        #expect(feed.items.contains(item) == pageIsNewer)
    }

    @Test(arguments: [FeedSource.watchLater, .liked])
    func unchangedPositiveDetailsKeepRowThroughOlderEmptyPage(source: FeedSource) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let feed = app.feedStore(for: source)
        let item = a
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [item]) }
        await feed.refresh(using: service)
        let watch = app.watchStore(for: app.openVideoInBackgroundTab(a))
        let gate = AsyncGate()
        await service.setPlaylistFeedHandler { _, _ in
            await gate.arriveAndWaitForRelease()
            return FeedPage(items: [])
        }
        let loading = Task { await feed.refresh(using: service) }
        await gate.waitUntilArrived()
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: id, channelName: "One",
                         isLiked: source == .liked, isSavedToWatchLater: source == .watchLater)
        }
        await watch.loadDetails(using: service)
        await gate.release()
        await loading.value
        #expect(feed.items == [item])
        #expect(source == .liked ? watch.isLiked : watch.isSavedToWatchLater)
        // An empty response from a genuinely newer refresh can remove the row.
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: []) }
        await feed.refresh(using: service)
        #expect(feed.items.isEmpty && !watch.isLiked && !watch.isSavedToWatchLater)
    }

    @Test func newerUnchangedDetailsProtectBothTabs() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let (first, second) = try twoTabsForB(app)
        let gate = AsyncGate()
        await service.setWatchDetailsHandler { id in
            await gate.arriveAndWaitForRelease()
            return WatchDetails(videoId: id, title: "B", channelName: "One", isSavedToWatchLater: true)
        }
        let pending = Task { await first.loadDetails(using: service) }
        await gate.waitUntilArrived()
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "B", channelName: "One", isSavedToWatchLater: false)
        }
        await second.loadDetails(using: service)
        await gate.release()
        await pending.value
        let state = [first.isSavedToWatchLater, second.isSavedToWatchLater, app.isVideoInWatchLater("B")]
        #expect(state == [false, false, false])
        await first.toggleWatchLater(using: service)
        let sent = await service.watchLaterActions.map(\.add)
        #expect(sent == [true])
    }

    @Test func likeAfterAutoplayReachesOtherTabForSameVideo() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let (first, second) = try twoTabsForB(app)
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "B", channelName: "One", isLiked: false)
        }
        await first.loadDetails(using: service)
        await second.loadDetails(using: service)
        await first.toggleLike(using: service)
        let state = [first.isLiked, second.isLiked]
        #expect(state == [true, true])
        await second.toggleLike(using: service)
        let sent = await service.likedActions.map(\.liked)
        #expect(sent == [true, false])
    }

    @Test func unrelatedRendererCannotFlipExistingSubscription() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let watch = app.watchStore(for: app.openVideoInBackgroundTab(a))
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "A", channelName: "One", channelId: "UC1", isSubscribed: false)
        }
        await watch.loadDetails(using: service)
        try #require(!watch.isSubscribed)
        let data = Data(#"""
        {"contents":{"twoColumnBrowseResultsRenderer":{
          "tabs":[{"tabRenderer":{"selected":true,"content":{"sectionListRenderer":{"contents":[]}}}}],
          "secondaryContents":{"channelRenderer":{"channelId":"UC1","title":{"simpleText":"One"},
            "subscribeButton":{"subscribeButtonRenderer":{"channelId":"UC1","subscribed":false}}}}
        }}}
        """#.utf8)
        await service.setChannelsHandler {
            InnerTubeParsers.parseSubscribedChannels(guideData: nil, channelsBrowseData: data)
        }
        await app.loadSidebarMetadata(force: true)
        let shown = watch.isSubscribed
        #expect(!shown)
        await watch.toggleSubscribe(using: service)
        let sent = await service.subscriptionActions.map(\.subscribe)
        #expect(sent == [true])
    }

    @Test func unrelatedSubscriptionButtonCannotChangeAnotherTab() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let watch = app.watchStore(for: app.openVideoInBackgroundTab(a))
        let other = app.watchStore(for: app.openVideoInBackgroundTab(b))
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "A", channelName: "One", channelId: "UC1", isSubscribed: false)
        }
        await watch.loadDetails(using: service)
        try #require(!watch.isSubscribed)
        let data = Data(#"""
        {"contents":{"twoColumnWatchNextResults":{"results":{"results":{"contents":[
          {"videoPrimaryInfoRenderer":{"title":{"simpleText":"B"}}},
          {"videoSecondaryInfoRenderer":{
            "owner":{"videoOwnerRenderer":{"title":{"simpleText":"One"},"navigationEndpoint":{"browseEndpoint":{"browseId":"UC1"}}}},
            "subscribeButton":{"subscribeButtonRenderer":{"channelId":"UC2","subscribed":true}}
          }}
        ]}}}}}
        """#.utf8)
        await service.setWatchDetailsHandler { id in try InnerTubeParsers.parseWatchDetails(videoId: id, data: data) }
        await other.loadDetails(using: service)
        try #require(other.details?.channelId == "UC1")
        let firstTab = watch.isSubscribed
        #expect(!firstTab)
        await watch.toggleSubscribe(using: service)
        let sent = await service.subscriptionActions.map(\.subscribe)
        #expect(sent == [true])
    }

    @Test func latestChannelObservationWinsWhenIDArrivesLate() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let item = VideoItem(id: "unknown", title: "Unknown", channelName: "")
        let unknown = app.watchStore(for: app.openVideoInBackgroundTab(item))
        let known = app.watchStore(for: app.openVideoInBackgroundTab(b))
        let gate = AsyncGate()
        await service.setWatchDetailsHandler { id in
            await gate.arriveAndWaitForRelease()
            return WatchDetails(videoId: id, title: id, channelName: "One", channelId: "UC1", isSubscribed: false)
        }
        let old = Task { await unknown.loadDetails(using: service) }
        await gate.waitUntilArrived()
        await known.toggleSubscribe(using: service)
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: id, channelName: "One", channelId: "UC1", isSubscribed: false)
        }
        await known.loadDetails(using: service)
        await gate.release()
        await old.value
        let states = [unknown.isSubscribed, known.isSubscribed]
        #expect(states == [false, false])
        await unknown.toggleSubscribe(using: service)
        let sent = await service.subscriptionActions.map(\.subscribe)
        #expect(sent == [true, true])
    }

    @Test func staleSidebarDoesNotReinsertUnsubscribedChannelInStrip() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let gate = AsyncGate()
        await service.setChannelsHandler {
            await gate.arriveAndWaitForRelease()
            return [ChannelSummary(id: "UC1", title: "One")]
        }
        let earlier = Task { await app.loadSidebarMetadata(force: true) }
        await gate.waitUntilArrived()
        let watch = app.watchStore(for: app.openVideoInBackgroundTab(a))
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "A", channelName: "One", channelId: "UC1", isSubscribed: false)
        }
        await watch.loadDetails(using: service)
        await gate.release()
        await earlier.value
        try #require(!watch.isSubscribed)
        let strip = app.subscribedChannels.map(\.id)
        #expect(!strip.contains("UC1"))
    }

    @Test func retryMustInvalidateRepliesStartedAfterRefreshFailed() async throws {
        let watch = WatchStore(video: a)
        let old = CommentItem(id: "p", authorName: "A", publishedText: "", contentText: "Before", repliesContinuation: "old-r")
        let edited = CommentItem(id: "p", authorName: "A", publishedText: "", contentText: "Edited", repliesContinuation: "new-r")
        let obsolete = CommentItem(id: "gone", authorName: "B", publishedText: "", contentText: "Obsolete")
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "Video", channelName: "One", commentsContinuation: "first")
        }
        await service.setCommentsHandler { _ in CommentsPage(items: [old]) }
        await watch.loadDetails(using: service)
        await watch.loadInitialCommentsIfNeeded(using: service)
        await service.setCommentsHandler { _ in throw URLError(.timedOut) }
        await watch.reload(using: service)
        try #require(watch.commentsError != nil)
        try #require(watch.comments == [old])
        let gate = AsyncGate()
        await service.setCommentsHandler { token in
            if token == "old-r" {
                await gate.arriveAndWaitForRelease()
                return CommentsPage(items: [obsolete])
            }
            return CommentsPage(items: [edited])
        }
        let pending = Task { await watch.toggleReplies(for: old, using: service) }
        await gate.waitUntilArrived()
        await watch.loadMoreComments(using: service)
        let loadingAfterReplace = watch.loadingRepliesFor.contains("p")
        await gate.release()
        await pending.value
        try #require(watch.comments == [edited] && watch.commentsError == nil)
        let replies = watch.expandedReplies["p"]?.map(\.id)
        #expect(!loadingAfterReplace)
        #expect(replies == nil)
    }

    @Test func noBlankReplyTokenInThread() throws {
        let data = Data(#"""
        {"onResponseReceivedEndpoints":[{"appendContinuationItemsAction":{"continuationItems":[
          {"commentThreadRenderer":{
            "comment":{"commentRenderer":{"commentId":"p","contentText":{"simpleText":"Question"}}},
            "replies":{"commentRepliesRenderer":{"contents":[
              {"continuationItemRenderer":{"continuationEndpoint":{"continuationCommand":{"token":" "}}}},
              {"continuationItemRenderer":{"continuationEndpoint":{"continuationCommand":{"token":"second"}}}}
            ]}}
          }}
        ]}}]}
        """#.utf8)
        let page = try InnerTubeParsers.parseComments(data: data)
        #expect(page.items.first?.repliesContinuation == "second")
    }

    @Test func incompleteThreadCannotProveCommentsEmpty() async throws {
        let watch = WatchStore(video: a)
        let row = CommentItem(id: "p", authorName: "A", publishedText: "", contentText: "Original")
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "Video", channelName: "One", commentsContinuation: "first")
        }
        await service.setCommentsHandler { _ in CommentsPage(items: [row]) }
        await watch.loadDetails(using: service)
        await watch.loadInitialCommentsIfNeeded(using: service)
        try #require(watch.comments == [row])
        let data = Data(#"""
        {"onResponseReceivedEndpoints":[{"appendContinuationItemsAction":{"continuationItems":[
          {"commentThreadRenderer":{"commentViewModel":{"commentViewModel":{"commentKey":"not-in-frameworkUpdates"}}}}
        ]}}]}
        """#.utf8)
        await service.setCommentsHandler { _ in try InnerTubeParsers.parseComments(data: data) }
        await watch.reload(using: service)
        let retained = watch.comments.map(\.id)
        let retry = watch.commentsContinuation
        #expect(retained == ["p"])
        #expect(retry == "first")
    }

    @Test func nullRowCannotConfirmAnEmptyPlaylist() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let item = a
        let feed = app.feedStore(for: .watchLater)
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [item]) }
        await feed.refresh(using: service)
        try #require(app.isVideoInWatchLater("A"))
        await service.setPlaylistFeedHandler { _, _ in
            let data = Data(#"{"contents":{"playlistVideoListRenderer":{"contents":[{"playlistVideoRenderer":null}]}}}"#.utf8)
            return try InnerTubeParsers.parseFeed(data: data, allowShelfSections: true)
        }
        await feed.refresh(using: service)
        let retained = feed.items.map(\.id)
        let saved = app.isVideoInWatchLater("A")
        #expect(retained == ["A"])
        #expect(saved)
    }

    @Test func unrelatedOlderExplicitSubscriptionCannotUndoANewerWrite() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let first = app.watchStore(for: app.openVideoInBackgroundTab(a))
        let second = app.watchStore(for: app.openVideoInBackgroundTab(b))
        let gate = AsyncGate()
        await service.setWatchDetailsHandler { id in
            await gate.arriveAndWaitForRelease()
            return WatchDetails(videoId: id, title: "B", channelName: "One", channelId: "UC1", isSubscribed: false)
        }
        let pending = Task { await second.loadDetails(using: service) }
        await gate.waitUntilArrived()
        await first.toggleSubscribe(using: service)
        await gate.release()
        await pending.value
        #expect(first.isSubscribed && second.isSubscribed)
    }

    @Test func insertionSupersedesOnlyRequestsOlderThanTheEdit() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let feed = app.feedStore(for: .liked)
        let gate = AsyncGate()
        await service.setPlaylistFeedHandler { _, _ in
            await gate.arriveAndWaitForRelease()
            return FeedPage(items: [])
        }
        let old = Task { await feed.refresh(using: service) }
        await gate.waitUntilArrived()
        let watch = app.watchStore(for: app.openVideoInBackgroundTab(a))
        await watch.toggleLike(using: service)
        let item = a
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [item]) }
        // Release the previous response even if the implementation waits for it.
        let unblock = Task { @MainActor in await gate.release() }
        await feed.loadIfNeeded(using: service)
        await unblock.value
        await old.value
        #expect(feed.items == [item] && watch.isLiked)
        #expect(await service.fetchedPlaylistFeedIDs == ["LL", "LL"])
        #expect(!feed.needsRefreshAfterInsertion)
    }

    @Test func likedGridAppearanceDoesNotCancelAlreadyFreshRequest() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let feed = app.feedStore(for: .liked)
        await feed.loadIfNeeded(using: service)
        let tab = app.openVideoInBackgroundTab(a)
        app.selectVideoTab(tab.id)
        let watch = app.watchStore(for: tab)
        await watch.toggleLike(using: service)
        try #require(watch.isLiked)
        let item = a
        let started = AsyncGate()
        await service.setPlaylistFeedHandler { _, _ in
            await started.arriveAndWaitForRelease()
            return FeedPage(items: [item])
        }
        // The destination refresh has already started AFTER the confirmed like.
        // Its first page is still in flight when LibraryFeedView appears.
        // Both revisions must refresh this cached destination. Simulate age > 60s.
        feed.markStale()
        app.handleSidebarDestinationActivated(.liked)
        await started.waitUntilArrived()
        await service.setPlaylistFeedHandler { _, _ in throw URLError(.timedOut) }
        // Release the first response once loadIfNeeded has run to its first
        // suspension point on MainActor. This also allows a future implementation
        // to wait for the pending request without blocking the test.
        let unblock = Task { @MainActor in await started.release() }
        await feed.loadIfNeeded(using: service)
        await unblock.value
        for _ in 0..<200 where feed.isLoading { try await Task.sleep(for: .milliseconds(5)) }
        try #require(!feed.isLoading && app.activeFeedSource == .liked)
        let requests = await service.fetchedPlaylistFeedIDs
        let visible = feed.items.map(\.id)
        #expect(requests == ["LL", "LL"])
        #expect(visible == ["A"])
    }

    @Test func partialSidebarAdditionCannotLeaveCompleteGridUnreachable() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        app.selectedDestination = .watchLater
        let feed = app.feedStore(for: .watchLater)
        let (existing, added) = (b, a)
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [existing]) }
        await feed.loadIfNeeded(using: service)
        try #require(feed.items == [existing] && feed.continuation == nil)
        app.handleSidebarDestinationActivated(.subscriptions)
        await service.setPlaylistFeedHandler { _, token in
            token == nil ? FeedPage(items: [added], continuation: "second") : FeedPage(items: [existing])
        }
        await app.refreshActiveFeed()
        try #require(app.isVideoInWatchLater(added.id))
        app.handleSidebarDestinationActivated(.watchLater)
        await feed.loadIfNeeded(using: service)
        for _ in 0..<40 where !feed.items.contains(added) { try await Task.sleep(for: .milliseconds(5)) }
        let grid = feed.items.map(\.id)
        let cursor = feed.continuation
        #expect(grid.contains("A"))
        #expect(cursor != nil || grid.contains("B"))
        // Confirm that an explicit refresh can indeed load the new item.
        await feed.refresh(using: service, force: true)
        #expect(feed.items == [added])
    }

    @Test func knownLikeSurvivesReopeningFromLikedListWithPartialDetails() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let initial = app.openVideoInBackgroundTab(a)
        let first = app.watchStore(for: initial)
        await first.toggleLike(using: service)
        try #require(first.isLiked)
        app.closeVideoTab(initial.id)
        app.selectedDestination = .liked
        let item = a
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [item]) }
        let feed = app.feedStore(for: .liked)
        await feed.loadIfNeeded(using: service)
        let confirmed = try #require(feed.items.first)
        app.openVideo(confirmed)
        let watch = app.watchStore(for: try #require(app.activeVideoTab))
        await service.setWatchDetailsHandler { id in WatchDetails(videoId: id, title: "Renamed", channelName: "One") }
        await watch.loadDetails(using: service)
        let shown = watch.isLiked
        #expect(shown)
        await watch.toggleLike(using: service)
        let sent = await service.likedActions.map(\.liked)
        #expect(sent == [true, false])
    }

    @Test func positiveWatchLaterChangeProtectsBothTabs() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let (first, second) = try twoTabsForB(app)
        let gate = AsyncGate()
        await service.setWatchDetailsHandler { id in
            await gate.arriveAndWaitForRelease()
            return WatchDetails(videoId: id, title: "B", channelName: "One", isSavedToWatchLater: false)
        }
        let pending = Task { await first.loadDetails(using: service) }
        await gate.waitUntilArrived()
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "B", channelName: "One", isSavedToWatchLater: true)
        }
        await second.loadDetails(using: service)
        await gate.release()
        await pending.value
        let state = [first.isSavedToWatchLater, second.isSavedToWatchLater, app.isVideoInWatchLater("B")]
        #expect(state == [true, true, true])
    }

    @Test func explicitSeekToStartSurvivesReload() throws {
        try checkReload(afterSeekTo: 0)
    }

    @Test func explicitSeekPastFirstSecondSurvivesReload() throws {
        try checkReload(afterSeekTo: 2)
    }

    private func checkReload(afterSeekTo target: Double) throws {
        @MainActor
        final class CancelNavigation: NSObject, WKNavigationDelegate {
            func webView(
                _ webView: WKWebView,
                decidePolicyFor navigationAction: WKNavigationAction,
                decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
            ) {
                decisionHandler(.cancel)
            }
        }
        let delegate = CancelNavigation()
        let player = YouTubeEmbedPlayerEngine()
        player.setAdBlockEnabled(false)
        let view = player.webView
        view.navigationDelegate = delegate
        defer {
            player.stop()
            view.stopLoading()
            withExtendedLifetime(delegate) {}
        }
        let id = "AAA12345678"
        player.load(videoId: id, title: "Offline", channelName: "Channel", startSeconds: 120)
        player.handlePlayerEvent(type: "state", videoId: id, duration: 240, time: 125, stateCode: 1)
        player.seek(to: target)
        player.handlePlayerEvent(type: "timeUpdate", videoId: id, time: target)
        try #require(player.currentTime == target)
        player.reloadCurrentVideoPreservingPosition()
        let restored = player.currentTime
        #expect(restored == target)
    }
}
