import Foundation
import Testing
import WebKit
@testable import VelaCore
@testable import VelaState
@testable import VelaPlayback

// All requests made by the failure-path test are intercepted in memory.
private final class RejectedLibraryWrite: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                              headerFields: ["Content-Type": "application/json"]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"status":"STATUS_FAILED"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite @MainActor
struct LibraryConsistencyTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let service = MockInnerTubeService()
    private let engine = MockPlaybackEngine()
    private let a = VideoItem(id: "A", title: "Alpha", channelName: "One", channelId: "UC1")
    private let b = VideoItem(id: "B", title: "Beta", channelName: "One", channelId: "UC1")
    private let c = VideoItem(id: "C", title: "Gamma", channelName: "Two", channelId: "UC2")

    private func makeApp() -> AppState {
        let dir = root.appendingPathComponent(UUID().uuidString)
        let snapshots = SnapshotCache(directory: dir.appendingPathComponent("cache"))
        let thumbs = ThumbnailPipeline(diskDirectory: dir.appendingPathComponent("images"))
        return AppState(innerTube: service, playerEngine: engine,
            auth: MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs),
            snapshotCache: snapshots, thumbnailPipeline: thumbs)
    }

    private func open(_ app: AppState, _ item: VideoItem) -> WatchStore {
        app.watchStore(for: app.openVideoInBackgroundTab(item))
    }

    @Test func unrelatedSiblingShelfIsNotLikedMembership() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let watch = open(app, a)
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "A", channelName: "One", isLiked: false)
        }
        await watch.loadDetails(using: service)
        try #require(!watch.isLiked)
        let data = Data(#"""
        {"contents":{"sectionListRenderer":{"contents":[
          {"playlistVideoListRenderer":{"playlistId":"LL","contents":[]}},
          {"shelfRenderer":{"title":{"simpleText":"Related videos"},"content":{
            "expandedShelfContentsRenderer":{"items":[
              {"videoRenderer":{"videoId":"A","title":{"simpleText":"Alpha"}}}
            ]}
          }}}
        ]}}}
        """#.utf8)
        await service.setPlaylistFeedHandler { _, _ in
            let page = try InnerTubeParsers.parseFeed(data: data, allowShelfSections: true)
            // Keep this test local even if the parser supplies fallback URLs.
            return FeedPage(items: page.items.map { VideoItem(id: $0.id, title: $0.title, channelName: $0.channelName) },
                            continuation: page.continuation)
        }
        let feed = app.feedStore(for: .liked)
        await feed.refresh(using: service)
        let rows = feed.items.map(\.id)
        #expect(rows.isEmpty && feed.errorMessage == nil)
        let observed = watch.isLiked
        #expect(!observed)
        await watch.toggleLike(using: service)
        let sent = await service.likedActions.map(\.liked)
        #expect(sent == [true])
    }

    @Test func nullElementDoesNotRevokeConfirmedLike() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let watch = open(app, a)
        await watch.toggleLike(using: service)
        try #require(watch.isLiked)
        let data = Data(#"{"contents":{"playlistVideoListRenderer":{"contents":[null]}}}"#.utf8)
        await service.setPlaylistFeedHandler { _, _ in
            try InnerTubeParsers.parseFeed(data: data, allowShelfSections: true)
        }
        await app.feedStore(for: .liked).refresh(using: service)
        let observed = watch.isLiked
        #expect(observed)
        await watch.toggleLike(using: service)
        let sent = await service.likedActions.map(\.liked)
        #expect(sent == [true, false])
    }

    @Test func secondaryOnlyEntityDoesNotOverridePrimaryButton() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let watch = open(app, a)
        let data = Data(#"""
        {"contents":{"twoColumnWatchNextResults":{
          "results":{"results":{"contents":[
            {"videoPrimaryInfoRenderer":{"title":{"simpleText":"Alpha"},"videoActions":{"menuRenderer":{"topLevelButtons":[
              {"segmentedLikeDislikeButtonRenderer":{"likeButton":{"toggleButtonRenderer":{"isToggled":false}}}},
              {"toggleButtonRenderer":{"defaultIcon":{"iconType":"WATCH_LATER"},"isToggled":false}}
            ]}}}},
            {"videoSecondaryInfoRenderer":{
              "owner":{"videoOwnerRenderer":{"navigationEndpoint":{"browseEndpoint":{"browseId":"UC1"}}}},
              "subscribeButton":{"subscribeButtonRenderer":{"channelId":"UC1","subscribed":false}}
            }}
          ]}},
          "secondaryResults":{"secondaryResults":{"results":[
            {"compactVideoRenderer":{"videoId":"Z","watchLaterStatusEntityKey":"Z-wl","likeStatusEntityKey":"Z-like"}},
            {"channelRenderer":{"channelId":"UC2","subscribeButton":{"subscribeButtonViewModel":{"stateEntityStoreKey":"UC2-only"}}}}
          ]}}
        }},"frameworkUpdates":{"entityBatchUpdate":{"mutations":[
          {"entityKey":"Z-wl","payload":{"watchLaterStatusEntity":{"isSaved":true}}},
          {"entityKey":"Z-like","payload":{"likeStatusEntity":{"likeStatus":"LIKE"}}},
          {"entityKey":"UC2-only","payload":{"subscriptionStateEntity":{"subscribed":true}}}
        ]}}}
        """#.utf8)
        await service.setWatchDetailsHandler { id in try InnerTubeParsers.parseWatchDetails(videoId: id, data: data) }
        await watch.loadDetails(using: service)
        try #require(watch.details?.channelId == "UC1")
        let observed = watch.isSubscribed
        let strip = app.subscribedChannels.map(\.id)
        let primary = [observed, watch.isLiked, watch.isSavedToWatchLater]
        #expect(strip.isEmpty)
        #expect(primary == [false, false, false])
        await watch.toggleSubscribe(using: service)
        await watch.toggleLike(using: service)
        await watch.toggleWatchLater(using: service)
        let sent = await service.subscriptionActions.map(\.subscribe) + service.likedActions.map(\.liked)
            + service.watchLaterActions.map(\.add)
        #expect(sent == [true, true, true])
    }

    @Test(arguments: [(true, true), (true, false), (false, true)])
    func cancelledReadFromClosedTabDoesNotChangeSurvivingTab(close: Bool, cancel: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let keep = open(app, a)
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "Alpha", channelName: "One", channelId: "UC1", isSubscribed: false)
        }
        await keep.loadDetails(using: service)
        let temporary = app.openVideoInBackgroundTab(b)
        let closing = app.watchStore(for: temporary)
        let gate = AsyncGate()
        await service.setWatchDetailsHandler { id in
            await gate.arriveAndWaitForRelease()
            return WatchDetails(videoId: id, title: "Beta", channelName: "One", channelId: "UC1", isSubscribed: true)
        }
        let work = Task { await closing.loadDetails(using: service) }
        await gate.waitUntilArrived()
        if close { app.closeVideoTab(temporary.id) }
        if cancel { work.cancel() }
        await gate.release()
        await work.value
        try #require(app.openVideoTabs.map(\.video.id) == (close ? ["A"] : ["A", "B"]))
        let observed = keep.isSubscribed
        let strip = app.subscribedChannels.map(\.id)
        #expect(!observed && strip.isEmpty)
        await keep.toggleSubscribe(using: service)
        let sent = await service.subscriptionActions.map(\.subscribe)
        #expect(sent == [true])
    }

    @Test func explicitNegativeInPrimaryListRevokesPriorPositive() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        await service.setChannelsHandler { [ChannelSummary(id: "UC1", title: "One")] }
        await app.loadSidebarMetadata(force: true)
        let watch = open(app, a)
        try #require(watch.isSubscribed)
        let data = Data(#"""
        {"contents":{"twoColumnBrowseResultsRenderer":{"tabs":[
          {"tabRenderer":{"selected":true,"content":{"sectionListRenderer":{"contents":[
            {"itemSectionRenderer":{"contents":[
              {"channelRenderer":{"channelId":"UC1","title":{"simpleText":"One"},
                "subscribeButton":{"subscribeButtonRenderer":{"channelId":"UC1","subscribed":false}}}}
            ]}}
          ]}}}}
        ]}}}
        """#.utf8)
        await service.setSubscriptionPageHandler {
            InnerTubeParsers.parseSubscriptionPage(guideData: nil, channelsBrowseData: data)
        }
        await app.loadSidebarMetadata(force: true)
        let strip = app.subscribedChannels.map(\.id)
        let observed = watch.isSubscribed
        #expect(strip.isEmpty && !observed)
        await watch.toggleSubscribe(using: service)
        let sent = await service.subscriptionActions.map(\.subscribe)
        #expect(sent == [true])
    }

    @Test func laterPositivePartialPageProtectsEarlierOmission() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let feed = app.feedStore(for: .watchLater)
        let old = AsyncGate()
        await service.setPlaylistFeedHandler { _, _ in
            await old.arriveAndWaitForRelease()
            return FeedPage(items: [])
        }
        let loading = Task { await feed.refresh(using: service) }
        await old.waitUntilArrived()
        let item = a
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [item], continuation: "next") }
        await app.loadSidebarMetadata(force: true)
        await old.release()
        await loading.value
        let watch = open(app, a)
        #expect(app.isVideoInWatchLater("A") && watch.isSavedToWatchLater)
        await watch.toggleWatchLater(using: service)
        let sent = await service.watchLaterActions.map(\.add)
        #expect(sent == [false])
    }

    // At T1, page one contains A and has a continuation. At T2, inserting B
    // pushes A to page two. Both responses are accurate. Vary only completion.
    private func twoPartialReads(sidebarFinishesFirst: Bool) async -> [Bool] {
        let app = makeApp()
        let watch = open(app, a)
        let feed = app.feedStore(for: .watchLater)
        let old = AsyncGate()
        let new = AsyncGate()
        let (first, second) = (a, b)
        await service.setPlaylistFeedHandler { _, _ in
            await old.arriveAndWaitForRelease()
            return FeedPage(items: [first], continuation: "old-next")
        }
        let sidebar = Task { await app.loadSidebarMetadata(force: true) }
        await old.waitUntilArrived()
        await service.setPlaylistFeedHandler { _, _ in
            await new.arriveAndWaitForRelease()
            return FeedPage(items: [second], continuation: "new-next")
        }
        let refresh = Task { await feed.refresh(using: service) }
        await new.waitUntilArrived()
        if sidebarFinishesFirst {
            await old.release()
            await sidebar.value
            await new.release()
            await refresh.value
        } else {
            await new.release()
            await refresh.value
            await old.release()
            await sidebar.value
        }
        let before = [watch.isSavedToWatchLater, app.isVideoInWatchLater("A")]
        await watch.toggleWatchLater(using: service)
        return before + (await service.watchLaterActions.suffix(1).map(\.add))
    }

    @Test func unrelatedNewerPartialCannotDiscardFirstPageEvidence() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let ordered = await twoPartialReads(sidebarFinishesFirst: true)
        let reversed = await twoPartialReads(sidebarFinishesFirst: false)
        #expect(ordered == [true, true, false])
        #expect(reversed == [true, true, false])
    }

    // The T1 response proves an external removal of A. T2 includes B on
    // page one and contains NO information on A. Nothing re-adds A.
    private func fullThenPartial(fullFinishesFirst: Bool) async -> [Bool] {
        let app = makeApp()
        let watch = open(app, a)
        let feed = app.feedStore(for: .watchLater)
        let (prior, newer) = (a, b)
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [prior]) }
        await feed.refresh(using: service)
        let old = AsyncGate()
        let new = AsyncGate()
        await service.setPlaylistFeedHandler { _, _ in
            await old.arriveAndWaitForRelease()
            return FeedPage(items: [])
        }
        let refresh = Task { await feed.refresh(using: service) }
        await old.waitUntilArrived()
        await service.setPlaylistFeedHandler { _, _ in
            await new.arriveAndWaitForRelease()
            return FeedPage(items: [newer], continuation: "more")
        }
        let sidebar = Task { await app.loadSidebarMetadata(force: true) }
        await new.waitUntilArrived()
        if fullFinishesFirst {
            await old.release()
            await refresh.value
            await new.release()
            await sidebar.value
        } else {
            await new.release()
            await sidebar.value
            await old.release()
            await refresh.value
        }
        let before = [watch.isSavedToWatchLater, app.isVideoInWatchLater("A"), feed.items.contains(prior)]
        await watch.toggleWatchLater(using: service)
        return before + (await service.watchLaterActions.suffix(1).map(\.add))
    }

    @Test func earlierCompleteRemovalCannotDependOnUnrelatedPartialPageTiming() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let ordered = await fullThenPartial(fullFinishesFirst: true)
        let reversed = await fullThenPartial(fullFinishesFirst: false)
        #expect(ordered == [false, false, false, true])
        #expect(reversed == [false, false, false, true])
    }

    @Test func oldCursorCannotHideFreshFirstPageUponReturn() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        app.selectedDestination = .watchLater
        let feed = app.feedStore(for: .watchLater)
        let (newItem, existing, tail) = (a, b, c)
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [existing], continuation: "old-next") }
        await feed.loadIfNeeded(using: service)
        app.handleSidebarDestinationActivated(.subscriptions)
        await service.setPlaylistFeedHandler { _, token in
            if token == "old-next" { return FeedPage(items: [tail]) }
            if token == "fresh-next" { return FeedPage(items: [existing, tail]) }
            return FeedPage(items: [newItem], continuation: "fresh-next")
        }
        await app.refreshActiveFeed()
        try #require(app.isVideoInWatchLater("A"))
        app.handleSidebarDestinationActivated(.watchLater)
        await feed.loadIfNeeded(using: service)
        let before = feed.items.map(\.id)
        let cursor = feed.continuation
        #expect(before.contains("A"))
        #expect(cursor == "fresh-next")
        await feed.loadMore(using: service)
        let after = feed.items.map(\.id)
        #expect(after == ["A", "B", "C"])
    }

    @Test func twoDetailsStillResolveAgainstOneAuthority() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        app.openVideo(a)
        let first = app.watchStore(for: try #require(app.activeVideoTab))
        let second = open(app, b)
        engine.currentVideoId = b.id
        engine.currentTitle = b.title
        app.selectBrowseTab()
        try #require(first.activeVideoId == second.activeVideoId)
        let old = AsyncGate()
        await service.setWatchDetailsHandler { id in
            await old.arriveAndWaitForRelease()
            return WatchDetails(videoId: id, title: id, channelName: "One", channelId: "UC1",
                                isSubscribed: true, isLiked: true, isSavedToWatchLater: true)
        }
        let pending = Task { await first.loadDetails(using: service) }
        await old.waitUntilArrived()
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: id, channelName: "One", channelId: "UC1",
                         isSubscribed: false, isLiked: false, isSavedToWatchLater: false)
        }
        await second.loadDetails(using: service)
        await old.release()
        await pending.value
        let flags = [first.isLiked, first.isSubscribed, first.isSavedToWatchLater,
                     second.isLiked, second.isSubscribed, second.isSavedToWatchLater]
        #expect(flags.allSatisfy { !$0 })
        await first.toggleLike(using: service)
        await first.toggleSubscribe(using: service)
        await first.toggleWatchLater(using: service)
        let sent = await service.likedActions.map(\.liked) + service.subscriptionActions.map(\.subscribe)
            + service.watchLaterActions.map(\.add)
        #expect(sent == [true, true, true])
        #expect(second.isLiked && second.isSubscribed && second.isSavedToWatchLater)
    }

    @Test func negativeMutationStatusDoesNotConfirmActions() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RejectedLibraryWrite.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = InnerTubeClient(credentials: app.auth.credentials, session: session)
        let watch = open(app, a)
        let peer = open(app, b)
        await watch.toggleLike(using: client)
        await watch.toggleSubscribe(using: client)
        await watch.toggleWatchLater(using: client)
        let flags = [watch.isLiked, watch.isSubscribed, peer.isSubscribed, watch.isSavedToWatchLater]
        #expect(flags == [false, false, false, false])
        await watch.toggleLike(using: service)
        await peer.toggleSubscribe(using: service)
        let sent = await service.likedActions.map(\.liked) + service.subscriptionActions.map(\.subscribe)
        #expect(sent == [true, true])
    }

    @Test func explicitEmptyLikedListIsStillAuthoritative() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let watch = open(app, a)
        await watch.toggleLike(using: service)
        let data = Data(#"{"contents":{"playlistVideoListRenderer":{"contents":[]}}}"#.utf8)
        await service.setPlaylistFeedHandler { _, _ in
            try InnerTubeParsers.parseFeed(data: data, allowShelfSections: true)
        }
        await app.feedStore(for: .liked).refresh(using: service)
        #expect(!watch.isLiked)
        await watch.toggleLike(using: service)
        let sent = await service.likedActions.map(\.liked)
        #expect(sent == [true, true])
    }

    @Test func optimisticSaveCompletingAfterCloseStillReachesLibrary() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let tab = app.openVideoInBackgroundTab(a)
        let closing = app.watchStore(for: tab)
        let gate = AsyncGate()
        await service.setEditWatchLaterHandler { _, _ in await gate.arriveAndWaitForRelease() }
        let work = Task { await closing.toggleWatchLater(using: service) }
        await gate.waitUntilArrived()
        app.closeVideoTab(tab.id)
        let reopened = open(app, a)
        await gate.release()
        await work.value
        #expect(reopened.isSavedToWatchLater && app.isVideoInWatchLater("A"))
    }

    @Test func previousAccountCannotPublishAfterReturningToSameAccount() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        guard let auth = app.auth as? MockAuthSession else { Issue.record("Unexpected fixture"); return }
        let original = auth.credentials
        let watch = open(app, a)
        let gate = AsyncGate()
        await service.setWatchDetailsHandler { id in
            await gate.arriveAndWaitForRelease()
            return WatchDetails(videoId: id, title: id, channelName: "One", channelId: "UC1",
                                isSubscribed: true, isLiked: true, isSavedToWatchLater: true)
        }
        let work = Task { await watch.loadDetails(using: service) }
        await gate.waitUntilArrived()
        await app.signOut()
        auth.credentials = original
        await app.onAuthenticated()
        let returned = open(app, a)
        await gate.release()
        await work.value
        #expect(!returned.isSavedToWatchLater && !returned.isSubscribed && !returned.isLiked)
        #expect(app.subscribedChannels.isEmpty && app.watchLaterVideoIDs.isEmpty)
    }

    @Test func incompleteMixedCommentPageDoesNotDiscardUnresolvedRow() async throws {
        let watch = WatchStore(video: a)
        let prior = CommentItem(id: "p", authorName: "One", publishedText: "", contentText: "Existing")
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: id, channelName: "One", commentsContinuation: "first")
        }
        await service.setCommentsHandler { _ in CommentsPage(items: [prior]) }
        await watch.loadDetails(using: service)
        await watch.loadInitialCommentsIfNeeded(using: service)
        try #require(watch.comments == [prior])
        let data = Data(#"""
        {"onResponseReceivedEndpoints":[{"appendContinuationItemsAction":{"continuationItems":[
          {"commentThreadRenderer":{"commentViewModel":{"commentViewModel":{"commentId":"p","commentKey":"missing"}}}},
          {"commentThreadRenderer":{"comment":{"commentRenderer":{"commentId":"q","contentText":{"simpleText":"New"}}}}}
        ]}}]}
        """#.utf8)
        await service.setCommentsHandler { _ in try InnerTubeParsers.parseComments(data: data) }
        await watch.reload(using: service)
        let rows = watch.comments.map(\.id)
        let retry = watch.commentsContinuation
        #expect(rows == ["p"])
        #expect(watch.commentsError != nil && retry == "first")
        await service.setCommentsHandler { _ in CommentsPage(items: [prior]) }
        await watch.loadMoreComments(using: service)
        #expect(watch.commentsError == nil && watch.comments == [prior])
    }

    @Test func duplicateVideoTabHonorsExplicitSeekToZero() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        @MainActor
        final class OfflineDelegate: NSObject, WKNavigationDelegate {
            func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                         decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
                decisionHandler(.cancel)
            }
        }
        let delegate = OfflineDelegate()
        let player = YouTubeEmbedPlayerEngine()
        player.setAdBlockEnabled(false)
        let view = player.webView
        view.navigationDelegate = delegate
        defer {
            player.stop()
            view.stopLoading()
            withExtendedLifetime(delegate) {}
        }
        let snapshots = SnapshotCache(directory: root.appendingPathComponent("cache"))
        let thumbs = ThumbnailPipeline(diskDirectory: root.appendingPathComponent("images"))
        let app = AppState(innerTube: service, playerEngine: player,
            auth: MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs),
            snapshotCache: snapshots, thumbnailPipeline: thumbs)
        app.openVideo(a)
        let other = app.openVideoInBackgroundTab(b)
        player.handlePlayerEvent(type: "videoChanged", videoId: b.id, title: "B", duration: 220, time: 0)
        player.handlePlayerEvent(type: "state", videoId: b.id, time: 125, stateCode: 1)
        try #require(app.openVideoTabs.map(\.video.id) == ["B", "B"])
        try #require(!app.isTabLoadedInPlayer(other.id) && player.currentTime == 125)
        app.selectVideoTab(other.id)
        app.seekInTab(other.id, to: 0)
        try #require(app.isTabLoadedInPlayer(other.id))
        let current = player.currentTime
        let stored = app.openVideoTabs.first { $0.id == other.id }?.session.currentTime
        #expect(current == 0)
        #expect(stored == current)
    }

    @Test func partialPageCannotLiftFullBarrierForEvenOlderDetails() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let feed = app.feedStore(for: .watchLater)
        let watch = open(app, a)
        let details = AsyncGate()
        let full = AsyncGate()
        await service.setWatchDetailsHandler { id in
            await details.arriveAndWaitForRelease()
            return WatchDetails(videoId: id, title: id, channelName: "One", isSavedToWatchLater: true)
        }
        let oldest = Task { await watch.loadDetails(using: service) }
        await details.waitUntilArrived()
        await service.setPlaylistFeedHandler { _, _ in
            await full.arriveAndWaitForRelease()
            return FeedPage(items: [])
        }
        let middle = Task { await feed.refresh(using: service) }
        await full.waitUntilArrived()
        let item = b
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [item], continuation: "more") }
        await app.loadSidebarMetadata(force: true)
        await full.release()
        await middle.value
        let before = watch.isSavedToWatchLater
        await details.release()
        await oldest.value
        let after = [watch.isSavedToWatchLater, app.isVideoInWatchLater("A"), app.isVideoInWatchLater("B")]
        #expect(!before && after == [false, false, true])
        await watch.toggleWatchLater(using: service)
        let sent = await service.watchLaterActions.map(\.add)
        #expect(sent == [true])
    }

    @Test func confirmedRemovalBeatsBothOlderPositiveReads() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        app.updateWatchLaterStatus(videoId: "A", saved: true)
        let watch = open(app, a)
        let feed = app.feedStore(for: .watchLater)
        let sidebar = AsyncGate()
        let grid = AsyncGate()
        let item = a
        await service.setPlaylistFeedHandler { _, _ in
            await sidebar.arriveAndWaitForRelease()
            return FeedPage(items: [item], continuation: "more")
        }
        let old = Task { await app.loadSidebarMetadata(force: true) }
        await sidebar.waitUntilArrived()
        await service.setPlaylistFeedHandler { _, _ in
            await grid.arriveAndWaitForRelease()
            return FeedPage(items: [item])
        }
        let newer = Task { await feed.refresh(using: service) }
        await grid.waitUntilArrived()
        await watch.toggleWatchLater(using: service)
        await grid.release()
        await newer.value
        await sidebar.release()
        await old.value
        let after = [watch.isSavedToWatchLater, app.isVideoInWatchLater("A"), feed.items.contains(item)]
        #expect(after == [false, false, false])
        await watch.toggleWatchLater(using: service)
        let sent = await service.watchLaterActions.map(\.add)
        #expect(sent == [false, true])
    }

    @Test func trueAccountChangeDuringSaveDoesNotPublishPreviousWrite() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let auth = try #require(app.auth as? MockAuthSession)
        let old = open(app, a)
        let gate = AsyncGate()
        await service.setEditWatchLaterHandler { _, _ in await gate.arriveAndWaitForRelease() }
        let saving = Task { await old.toggleWatchLater(using: service) }
        await gate.waitUntilArrived()
        auth.credentials = AuthCredentials(cookieHeader: "SAPISID=fixture2", sapisid: "fixture2")
        await app.onAuthenticated()
        let other = open(app, a)
        await gate.release()
        await saving.value
        #expect(!other.isSavedToWatchLater && !app.isVideoInWatchLater("A"))
    }

    @Test func oldReplyCursorCannotFetchMoreAfterReplacement() async throws {
        let watch = WatchStore(video: a)
        let prior = CommentItem(id: "p", authorName: "One", publishedText: "", contentText: "Prior", repliesContinuation: "r1")
        let fresh = CommentItem(id: "p", authorName: "One", publishedText: "", contentText: "Edited", repliesContinuation: "r2")
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: id, channelName: "One", commentsContinuation: "first")
        }
        await service.setCommentsHandler { _ in CommentsPage(items: [prior]) }
        await watch.loadDetails(using: service)
        await watch.loadInitialCommentsIfNeeded(using: service)
        await service.setCommentsHandler { _ in throw URLError(.timedOut) }
        await watch.reload(using: service)
        try #require(watch.commentsError != nil && watch.comments == [prior])
        let gate = AsyncGate()
        let requests = TokenLog()
        await service.setCommentsHandler { token in
            await requests.record(token)
            if token == "r1" {
                await gate.arriveAndWaitForRelease()
                return CommentsPage(items: [], continuation: "obsolete-page")
            }
            if token == "first" { return CommentsPage(items: [fresh]) }
            return CommentsPage(items: [prior])
        }
        let replies = Task { await watch.toggleReplies(for: prior, using: service) }
        await gate.waitUntilArrived()
        await watch.loadMoreComments(using: service)
        await gate.release()
        await replies.value
        let calls = await requests.tokens
        #expect(!calls.contains("obsolete-page"))
        let visible = watch.expandedReplies["p"]?.map(\.id)
        #expect(visible == nil)
    }

    private actor TokenLog {
        var tokens = [String]()
        func record(_ token: String) { tokens.append(token) }
    }
}
