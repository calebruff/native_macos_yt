import Foundation
import Testing
@testable import VelaCore
@testable import VelaState
@testable import VelaPlayback

@Suite("Library synchronization and comment recovery") @MainActor
struct LibraryAndCommentSyncTests {
    private let service = MockInnerTubeService()
    private let a = VideoItem(id: "A", title: "Alpha", channelName: "One", channelId: "C1")
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    private func makeApp() -> AppState {
        let snapshots = SnapshotCache(directory: root.appendingPathComponent("cache"))
        let thumbs = ThumbnailPipeline(diskDirectory: root.appendingPathComponent("images"))
        return AppState(innerTube: service, playerEngine: MockPlaybackEngine(),
            auth: MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs),
            snapshotCache: snapshots, thumbnailPipeline: thumbs)
    }

    @Test func earlierDetailsCannotUndoNewerPlaylist() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let feed = app.feedStore(for: .watchLater)
        let store = app.watchStore(for: app.openVideoInBackgroundTab(a))
        let details = AsyncGate()
        let playlist = AsyncGate()
        let item = a
        await service.setWatchDetailsHandler { id in
            await details.arriveAndWaitForRelease()
            return WatchDetails(videoId: id, title: "Old", channelName: "One", isSavedToWatchLater: false)
        }
        await service.setPlaylistFeedHandler { _, _ in
            await playlist.arriveAndWaitForRelease()
            return FeedPage(items: [item])
        }
        let first = Task { await store.loadDetails(using: service) }
        await details.waitUntilArrived()
        let later = Task { await feed.refresh(using: service) }
        await playlist.waitUntilArrived()
        await details.release()
        await first.value
        await playlist.release()
        await later.value
        try #require(feed.lastRefreshedAt != nil && feed.errorMessage == nil)
        #expect(feed.items.map(\.id) == ["A"])
        let saved = [app.isVideoInWatchLater(a.id), store.isSavedToWatchLater]
        #expect(saved == [true, true])
        await store.toggleWatchLater(using: service)
        let actions = await service.watchLaterActions
        #expect(actions.map(\.add) == [false])
    }

    @Test func laterPlaylistFinishingFirstWins() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let store = app.watchStore(for: app.openVideoInBackgroundTab(a))
        let gate = AsyncGate()
        let item = a
        await service.setWatchDetailsHandler { id in
            await gate.arriveAndWaitForRelease()
            return WatchDetails(videoId: id, title: "Old", channelName: "One", isSavedToWatchLater: false)
        }
        let first = Task { await store.loadDetails(using: service) }
        await gate.waitUntilArrived()
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [item]) }
        let feed = app.feedStore(for: .watchLater)
        await feed.refresh(using: service)
        await gate.release()
        await first.value
        #expect(store.isSavedToWatchLater && app.isVideoInWatchLater(a.id))
        #expect(feed.items == [item])
    }

    @Test func titleOnlyReloadCannotReplayOlderSubscription() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        await service.setChannelsHandler { [ChannelSummary(id: "C1", title: "One")] }
        await app.loadSidebarMetadata(force: true)
        let watch = app.watchStore(for: app.openVideoInBackgroundTab(a))
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "A", channelName: "One", channelId: "C1", isSubscribed: false)
        }
        await watch.loadDetails(using: service)
        try #require(!watch.isSubscribed)
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "Updated", channelName: "")
        }
        await watch.reload(using: service)
        try #require(watch.details?.title == "Updated")
        #expect(!watch.isSubscribed)
        await watch.toggleSubscribe(using: service)
        let actions = await service.subscriptionActions
        #expect(actions.map(\.subscribe) == [true])
    }

    @Test func newSidebarMembershipAlsoReachesExistingTabs() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let oldTab = app.openVideoInBackgroundTab(a)
        let old = app.watchStore(for: oldTab)
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "A", channelName: "One", channelId: "C1", isSubscribed: false)
        }
        await old.loadDetails(using: service)
        try #require(!old.isSubscribed)
        await service.setChannelsHandler { [ChannelSummary(id: "C1", title: "One")] }
        app.handleSidebarDestinationActivated(.subscriptions)
        await app.refreshActiveFeed()
        try #require(app.subscribedChannels.contains { $0.id == "C1" })
        let fresh = app.watchStore(for: app.openVideoInBackgroundTab(VideoItem(id: "A2", title: "A2", channelName: "One", channelId: "C1")))
        await service.setWatchDetailsHandler { id in WatchDetails(videoId: id, title: "A2", channelName: "One", channelId: "C1") }
        await fresh.loadDetails(using: service)
        app.selectVideoTab(oldTab.id)
        let tabStates = [fresh.isSubscribed, old.isSubscribed]
        #expect(tabStates == [true, true])
        await old.toggleSubscribe(using: service)
        let actions = await service.subscriptionActions
        #expect(actions.map(\.subscribe) == [false])
    }

    @Test func commentsSurviveFailureOfRefreshedFirstPage() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let watch = app.watchStore(for: app.openVideoInBackgroundTab(a))
        let comment = CommentItem(id: "1", authorName: "N", publishedText: "Today", contentText: "First")
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "A", channelName: "One", commentsContinuation: "start")
        }
        await service.setCommentsHandler { _ in CommentsPage(items: [comment], continuation: "p2") }
        await watch.loadDetails(using: service)
        await watch.loadInitialCommentsIfNeeded(using: service)
        try #require(watch.comments == [comment])
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "A+", channelName: "One", commentsContinuation: "fresh")
        }
        await service.setCommentsHandler { _ in throw URLError(.timedOut) }
        await watch.reload(using: service)
        try #require(watch.details?.title == "A+" && watch.commentsError != nil)
        #expect(watch.comments.map(\.id) == ["1"])
        await service.setCommentsHandler { _ in CommentsPage(items: [comment], continuation: "new-2") }
        await watch.loadMoreComments(using: service)
        #expect(watch.comments == [comment] && watch.commentsContinuation == "new-2")
    }

    @Test func blankCommentsPointerIsNotAvailability() throws {
        let data = Data(#"""
        {"contents":{"twoColumnWatchNextResults":{"results":{"results":{"contents":[
          {"videoPrimaryInfoRenderer":{"title":{"simpleText":"A"}}},
          {"itemSectionRenderer":{"sectionIdentifier":"comment-item-section","contents":[
            {"continuationItemRenderer":{"continuationEndpoint":{"continuationCommand":{"token":" "}}}}
          ]}}
        ]}}}}}
        """#.utf8)
        let details = try InnerTubeParsers.parseWatchDetails(videoId: "A", data: data)
        #expect(details.commentsContinuation == nil)
    }

    @Test func otherVideoKeyDoesNotClearSharedMembership() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        app.updateWatchLaterStatus(videoId: a.id, saved: true)
        let watch = app.watchStore(for: app.openVideoInBackgroundTab(a))
        let payload = Data(#"""
        {"contents":{"twoColumnWatchNextResults":{"results":{"results":{"contents":[
          {"videoPrimaryInfoRenderer":{"title":{"simpleText":"A"},"videoActions":{"menuRenderer":{"topLevelButtons":[
            {"toggleButtonRenderer":{"defaultIcon":{"iconType":"WATCH_LATER"},"watchLaterStatusEntityKey":"other",
             "defaultServiceEndpoint":{"playlistEditEndpoint":{"playlistId":"WL","actions":[{"action":"ACTION_ADD_VIDEO","addedVideoId":"B"}]}}}}
          ]}}}}
        ]}}}},"frameworkUpdates":{"entityBatchUpdate":{"mutations":[
          {"entityKey":"other","payload":{"watchLaterStatusEntity":{"isSaved":false}}}
        ]}}}
        """#.utf8)
        await service.setWatchDetailsHandler { id in try InnerTubeParsers.parseWatchDetails(videoId: id, data: payload) }
        await watch.loadDetails(using: service)
        try #require(watch.details?.title == "A")
        #expect(watch.details?.isSavedToWatchLater == nil)
        let saved = [app.isVideoInWatchLater("A"), watch.isSavedToWatchLater]
        #expect(saved == [true, true])
        await watch.toggleWatchLater(using: service)
        let edits = await service.watchLaterActions
        #expect(edits.map(\.add) == [false])
    }

    @Test func malformedVideoListCannotEraseSavedIDs() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let feed = app.feedStore(for: .watchLater)
        let item = a
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [item]) }
        await feed.refresh(using: service)
        try #require(app.isVideoInWatchLater("A"))
        await service.setPlaylistFeedHandler { _, _ in
            let data = Data(#"{"contents":{"playlistVideoListRenderer":{"contents":{}}}}"#.utf8)
            return try InnerTubeParsers.parseFeed(data: data, allowShelfSections: true)
        }
        await feed.refresh(using: service)
        #expect(feed.refreshErrorMessage != nil)
        #expect(feed.items.map(\.id) == ["A"])
        let saved = app.isVideoInWatchLater("A")
        #expect(saved)
    }

    @Test func explicitEmptyListClearsMembership() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        app.updateWatchLaterStatus(videoId: "A", saved: true)
        await service.setPlaylistFeedHandler { _, _ in
            let data = Data(#"{"contents":{"playlistVideoListRenderer":{"contents":[]}}}"#.utf8)
            return try InnerTubeParsers.parseFeed(data: data, allowShelfSections: true)
        }
        await app.feedStore(for: .watchLater).refresh(using: service)
        #expect(!app.isVideoInWatchLater("A"))
    }

    @Test func repliesCanReachFirstNonEmptyPage() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let watch = app.watchStore(for: app.openVideoInBackgroundTab(a))
        let parent = CommentItem(id: "parent", authorName: "One", publishedText: "", contentText: "A",
                                 replyCountText: "1", repliesContinuation: "r1")
        let payload = Data(#"""
        {"onResponseReceivedEndpoints":[{"appendContinuationItemsAction":{"continuationItems":[
            {"continuationItemRenderer":{"continuationEndpoint":{"continuationCommand":{"token":"r2"}}}}
        ]}}]}
        """#.utf8)
        let empty = try InnerTubeParsers.parseComments(data: payload)
        try #require(empty.items.isEmpty && empty.continuation == "r2")
        let reply = CommentItem(id: "reply", authorName: "Two", publishedText: "", contentText: "B")
        await service.setCommentsHandler { token in
            switch token {
            case "r1": return empty
            case "r2": return CommentsPage(items: [reply])
            default: throw URLError(.badURL)
            }
        }
        await watch.toggleReplies(for: parent, using: service)
        #expect(watch.expandedReplies[parent.id]?.map(\.id) == ["reply"])
    }

    @Test func unlikeRemovesItemOnReturnToLikedFeed() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        app.selectedDestination = .liked
        let feed = app.feedStore(for: .liked)
        let item = a
        await service.setPlaylistFeedHandler { id, _ in
            FeedPage(items: id == "LL" ? [item] : [])
        }
        await feed.loadIfNeeded(using: service)
        try #require(feed.items == [item])
        let tab = app.openVideoInBackgroundTab(item)
        app.selectVideoTab(tab.id)
        let watch = app.watchStore(for: tab)
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "A", channelName: "One", isLiked: true)
        }
        await watch.loadDetails(using: service)
        try #require(watch.isLiked)
        await watch.toggleLike(using: service)
        let actions = await service.likedActions
        try #require(actions.map(\.liked) == [false] && !watch.isLiked)
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: []) }
        app.selectBrowseTab()
        await feed.loadIfNeeded(using: service)
        try #require(app.activeFeedSource == .liked)
        #expect(feed.items.isEmpty)
        // The next explicit refresh is a control for service, feed and account setup.
        await feed.refresh(using: service)
        #expect(feed.items.isEmpty)
    }

    @Test func earlierRemovalCannotFilterNewerFullList() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let item = a
        let feed = app.feedStore(for: .watchLater)
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [item]) }
        await feed.refresh(using: service)
        let watch = app.watchStore(for: app.openVideoInBackgroundTab(item))
        try #require(watch.isSavedToWatchLater && feed.items == [item])
        let details = AsyncGate()
        let list = AsyncGate()
        await service.setWatchDetailsHandler { id in
            await details.arriveAndWaitForRelease()
            return WatchDetails(videoId: id, title: "Old", channelName: "One", isSavedToWatchLater: false)
        }
        await service.setPlaylistFeedHandler { _, _ in
            await list.arriveAndWaitForRelease()
            return FeedPage(items: [item])
        }
        let first = Task { await watch.loadDetails(using: service) }
        await details.waitUntilArrived()
        let second = Task { await feed.refresh(using: service) }
        await list.waitUntilArrived()
        await details.release()
        await first.value
        #expect(feed.items.isEmpty)
        await list.release()
        await second.value
        #expect(feed.items == [item])
        #expect(watch.isSavedToWatchLater && app.isVideoInWatchLater(item.id))
    }

    @Test func staleSidebarCannotOverrideNewerChannelDetails() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let gate = AsyncGate()
        await service.setChannelsHandler {
            await gate.arriveAndWaitForRelease()
            return [ChannelSummary(id: "C1", title: "One")]
        }
        let earlier = Task { await app.loadSidebarMetadata(force: true) }
        await gate.waitUntilArrived()
        let watch = app.watchStore(for: app.openVideoInBackgroundTab(a))
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "A", channelName: "One", channelId: "C1", isSubscribed: false)
        }
        await watch.loadDetails(using: service)
        await gate.release()
        await earlier.value
        #expect(!watch.isSubscribed)
        let other = VideoItem(id: "B", title: "B", channelName: "One", channelId: "C1")
        #expect(!app.watchStore(for: app.openVideoInBackgroundTab(other)).isSubscribed)
    }

    @Test func omittedChannelInSidebarIsNotAnUnsubscribe() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let watch = app.watchStore(for: app.openVideoInBackgroundTab(a))
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "A", channelName: "One", channelId: "C1", isSubscribed: true)
        }
        await watch.loadDetails(using: service)
        await service.setChannelsHandler { [] }
        await app.loadSidebarMetadata(force: true)
        await service.setWatchDetailsHandler { id in WatchDetails(videoId: id, title: "New", channelName: "") }
        await watch.reload(using: service)
        #expect(watch.isSubscribed)
    }

    @Test func failedRefreshKeepsRepliesAndRetryReplacesRowsWithMatchingIDs() async throws {
        let watch = WatchStore(video: a)
        let parent = CommentItem(id: "p", authorName: "A", publishedText: "", contentText: "Old", repliesContinuation: "r")
        let edited = CommentItem(id: "p", authorName: "A", publishedText: "", contentText: "Edited")
        let reply = CommentItem(id: "r", authorName: "B", publishedText: "", contentText: "Reply")
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "A", channelName: "One", commentsContinuation: "start")
        }
        await service.setCommentsHandler { token in CommentsPage(items: token == "r" ? [reply] : [parent]) }
        await watch.loadDetails(using: service)
        await watch.loadInitialCommentsIfNeeded(using: service)
        await watch.toggleReplies(for: parent, using: service)
        try #require(watch.expandedReplies["p"] == [reply])
        await service.setCommentsHandler { token in
            if token == "start" { return CommentsPage(items: [], continuation: "retry") }
            throw URLError(.timedOut)
        }
        await watch.reload(using: service)
        #expect(watch.comments == [parent] && watch.expandedReplies["p"] == [reply])
        #expect(watch.commentsContinuation == "retry")
        await service.setCommentsHandler { token in
            #expect(token == "retry")
            return CommentsPage(items: [edited])
        }
        await watch.loadMoreComments(using: service)
        #expect(watch.comments == [edited])
        #expect(watch.expandedReplies.isEmpty && watch.commentsError == nil)
    }

    @Test func replyPaginationRetriesAndStopsAtCycle() async throws {
        let watch = WatchStore(video: a)
        let parent = CommentItem(id: "p", authorName: "A", publishedText: "", contentText: "Q", repliesContinuation: "r1")
        let one = CommentItem(id: "1", authorName: "B", publishedText: "", contentText: "One")
        let two = CommentItem(id: "2", authorName: "C", publishedText: "", contentText: "Two")
        await service.setCommentsHandler { token in
            if token == "r1" { return CommentsPage(items: [one, one], continuation: "r2") }
            throw URLError(.timedOut)
        }
        await watch.toggleReplies(for: parent, using: service)
        await watch.loadMoreReplies(for: "p", using: service)
        try #require(watch.repliesError(for: "p") != nil && watch.hasMoreReplies(for: "p"))
        #expect(watch.expandedReplies["p"] == [one])
        await service.setCommentsHandler { token in
            #expect(token == "r2")
            return CommentsPage(items: [one, two], continuation: "r1")
        }
        await watch.loadMoreReplies(for: "p", using: service)
        #expect(watch.expandedReplies["p"] == [one, two])
        #expect(!watch.hasMoreReplies(for: "p") && watch.repliesError(for: "p") == nil)
        await watch.toggleReplies(for: parent, using: service)
        #expect(watch.expandedReplies["p"] == nil)
    }

    @Test func replyTraversalIsBoundedAndCannotLeakIntoAnotherVideo() async throws {
        let watch = WatchStore(video: a)
        let parent = CommentItem(id: "p", authorName: "A", publishedText: "", contentText: "Q", repliesContinuation: "1")
        await service.setCommentsHandler { token in
            CommentsPage(items: [], continuation: String((Int(token) ?? 0) + 1))
        }
        await watch.toggleReplies(for: parent, using: service)
        try #require(watch.hasMoreReplies(for: "p"))
        let gate = AsyncGate()
        await service.setCommentsHandler { token in
            #expect(token == "6")
            await gate.arriveAndWaitForRelease()
            return CommentsPage(items: [parent])
        }
        let pending = Task { await watch.loadMoreReplies(for: "p", using: service) }
        await gate.waitUntilArrived()
        watch.retarget(to: VideoItem(id: "B", title: "B", channelName: "Two"))
        await gate.release()
        await pending.value
        #expect(!watch.hasMoreReplies(for: "p") && watch.expandedReplies.isEmpty && watch.loadingRepliesFor.isEmpty)
    }

    @Test func newLikeRefreshesExistingGridOnBrowseReturn() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        app.selectedDestination = .liked
        let feed = app.feedStore(for: .liked)
        await feed.loadIfNeeded(using: service)
        let tab = app.openVideoInBackgroundTab(a)
        app.selectVideoTab(tab.id)
        let item = a
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [item]) }
        await app.watchStore(for: tab).toggleLike(using: service)
        app.selectBrowseTab()
        for _ in 0..<200 where feed.items.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(feed.items == [item])
        #expect(!feed.needsRefreshAfterInsertion)
    }

    @Test func lateLikedPageCannotRestoreRemovedVideo() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let feed = app.feedStore(for: .liked)
        let item = a
        let watch = app.watchStore(for: app.openVideoInBackgroundTab(item))
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "A", channelName: "One", isLiked: true)
        }
        await watch.loadDetails(using: service)
        let gate = AsyncGate()
        await service.setPlaylistFeedHandler { _, _ in
            await gate.arriveAndWaitForRelease()
            return FeedPage(items: [item])
        }
        let loading = Task { await feed.refresh(using: service) }
        await gate.waitUntilArrived()
        await watch.toggleLike(using: service)
        await gate.release()
        await loading.value
        #expect(!watch.isLiked && feed.items.isEmpty)
    }

    @Test func olderTraversalCannotReplayRemovalAfterNewerPositiveSidebarPage() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let feed = app.feedStore(for: .watchLater)
        let first = VideoItem(id: "B", title: "B", channelName: "Two")
        let item = a
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [first, item], continuation: "old") }
        await feed.refresh(using: service)
        let watch = app.watchStore(for: app.openVideoInBackgroundTab(item))
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "A", channelName: "One", isSavedToWatchLater: false)
        }
        await watch.loadDetails(using: service)
        try #require(!app.isVideoInWatchLater("A"))
        await service.setPlaylistFeedHandler { _, token in
            token == nil ? FeedPage(items: [item], continuation: "fresh") : FeedPage(items: [])
        }
        await app.loadSidebarMetadata(force: true)
        try #require(app.isVideoInWatchLater("A") && watch.isSavedToWatchLater)
        await feed.loadMore(using: service)
        #expect(app.isVideoInWatchLater("A") && watch.isSavedToWatchLater)
    }
}
