import Foundation
import Testing
import WebKit
@testable import VelaCore
@testable import VelaState
@testable import VelaPlayback

@Suite @MainActor
struct Vela044ReviewTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let service = MockInnerTubeService()
    private let engine = MockPlaybackEngine()
    private let a = VideoItem(id: "A", title: "Alpha", channelName: "One", channelId: "UC1")
    private let b = VideoItem(id: "B", title: "Beta", channelName: "Two", channelId: "UC2")
    private let c = VideoItem(id: "C", title: "Gamma", channelName: "Two", channelId: "UC2")

    private func makeApp(_ name: String = "app") -> AppState {
        let dir = root.appendingPathComponent(name)
        let snapshots = SnapshotCache(directory: dir.appendingPathComponent("cache"))
        let thumbs = ThumbnailPipeline(diskDirectory: dir.appendingPathComponent("images"))
        return AppState(innerTube: service, playerEngine: engine,
            auth: MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs),
            snapshotCache: snapshots, thumbnailPipeline: thumbs)
    }
    private func open(_ app: AppState, _ item: VideoItem) -> WatchStore {
        app.watchStore(for: app.openVideoInBackgroundTab(item))
    }

    @Test func quickReturnWhileDetailsCancellationIsPending() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        app.openVideo(a)
        let tab = try #require(app.activeVideoTab)
        let watch = app.watchStore(for: tab)
        let gate = AsyncGate()
        await service.setWatchDetailsHandler { id in
            await gate.arriveAndWaitForRelease()
            return WatchDetails(videoId: id, title: "Alpha", channelName: "One",
                                channelId: "UC1", isSubscribed: true, isLiked: true, isSavedToWatchLater: true)
        }
        let leaving = Task { await watch.loadDetails(using: service) }
        await gate.waitUntilArrived()
        app.selectBrowseTab()
        leaving.cancel()
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "A", channelName: "One", isSavedToWatchLater: true)
        }
        app.selectVideoTab(tab.id)
        let returned = app.watchStore(for: tab)
        // Reproduce the appearance guard in WatchView.task.
        if returned.details == nil { await returned.loadDetails(using: service) }
        await gate.release()
        await leaving.value
        let loaded = returned.details != nil
        let retry = returned.detailsError != nil
        let pending = returned.isLoadingDetails
        await returned.toggleWatchLater(using: service)
        let sent = await service.watchLaterActions.map(\.add)
        #expect(loaded || retry || pending)
        #expect(sent == [false])
    }

    @Test func tabSwitchBeforeInitialCommentFetchReturns() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        app.openVideo(a)
        let tab = try #require(app.activeVideoTab)
        let watch = app.watchStore(for: tab)
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "Alpha", channelName: "One", commentsContinuation: "root")
        }
        await watch.loadDetails(using: service)
        let gate = AsyncGate()
        await service.setCommentsHandler { _ in
            await gate.arriveAndWaitForRelease()
            return CommentsPage(items: [CommentItem(id: "p", authorName: "A", publishedText: "", contentText: "OK")])
        }
        let initial = Task { await watch.loadInitialCommentsIfNeeded(using: service) }
        await gate.waitUntilArrived()
        app.selectBrowseTab()
        initial.cancel()
        app.selectVideoTab(tab.id)
        await service.setCommentsHandler { _ in
            CommentsPage(items: [CommentItem(id: "p", authorName: "A", publishedText: "", contentText: "OK")])
        }
        await watch.loadInitialCommentsIfNeeded(using: service)
        await gate.release()
        await initial.value
        let ids = watch.comments.map(\.id)
        #expect(ids == ["p"] || watch.commentsError != nil)
    }

    // Initial grid A. T1 server starts at B, T2 A is back at the head.
    // The old cursor leads to C. Newer A must be reachable on return.
    private func displaced(_ sidebarFirst: Bool) async -> [String] {
        let app = makeApp(sidebarFirst ? "sidebar" : "grid")
        app.selectedDestination = .watchLater
        let feed = app.feedStore(for: .watchLater)
        let (head, other, tail) = (a,b,c)
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [head]) }
        await feed.loadIfNeeded(using: service)
        app.handleSidebarDestinationActivated(.subscriptions)
        let refreshGate = AsyncGate()
        let sidebarGate = AsyncGate()
        await service.setPlaylistFeedHandler { _, _ in
            await refreshGate.arriveAndWaitForRelease()
            return FeedPage(items: [other], continuation: "old")
        }
        let refresh = Task { await feed.refresh(using: service) }
        await refreshGate.waitUntilArrived()
        await service.setPlaylistFeedHandler { _, _ in
            await sidebarGate.arriveAndWaitForRelease()
            return FeedPage(items: [head], continuation: "new")
        }
        let sidebar = Task { await app.loadSidebarMetadata(force: true) }
        await sidebarGate.waitUntilArrived()
        if sidebarFirst {
            await sidebarGate.release()
            await sidebar.value
            await refreshGate.release()
            await refresh.value
        } else {
            await refreshGate.release()
            await refresh.value
            await sidebarGate.release()
            await sidebar.value
        }
        await service.setPlaylistFeedHandler { _, token in
            if token == "old" { return FeedPage(items: [tail]) }
            if token == "new" { return FeedPage(items: [other, tail]) }
            return FeedPage(items: [head], continuation: "new")
        }
        app.handleSidebarDestinationActivated(.watchLater)
        await feed.loadIfNeeded(using: service)
        await feed.loadMore(using: service)
        let result = feed.items.map(\.id)
        return result
    }

    @Test func refreshCannotHideRowAlreadyOnScreenAtSidebarCompletion() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let ordered = await displaced(false)
        let reversed = await displaced(true)
        #expect(ordered == ["A","B","C"])
        #expect(reversed == ordered)
    }

    @Test func successMessageMustNotContradictConfirmedExternalRemoval() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let watch = open(app, a)
        await watch.toggleWatchLater(using: service)
        let confirmation = watch.actionMessage
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: []) }
        await app.feedStore(for: .watchLater).refresh(using: service)
        let saved = watch.isSavedToWatchLater
        let current = watch.actionMessage
        #expect(!saved && (current == nil || current != confirmation))
    }

    @Test func successfulCardSaveThatOutlivesCallerStillCounts() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let watch = open(app, a)
        let gate = AsyncGate()
        await service.setEditWatchLaterHandler { _, _ in await gate.arriveAndWaitForRelease() }
        let adding = Task { await app.saveToWatchLater(videoId: "A") }
        await gate.waitUntilArrived()
        adding.cancel()
        await gate.release()
        await adding.value
        await service.setEditWatchLaterHandler(nil)
        let flags = [watch.isSavedToWatchLater, app.isVideoInWatchLater("A")]
        await watch.toggleWatchLater(using: service)
        let sent = await service.watchLaterActions.map(\.add)
        #expect(flags == [true,true] && sent == [true,false])
    }

    @Test func subscriptionConfirmedAfterClosingOnlyTabIsVisibleInStrip() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let tab = app.openVideoInBackgroundTab(a)
        let watch = app.watchStore(for: tab)
        let gate = AsyncGate()
        await service.setSubscriptionHandler { _, _ in await gate.arriveAndWaitForRelease() }
        let work = Task { await watch.toggleSubscribe(using: service) }
        await gate.waitUntilArrived()
        app.closeVideoTab(tab.id)
        await gate.release()
        await work.value
        await service.setSubscriptionHandler(nil)
        let reopened = open(app, a)
        let strip = app.subscribedChannels.map(\.id)
        let cache = SnapshotCache(directory: root.appendingPathComponent("app/cache"))
        var cached: [String]?
        for _ in 0..<100 where cached == nil {
            let rows = await cache.load([ChannelSummary].self, key: "subscribed_channels",
                                        namespace: app.auth.credentials.cacheNamespace)
            cached = rows?.map(\.id)
            await Task.yield()
        }
        let sub = reopened.isSubscribed
        await reopened.toggleSubscribe(using: service)
        let sent = await service.subscriptionActions.map(\.subscribe)
        #expect(sub && strip == ["UC1"] && cached == ["UC1"] && sent == [true,false])
    }

    @Test func editedChannelIdentityDoesNotRetainFormerOwnersAvatar() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let watch = open(app,a)
        let avatar = try #require(URL(string: "https://example.invalid/UC1"))
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "Alpha", channelName: "One", channelId: "UC1", channelAvatarURL: avatar)
        }
        await watch.loadDetails(using: service)
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "Alpha", channelName: "Two", channelId: "UC2")
        }
        await watch.reload(using: service)
        let details = try #require(watch.details)
        #expect(details.channelId == "UC2" && details.channelAvatarURL != avatar)
    }

    // Same app and real parsers, with deterministic offline server fixtures.
    private func preserveA(_ payload: String) async {
        let app = makeApp()
        app.updateWatchLaterStatus(videoId: "A", saved: true)
        let watch = open(app, a)
        let feed = app.feedStore(for: .watchLater)
        await service.setPlaylistFeedHandler { _, _ in
            let page = try InnerTubeParsers.parseFeed(data: Data(payload.utf8), allowShelfSections: true, libraryPlaylistID: "WL")
            // Avoid network thumbnail prefetch in offline tests.
            return FeedPage(items: page.items.map { VideoItem(id: $0.id, title: $0.title, channelName: "") },
                            continuation: page.continuation)
        }
        await feed.refresh(using: service)
        let saved = watch.isSavedToWatchLater
        await watch.toggleWatchLater(using: service)
        let sent = await service.watchLaterActions.map(\.add)
        #expect(saved && sent == [false])
    }

    private let rowB = #"{"playlistVideoRenderer":{"videoId":"B","title":{"simpleText":"Beta"}}}"#
    private let cursor = #"{"continuationItemRenderer":{"continuationEndpoint":{"continuationCommand":{"token":"page2"}}}}"#

    @Test func missingVideoLockupTitleIsNotEvidenceOfRemoval() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let broken = #"{"lockupViewModel":{"contentType":"LOCKUP_CONTENT_TYPE_VIDEO","contentId":"A"}}"#
        await preserveA(#"{"contents":{"playlistVideoListRenderer":{"playlistId":"WL","contents":[\#(broken),\#(rowB)]}}}"#)
    }

    @Test func ambiguousSiblingCursorCannotProvePlaylistComplete() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = #"{"playlistVideoListRenderer":{"playlistId":"WL","contents":[\#(rowB)]}}"#
        await preserveA(#"{"contents":{"sectionListRenderer":{"contents":[\#(list),\#(cursor)]}}}"#)
    }

    @Test func inlineCursorControl() async {
        defer { try? FileManager.default.removeItem(at: root) }
        await preserveA(#"{"contents":{"playlistVideoListRenderer":{"playlistId":"WL","contents":[\#(rowB),\#(cursor)]}}}"#)
    }

    @Test func genericSectionListKeepsPrimaryVideosAlongsidePlaylist() throws {
        let list = #"{"playlistVideoListRenderer":{"playlistId":"PL","contents":[\#(rowB)]}}"#
        let main = #"{"itemSectionRenderer":{"contents":[{"videoRenderer":{"videoId":"A","title":{"simpleText":"Alpha"}}}]}}"#
        let payload = #"{"contents":{"sectionListRenderer":{"contents":[\#(main),\#(list),\#(cursor)]}}}"#
        let feed = try InnerTubeParsers.parseFeed(data: Data(payload.utf8), allowShelfSections: true)
        let ids = feed.items.map(\.id)
        #expect(ids.contains("A") && feed.continuation == "page2")
    }

    @Test func commentNullSiblingPreservesPreviousBatchAndRetry() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let watch = open(app,a)
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "A", channelName: "One", commentsContinuation: "root")
        }
        await watch.loadDetails(using: service)
        await service.setCommentsHandler { _ in
            CommentsPage(items: [CommentItem(id: "p", authorName: "A", publishedText: "", contentText: "OK")])
        }
        await watch.loadInitialCommentsIfNeeded(using: service)
        await service.setCommentsHandler { _ in
            let json = #"{"onResponseReceivedEndpoints":[{"appendContinuationItemsAction":{"continuationItems":[null,{"commentRenderer":{"commentId":"q","contentText":{"simpleText":"OK"}}}]}}]}"#
            return try InnerTubeParsers.parseComments(data: Data(json.utf8))
        }
        await watch.reload(using: service)
        let ids = watch.comments.map(\.id)
        let error = watch.commentsError != nil
        let token = watch.commentsContinuation
        #expect(ids == ["p"] && error && token == "root")
    }

    @Test func explicitOtherWatchEndpointCannotLikeRequestedVideo() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let watch = open(app,a)
        await service.setWatchDetailsHandler { id in
            let button = #"{"segmentedLikeDislikeButtonRenderer":{"likeButton":{"toggleButtonRenderer":{"isToggled":true}}}}"#
            let primary = #"{"videoPrimaryInfoRenderer":{"title":{"simpleText":"Beta"},"videoActions":{"menuRenderer":{"topLevelButtons":[\#(button)]}}}}"#
            let payload = #"{"currentVideoEndpoint":{"watchEndpoint":{"videoId":"B"}},"contents":{"twoColumnWatchNextResults":{"results":{"results":{"contents":[\#(primary)]}}}}}"#
            return try InnerTubeParsers.parseWatchDetails(videoId: id, data: Data(payload.utf8))
        }
        await watch.loadDetails(using: service)
        let title = watch.details?.title
        let liked = watch.isLiked
        await watch.toggleLike(using: service)
        let sent = await service.likedActions.map { $0.videoId + "=" + String($0.liked) }
        #expect(title != "Beta" && !liked && sent == ["A=true"])
    }

    // T1 watch details, T2 full list, T3 partial list. Both store assignments
    // and all 6 completion orders. The test service records real command arguments.
    @Test func threeIndependentReadersAndNextCommand() async {
        defer { try? FileManager.default.removeItem(at: root) }
        var wrong = [String]()
        var total = 0
        for fullIsSidebar in [true,false] {
            for present in [true,false] {
                for order in [[0,1,2],[0,2,1],[1,0,2],[1,2,0],[2,0,1],[2,1,0]] {
                    total += 1
                    let app = makeApp("test\(total)")
                    let watch = open(app,a)
                    let feed = app.feedStore(for: .watchLater)
                    let (head,other) = (a,b)
                    let gates = [AsyncGate(), AsyncGate(), AsyncGate()]
                    await service.setWatchDetailsHandler { id in
                        await gates[0].arriveAndWaitForRelease()
                        return WatchDetails(videoId: id, title: "A", channelName: "One", isSavedToWatchLater: !present)
                    }
                    let details = Task { await watch.loadDetails(using: service) }
                    await gates[0].waitUntilArrived()
                    await service.setPlaylistFeedHandler { _, _ in
                        await gates[1].arriveAndWaitForRelease()
                        return FeedPage(items: present ? [head] : [])
                    }
                    let full = Task {
                        if fullIsSidebar { await app.loadSidebarMetadata(force: true) }
                        else { await feed.refresh(using: service) }
                    }
                    await gates[1].waitUntilArrived()
                    await service.setPlaylistFeedHandler { _, _ in
                        await gates[2].arriveAndWaitForRelease()
                        return FeedPage(items: [other], continuation: "more")
                    }
                    let partial = Task {
                        if fullIsSidebar { await feed.refresh(using: service) }
                        else { await app.loadSidebarMetadata(force: true) }
                    }
                    await gates[2].waitUntilArrived()
                    let work = [details, full, partial]
                    for i in order {
                        await gates[i].release()
                        await work[i].value
                    }
                    let flag = watch.isSavedToWatchLater
                    let known = app.isVideoInWatchLater("A")
                    let bKnown = app.isVideoInWatchLater("B")
                    let count = await service.watchLaterActions.count
                    await watch.toggleWatchLater(using: service)
                    let sent = await service.watchLaterActions.dropFirst(count).map(\.add)
                    if flag != present || known != present || !bKnown || sent != [!present] {
                        wrong.append("sidebarFull=\(fullIsSidebar) A=\(present) \(order) got \(flag),\(known),\(bKnown),\(sent)")
                    }
                }
            }
        }
        #expect(total == 24 && wrong.isEmpty, "\(wrong)")
    }

    @Test func returningAfterFirstTaskEndedRestartsDetails() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        app.openVideo(a)
        let tab = try #require(app.activeVideoTab)
        let watch = app.watchStore(for: tab)
        let gate = AsyncGate()
        await service.setWatchDetailsHandler { id in
            await gate.arriveAndWaitForRelease()
            return WatchDetails(videoId: id, title: "A", channelName: "One", isSavedToWatchLater: true)
        }
        let first = Task { await watch.loadDetails(using: service) }
        await gate.waitUntilArrived()
        app.selectBrowseTab()
        first.cancel()
        await gate.release()
        await first.value
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "A", channelName: "One", isSavedToWatchLater: true)
        }
        app.selectVideoTab(tab.id)
        let returned = app.watchStore(for: tab)
        if returned.details == nil { await returned.loadDetails(using: service) }
        let saved = returned.isSavedToWatchLater
        await returned.toggleWatchLater(using: service)
        let sent = await service.watchLaterActions.map(\.add)
        #expect(saved && sent == [false])
    }

    @Test func cancellationErrorAfterReturnDoesNotLeaveBlankState() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        app.openVideo(a)
        let tab = try #require(app.activeVideoTab)
        let watch = app.watchStore(for: tab)
        let gate = AsyncGate()
        await service.setWatchDetailsHandler { _ in
            await gate.arriveAndWaitForRelease()
            throw CancellationError()
        }
        let first = Task { await watch.loadDetails(using: service) }
        await gate.waitUntilArrived()
        app.selectBrowseTab()
        first.cancel()
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "A", channelName: "One", isSavedToWatchLater: true)
        }
        app.selectVideoTab(tab.id)
        let returned = app.watchStore(for: tab)
        if returned.details == nil { await returned.loadDetails(using: service) }
        await gate.release()
        await first.value
        let loaded = returned.details != nil
        let retry = returned.detailsError != nil
        let pending = returned.isLoadingDetails
        #expect(loaded || retry || pending)
    }

    @Test func confirmationFromWatchAfterCancellationControl() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let watch = open(app,a)
        let gate = AsyncGate()
        await service.setEditWatchLaterHandler { _, _ in await gate.arriveAndWaitForRelease() }
        let save = Task { await watch.toggleWatchLater(using: service) }
        await gate.waitUntilArrived()
        save.cancel()
        await gate.release()
        await save.value
        let flags = [watch.isSavedToWatchLater, app.isVideoInWatchLater("A")]
        await service.setEditWatchLaterHandler(nil)
        await watch.toggleWatchLater(using: service)
        let sent = await service.watchLaterActions.map(\.add)
        #expect(flags == [true,true] && sent == [true,false])
    }

    @Test func unknownEntityStatusDoesNotOverrideExplicitLike() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let watch = open(app, a)
        await service.setWatchDetailsHandler { id in
            let button = #"{"segmentedLikeDislikeButtonRenderer":{"likeButton":{"toggleButtonRenderer":{"isToggled":true}}}}"#
            let primary = #"{"videoPrimaryInfoRenderer":{"title":{"simpleText":"Alpha"},"videoActions":{"menuRenderer":{"topLevelButtons":[\#(button)]}}}}"#
            let entity = #"{"payload":{"likeStatusEntity":{"videoId":"A","likeStatus":"UNKNOWN"}}}"#
            let payload = #"{"frameworkUpdates":{"entityBatchUpdate":{"mutations":[\#(entity)]}},"contents":{"twoColumnWatchNextResults":{"results":{"results":{"contents":[\#(primary)]}}}}}"#
            return try InnerTubeParsers.parseWatchDetails(videoId: id, data: Data(payload.utf8))
        }
        await watch.loadDetails(using: service)
        let liked = watch.isLiked
        await watch.toggleLike(using: service)
        let sent = await service.likedActions.map(\.liked)
        #expect(liked && sent == [false])
    }

    @Test func sectionWrappedPlaylistRowsViaClient() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SectionRows.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = InnerTubeClient(credentials: app.auth.credentials, session: session)
        let page = try? await client.fetchPlaylist(playlistId: "WL", continuation: nil)
        let ids = page?.items.map(\.id)
        #expect(ids == ["B"] && page?.continuation == "page2")
    }

    private final class SectionRows: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                  headerFields: ["Content-Type":"application/json"]) else { return }
            let data = Data(#"""
            {"contents":{"sectionListRenderer":{"contents":[{"itemSectionRenderer":{"contents":[
              {"playlistVideoRenderer":{"videoId":"B","title":{"simpleText":"Beta"}}},
              {"continuationItemRenderer":{"continuationEndpoint":{"continuationCommand":{"token":"page2"}}}}
            ]}}]}}}
            """#.utf8)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    private func withOfflinePlayer(
        _ check: (AppState, YouTubeEmbedPlayerEngine) async throws -> Void
    ) async rethrows {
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
        try await check(app, player)
    }

    @Test(arguments: [false, true], [false, true])
    func watchLaterTapSurvivesImmediateAutoplay(savedA: Bool, savedB: Bool) async throws {
        try await withOfflinePlayer { app, player in
            app.updateWatchLaterStatus(videoId: a.id, saved: savedA)
            app.updateWatchLaterStatus(videoId: b.id, saved: savedB)
            app.openVideo(a)
            let tab = try #require(app.activeVideoTab)
            let watch = app.watchStore(for: tab)
            try #require(watch.isSavedToWatchLater == savedA)

            let work = try #require(app.performWatchAction(.toggleWatchLater, for: tab))
            // No actor hop between the tap and autoplay. A queued toggle would now target B.
            player.handlePlayerEvent(type: "videoChanged", videoId: b.id, title: b.title, duration: 220, time: 0)
            try #require(watch.activeVideoId == b.id && app.activeVideoTab?.video.id == b.id)
            await work.value

            let actions = await service.watchLaterActions
            #expect(actions.map(\.videoId) == [a.id])
            #expect(actions.map(\.add) == [!savedA])
            #expect(app.isVideoInWatchLater(a.id) == !savedA)
            #expect(app.isVideoInWatchLater(b.id) == savedB)
            #expect(watch.isSavedToWatchLater == savedB && watch.actionMessage == nil)
        }
    }

    @Test func likeAndSubscriptionTapsSurviveImmediateAutoplay() async throws {
        try await withOfflinePlayer { app, player in
            app.openVideo(a)
            let tab = try #require(app.activeVideoTab)
            let watch = app.watchStore(for: tab)
            let channelId = try #require(watch.activeChannelId)
            let like = try #require(app.performWatchAction(.toggleLike, for: tab))
            let subscription = try #require(app.performWatchAction(.toggleSubscription(channelId: channelId), for: tab))
            player.handlePlayerEvent(type: "videoChanged", videoId: b.id, title: b.title, duration: 220, time: 0)
            try #require(watch.activeVideoId == b.id)
            await like.value
            await subscription.value

            #expect(await service.likedActions.map(\.videoId) == [a.id])
            #expect(await service.subscriptionActions.map(\.channelId) == [channelId])
            let original = app.makeWatchStore(for: a)
            #expect(original.isLiked && original.isSubscribed)
            #expect(!watch.isLiked && !watch.isSubscribed)
        }
    }

    @Test func staleWatchButtonCannotRetargetAnAutoplayedTab() async throws {
        try await withOfflinePlayer { app, player in
            app.openVideo(a)
            let tab = try #require(app.activeVideoTab)
            let watch = app.watchStore(for: tab)
            player.handlePlayerEvent(type: "videoChanged", videoId: b.id, title: b.title, duration: 220, time: 0)
            try #require(watch.activeVideoId == b.id)

            let work = app.performWatchAction(.toggleWatchLater, for: tab)
            await work?.value
            #expect(work == nil)
            #expect(watch.activeVideoId == b.id)
            #expect(await service.watchLaterActions.isEmpty)
        }
    }

    @Test func reusedPlayerRestoresOtherTabsSavedZeroOnNormalPlay() async throws {
        try await withOfflinePlayer { app, player in
            app.openVideo(b)
            let other = try #require(app.activeVideoTab)
            player.handlePlayerEvent(type: "state", videoId: b.id, time: 40, stateCode: 1)
            app.seekInTab(other.id, to: 0)
            app.openVideo(a)
            player.handlePlayerEvent(type: "videoChanged", videoId: b.id, title: "B", duration: 220, time: 0)
            player.handlePlayerEvent(type: "state", videoId: b.id, time: 125, stateCode: 1)
            try #require(app.openVideoTabs.map(\.video.id) == ["B", "B"])
            try #require(!app.isTabLoadedInPlayer(other.id) && player.currentTime == 125)
            app.selectVideoTab(other.id)
            try #require(app.activeVideoTab?.session.currentTime == 0)
            app.activatePlayback(for: other.id)
            try #require(app.isTabLoadedInPlayer(other.id))
            let current = player.currentTime
            let stored = app.openVideoTabs.first { $0.id == other.id }?.session.currentTime
            #expect(current == 0)
            #expect(stored == current)
        }
    }
}
