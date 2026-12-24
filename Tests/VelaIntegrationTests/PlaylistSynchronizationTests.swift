import Foundation
import Testing
@testable import VelaCore
@testable import VelaState
@testable import VelaPlayback

@Suite("Watch Later and subscription synchronization")
@MainActor
struct PlaylistSynchronizationTests {
    private let service = MockInnerTubeService()
    private let a = VideoItem(id: "A", title: "Alpha", channelName: "One", channelId: "C1")
    private let b = VideoItem(id: "B", title: "Beta", channelName: "Two", channelId: "C2")
    private let c = VideoItem(id: "C", title: "Gamma", channelName: "Three", channelId: "C3")
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    private func makeApp() -> AppState {
        let snapshots = SnapshotCache(directory: root.appendingPathComponent("cache"))
        let thumbs = ThumbnailPipeline(diskDirectory: root.appendingPathComponent("images"))
        let auth = MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs)
        return AppState(
            innerTube: service, playerEngine: MockPlaybackEngine(), auth: auth,
            snapshotCache: snapshots, thumbnailPipeline: thumbs
        )
    }

    @Test(arguments: [true, false])
    func firstLoadUsesNewerCompleteSidebarPage(firstRequestFails: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        app.selectedDestination = .watchLater
        let feed = app.feedStore(for: .watchLater)
        let gate = AsyncGate()
        let item = a
        await service.setPlaylistFeedHandler { _, _ in
            await gate.arriveAndWaitForRelease()
            if firstRequestFails { throw URLError(.timedOut) }
            return FeedPage(items: [item])
        }
        let first = Task { await feed.loadIfNeeded(using: service) }
        await gate.waitUntilArrived()
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [item]) }
        await app.loadSidebarMetadata(force: true)
        #expect(!feed.isLoading)
        await gate.release()
        await first.value
        try #require(app.isVideoInWatchLater(item.id))
        #expect(feed.items == [item])
        #expect(feed.errorMessage == nil && feed.refreshErrorMessage == nil)
    }

    @Test func earlierSidebarCannotCancelNewerRefresh() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let feed = app.feedStore(for: .watchLater)
        let (older, newer) = (a, b)
        let sidebarGate = AsyncGate()
        let refreshGate = AsyncGate()
        await service.setPlaylistFeedHandler { _, _ in
            await sidebarGate.arriveAndWaitForRelease()
            return FeedPage(items: [older])
        }
        let sidebar = Task { await app.loadSidebarMetadata(force: true) }
        await sidebarGate.waitUntilArrived()
        await service.setPlaylistFeedHandler { _, _ in
            await refreshGate.arriveAndWaitForRelease()
            return FeedPage(items: [newer])
        }
        let refresh = Task { await feed.refresh(using: service) }
        await refreshGate.waitUntilArrived()
        await sidebarGate.release()
        await sidebar.value
        #expect(feed.isLoading)
        await refreshGate.release()
        await refresh.value
        await feed.loadIfNeeded(using: service)
        #expect(feed.items == [newer])
        #expect(app.isVideoInWatchLater(newer.id))
        #expect(!app.isVideoInWatchLater(older.id))
    }

    @Test func completeSidebarReplacesOldContinuation() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        app.selectedDestination = .watchLater
        let feed = app.feedStore(for: .watchLater)
        let (first, second) = (a, b)
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [first], continuation: "p2") }
        await feed.loadIfNeeded(using: service)
        try #require(feed.continuation == "p2")
        // The newer read includes the same two videos in a single response.
        await service.setPlaylistFeedHandler { _, token in
            token == nil ? FeedPage(items: [first, second]) : FeedPage(items: [second])
        }
        app.handleSidebarDestinationActivated(.subscriptions)
        await app.refreshActiveFeed()
        try #require(app.isVideoInWatchLater(second.id))
        app.handleSidebarDestinationActivated(.watchLater)
        await feed.loadIfNeeded(using: service)
        let reads = await service.fetchedPlaylistFeedIDs.count
        await feed.loadMore(using: service)
        #expect(feed.items == [first, second])
        #expect(feed.continuation == nil)
        #expect(await service.fetchedPlaylistFeedIDs.count == reads)
    }

    @Test func completeSidebarSupersedesInFlightPageAndPreservesLocalRemoval() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let feed = app.feedStore(for: .watchLater)
        let (first, obsolete, added) = (a, b, c)
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [first], continuation: "p2") }
        await feed.loadIfNeeded(using: service)
        try #require(feed.continuation == "p2")

        let moreGate = AsyncGate()
        let sidebarGate = AsyncGate()
        await service.setPlaylistFeedHandler { _, token in
            if token != nil {
                await moreGate.arriveAndWaitForRelease()
                return FeedPage(items: [obsolete])
            }
            await sidebarGate.arriveAndWaitForRelease()
            return FeedPage(items: [first, added])
        }
        let more = Task { await feed.loadMore(using: service) }
        await moreGate.waitUntilArrived()
        let sidebar = Task { await app.loadSidebarMetadata(force: true) }
        await sidebarGate.waitUntilArrived()
        app.updateWatchLaterStatus(videoId: first.id, saved: false)
        await sidebarGate.release()
        await sidebar.value
        #expect(!feed.isLoadingMore)
        await moreGate.release()
        await more.value

        #expect(feed.items == [added] && feed.continuation == nil)
        #expect(!app.isVideoInWatchLater(first.id))
        #expect(!app.isVideoInWatchLater(obsolete.id))
        #expect(app.isVideoInWatchLater(added.id))
    }

    @Test func supersededTraversalCannotClearNewerExplicitWatchState() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let feed = app.feedStore(for: .watchLater)
        app.selectedDestination = .watchLater
        let oldPage = AsyncGate()
        let (first, oldLast, added) = (a, b, c)
        await service.setPlaylistFeedHandler { _, token in
            token == nil ? FeedPage(items: [first], continuation: "old-p2") : FeedPage(items: [oldLast])
        }
        await feed.refresh(using: service)
        // The newer playlist also includes C on a later page. The original token predates the addition.
        await service.setPlaylistFeedHandler { _, token in
            if token == nil { return FeedPage(items: [first], continuation: "new-p2") }
            if token == "new-p2" { return FeedPage(items: [oldLast, added]) }
            await oldPage.arriveAndWaitForRelease()
            return FeedPage(items: [oldLast])
        }
        app.handleSidebarDestinationActivated(.subscriptions)
        await app.refreshActiveFeed()
        app.handleSidebarDestinationActivated(.watchLater)
        let loadingMore = Task { await feed.loadMore(using: service) }
        await oldPage.waitUntilArrived()
        app.openVideo(added)
        let watch = app.watchStore(for: try #require(app.activeVideoTab))
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "Gamma", channelName: "Three", channelId: "C3", isSavedToWatchLater: true)
        }
        await watch.loadDetails(using: service)
        let explicitState = watch.isSavedToWatchLater
        await oldPage.release()
        await loadingMore.value
        try #require(explicitState && watch.details?.isSavedToWatchLater == true)
        #expect(watch.isSavedToWatchLater)
        await watch.toggleWatchLater(using: service)
        let edit = await service.watchLaterActions.last
        try #require(edit?.videoId == added.id)
        #expect(edit?.add == false)
    }

    @Test func cancellationWithLatePageStillAllowsReconciliation() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let feed = app.feedStore(for: .watchLater)
        let (stale, first, second) = (a, b, c)
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [stale]) }
        await feed.refresh(using: service)
        let gate = AsyncGate()
        await service.setPlaylistFeedHandler { _, token in
            if token == nil { return FeedPage(items: [first], continuation: "p2") }
            await gate.arriveAndWaitForRelease()
            return FeedPage(items: [second])
        }
        await feed.refresh(using: service)
        let request = Task { await feed.loadMore(using: service) }
        await gate.waitUntilArrived()
        request.cancel()
        await gate.release()
        await request.value
        try #require(feed.continuation == "p2" && app.isVideoInWatchLater(stale.id))
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [second]) }
        await feed.loadMore(using: service)
        try #require(feed.items == [first, second] && feed.continuation == nil)
        #expect(!app.isVideoInWatchLater(stale.id))
    }

    @Test func notificationInsteadOfContinuationKeepsPreviousIDs() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let feed = app.feedStore(for: .watchLater)
        let (saved, first) = (a, b)
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [saved]) }
        await feed.refresh(using: service)
        await service.setPlaylistFeedHandler { _, token in
            if token == nil { return FeedPage(items: [first], continuation: "p2") }
            let data = Data(#"""
            {"onResponseReceivedActions":[{"showNotificationAction":{}}]}
            """#.utf8)
            return try InnerTubeParsers.parseFeed(data: data, allowShelfSections: true)
        }
        await feed.refresh(using: service)
        try #require(app.isVideoInWatchLater(saved.id))
        await feed.loadMore(using: service)
        #expect(feed.continuation == "p2")
        #expect(app.isVideoInWatchLater(saved.id))
    }

    @Test("An older reply cannot leave a tab out of sync after all requests finish", arguments: [true, false])
    func subscriptionUsesLatestConfirmation(firstRequestFails: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let other = VideoItem(id: "A2", title: "Alpha 2", channelName: "One", channelId: "C1")
        let first = app.watchStore(for: app.openVideoInBackgroundTab(a))
        let second = app.watchStore(for: app.openVideoInBackgroundTab(other))
        let gate = AsyncGate()
        await service.setSubscriptionHandler { _, _ in
            await gate.arriveAndWaitForRelease()
            if firstRequestFails { throw URLError(.timedOut) }
        }

        let pending = Task { await first.toggleSubscribe(using: service) }
        await gate.waitUntilArrived()
        await service.setSubscriptionHandler(nil)
        await first.toggleSubscribe(using: service)
        await second.toggleSubscribe(using: service)
        await gate.release()
        await pending.value

        let actions = await service.subscriptionActions
        try #require(actions.map(\.subscribe) == [true, false, true])
        #expect(app.subscribedChannels.contains { $0.id == "C1" })
        #expect(first.isSubscribed && second.isSubscribed)
        #expect(first.actionMessage == nil)
    }
}
