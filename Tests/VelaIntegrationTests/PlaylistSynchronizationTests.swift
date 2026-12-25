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

    @Test func lateCompleteSidebarUpdatesMembershipAndDiskWithoutReplacingNewerCursor() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let feed = app.feedStore(for: .watchLater)
        let cache = SnapshotCache(directory: root.appendingPathComponent("cache"))
        let namespace = try #require(app.auth.credentials.cacheNamespace)
        let (prior, first, removed) = (a, b, c)
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [removed]) }
        await feed.refresh(using: service)

        let gate = AsyncGate()
        await service.setPlaylistFeedHandler { _, _ in
            await gate.arriveAndWaitForRelease()
            return FeedPage(items: [prior])
        }
        let sidebar = Task { await app.loadSidebarMetadata(force: true) }
        await gate.waitUntilArrived()
        await service.setPlaylistFeedHandler { _, token in
            if let token {
                #expect(token == "new-next")
                return FeedPage(items: [prior])
            }
            return FeedPage(items: [first], continuation: "new-next")
        }
        await feed.refresh(using: service)
        await gate.release()
        await sidebar.value

        #expect(feed.items == [first] && feed.continuation == "new-next")
        #expect(!feed.needsRefreshAfterInsertion)
        #expect(app.watchLaterVideoIDs == ["A", "B"])
        let saved = await cache.load(Set<String>.self, key: "watch_later_ids", namespace: namespace)
        #expect(saved == ["A", "B"])
        await feed.loadMore(using: service)
        #expect(feed.items == [first, prior] && feed.continuation == nil)
        #expect(app.watchLaterVideoIDs == ["A", "B"])
    }

    @Test func staleExplicitUnsubscribeCannotRevokeNewerSubscription() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let watch = app.watchStore(for: app.openVideoInBackgroundTab(a))
        let gate = AsyncGate()
        await service.setSubscriptionPageHandler {
            await gate.arriveAndWaitForRelease()
            return SubscriptionPage(channels: [], unsubscribedIDs: ["C1"])
        }
        let sidebar = Task { await app.loadSidebarMetadata(force: true) }
        await gate.waitUntilArrived()
        await watch.toggleSubscribe(using: service)
        await gate.release()
        await sidebar.value
        #expect(watch.isSubscribed && app.subscribedChannels.map(\.id) == ["C1"])
        await service.setChannelsHandler { [] }
        await app.loadSidebarMetadata(force: true)
        #expect(watch.isSubscribed && app.subscribedChannels.map(\.id) == ["C1"])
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

    @Test func returnBeforeBothReadsFinish() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        app.selectedDestination = .watchLater
        let feed = app.feedStore(for: .watchLater)
        let (old, latest) = (a, b)
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [old]) }
        await feed.loadIfNeeded(using: service)
        let oldGate = AsyncGate()
        let newGate = AsyncGate()
        await service.setPlaylistFeedHandler { _, _ in
            await oldGate.arriveAndWaitForRelease()
            return FeedPage(items: [old])
        }
        let oldRequest = Task { await app.refreshActiveFeed() }
        await oldGate.waitUntilArrived()
        app.handleSidebarDestinationActivated(.subscriptions)
        await service.setPlaylistFeedHandler { _, _ in
            await newGate.arriveAndWaitForRelease()
            return FeedPage(items: [latest])
        }
        let newRequest = Task { await app.refreshActiveFeed() }
        await newGate.waitUntilArrived()
        app.handleSidebarDestinationActivated(.watchLater)
        await feed.loadIfNeeded(using: service)
        await newGate.release()
        await newRequest.value
        await oldGate.release()
        await oldRequest.value
        try #require(app.activeFeedSource == .watchLater && !feed.isLoading && feed.continuation == nil)
        try #require(app.isVideoInWatchLater(latest.id) && !app.isVideoInWatchLater(old.id))
        #expect(feed.items.map(\.id) == ["B"])
        await feed.loadIfNeeded(using: service)
        #expect(feed.items.map(\.id) == ["B"])
    }

    @Test(arguments: [true, false])
    func newerHeadWhileGridIsVisible(refreshMovesRow: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        app.selectedDestination = .watchLater
        let feed = app.feedStore(for: .watchLater)
        let (head, other) = (a, b)
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [head]) }
        await feed.loadIfNeeded(using: service)
        let delayed = AsyncGate()
        await service.setPlaylistFeedHandler { _, _ in
            await delayed.arriveAndWaitForRelease()
            return FeedPage(items: [refreshMovesRow ? other : head], continuation: "original")
        }
        let refresh = Task { await feed.refresh(using: service) }
        await delayed.waitUntilArrived()
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [head], continuation: "current") }
        await app.loadSidebarMetadata(force: true)
        await delayed.release()
        await refresh.value
        // No navigation or extra appearance callback to trigger the repair.
        if refreshMovesRow {
            for _ in 0..<200 where feed.continuation != "current" {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        #expect(feed.items == [head])
        #expect(feed.continuation == (refreshMovesRow ? "current" : "original"))
        #expect(!feed.needsRefreshAfterInsertion)
        #expect(await service.fetchedPlaylistFeedIDs.count == (refreshMovesRow ? 4 : 3))
    }

    @Test func subscriptionKeepsOriginalOwnerWhenTabRetargets() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let watch = app.watchStore(for: app.openVideoInBackgroundTab(a))
        let gate = AsyncGate()
        await service.setSubscriptionHandler { _, _ in await gate.arriveAndWaitForRelease() }
        let subscribe = Task { await watch.toggleSubscribe(using: service) }
        await gate.waitUntilArrived()
        watch.retarget(to: b)
        await gate.release()
        await subscribe.value
        let channel = try #require(app.subscribedChannels.first)
        #expect(channel.id == "C1" && channel.title == "One")
        #expect(!watch.isSubscribed)
        #expect(app.makeWatchStore(for: a).isSubscribed)
    }

    @Test func tabReplacesOwnerEvenWhenVideoTitleDidNotChange() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let video = VideoItem(id: "A", title: "Alpha", channelName: "One", channelId: "C1",
                              channelAvatarURL: URL(string: "https://example.invalid/old"))
        let tab = app.openVideoInBackgroundTab(video)
        let watch = app.watchStore(for: tab)
        app.updateVideoTabMetadata(tabID: tab.id, videoId: "A", title: "Alpha", channelName: "", channelId: "C2")
        app.updateVideoTabMetadata(tabID: tab.id, videoId: "B", title: "Late", channelName: "Late", channelId: "C3")
        let current = try #require(app.openVideoTabs.first?.video)
        #expect(current.id == "A" && current.channelId == "C2")
        #expect(current.channelName.isEmpty && current.channelAvatarURL == nil)
        #expect(watch.activeChannelId == "C2" && watch.activeChannelAvatarURL == nil)
    }

    @Test func closedTabCannotReinsertSupersededChannel() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let tab = app.openVideoInBackgroundTab(a)
        let watch = app.watchStore(for: tab)
        let gate = AsyncGate()
        await service.setSubscriptionHandler { _, _ in await gate.arriveAndWaitForRelease() }
        let pending = Task { await watch.toggleSubscribe(using: service) }
        await gate.waitUntilArrived()
        app.closeVideoTab(tab.id)
        app.updateSubscriptionStatus(channelId: "C1", subscribed: false)
        await gate.release()
        await pending.value
        #expect(app.subscribedChannels.isEmpty)
        #expect(!app.makeWatchStore(for: a).isSubscribed)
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

    @Test(arguments: [true, false])
    func olderPageCannotOverrideExplicitUnsaved(detailsFinishFirst: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        app.selectedDestination = .watchLater
        let feed = app.feedStore(for: .watchLater)
        let (first, removed, newer) = (a, b, c)
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [first, removed], continuation: "old-2") }
        await feed.loadIfNeeded(using: service)
        try #require(feed.continuation == "old-2")
        let gate = AsyncGate()
        await service.setPlaylistFeedHandler { _, token in
            if token == nil { return FeedPage(items: [first], continuation: "new-2") }
            if token == "new-2" { return FeedPage(items: [newer]) }
            await gate.arriveAndWaitForRelease()
            return FeedPage(items: [newer])
        }
        // B is only on the old first page. No later response contains it.
        let more = Task { await feed.loadMore(using: service) }
        await gate.waitUntilArrived()
        app.handleSidebarDestinationActivated(.subscriptions)
        await app.refreshActiveFeed()
        app.handleSidebarDestinationActivated(.watchLater)
        app.openVideo(removed)
        let watch = app.watchStore(for: try #require(app.activeVideoTab))
        let detailsGate = AsyncGate()
        await service.setWatchDetailsHandler { id in
            await detailsGate.arriveAndWaitForRelease()
            return WatchDetails(videoId: id, title: "Beta", channelName: "Two", channelId: "C2", isSavedToWatchLater: false)
        }
        let details = Task { await watch.loadDetails(using: service) }
        await detailsGate.waitUntilArrived()
        if detailsFinishFirst {
            await detailsGate.release()
            await details.value
        }
        await gate.release()
        await more.value
        if !detailsFinishFirst {
            await detailsGate.release()
            await details.value
        }
        try #require(watch.details?.isSavedToWatchLater == false)
        #expect(!watch.isSavedToWatchLater)
        #expect(!app.isVideoInWatchLater(removed.id))
        #expect(feed.items == [first, newer])
        await watch.toggleWatchLater(using: service)
        let last = await service.watchLaterActions.last
        try #require(last?.videoId == removed.id)
        #expect(last?.add == true)
    }

    @Test func closedTabDetailsCannotUndoANewerSave() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let tab = app.openVideoInBackgroundTab(a)
        let watch = app.watchStore(for: tab)
        let gate = AsyncGate()
        await service.setWatchDetailsHandler { id in
            await gate.arriveAndWaitForRelease()
            return WatchDetails(videoId: id, title: "Alpha", channelName: "One", isSavedToWatchLater: false)
        }
        let load = Task { await watch.loadDetails(using: service) }
        await gate.waitUntilArrived()
        app.closeVideoTab(tab.id)
        await app.saveToWatchLater(videoId: a.id)
        await gate.release()
        await load.value
        #expect(app.isVideoInWatchLater(a.id))
    }

    @Test func failedWatchEditCannotUndoSuccessfulCardSave() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        app.openVideo(a)
        let tab = try #require(app.activeVideoTab)
        let watch = app.watchStore(for: tab)
        let gate = AsyncGate()
        await service.setEditWatchLaterHandler { _, _ in
            await gate.arriveAndWaitForRelease()
            throw URLError(.timedOut)
        }
        let click = Task { await watch.toggleWatchLater(using: service) }
        await gate.waitUntilArrived()
        app.selectBrowseTab()
        await service.setEditWatchLaterHandler(nil)
        await app.saveToWatchLater(videoId: a.id)
        await gate.release()
        await click.value
        app.selectVideoTab(tab.id)
        try #require(app.isVideoInWatchLater(a.id))
        #expect(watch.isSavedToWatchLater)
        #expect(watch.actionMessage == nil)
        await watch.toggleWatchLater(using: service)
        let actions = await service.watchLaterActions
        #expect(actions.map(\.add) == [true, true, false])
    }

    @Test(arguments: [true, false])
    func detailsCannotUndoNewerChannelConfirmation(initiallyKnown: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let item = VideoItem(id: "A2", title: "Item", channelName: "One", channelId: initiallyKnown ? "C1" : nil)
        let first = app.watchStore(for: app.openVideoInBackgroundTab(item))
        let second = app.watchStore(for: app.openVideoInBackgroundTab(a))
        let gate = AsyncGate()
        await service.setWatchDetailsHandler { id in
            await gate.arriveAndWaitForRelease()
            return WatchDetails(videoId: id, title: "Item", channelName: "One", channelId: "C1", isSubscribed: false)
        }
        let load = Task { await first.loadDetails(using: service) }
        await gate.waitUntilArrived()
        await second.toggleSubscribe(using: service)
        await gate.release()
        await load.value
        try #require(first.details?.channelId == "C1" && second.isSubscribed)
        try #require(app.subscribedChannels.contains { $0.id == "C1" })
        #expect(first.isSubscribed)
        await first.toggleSubscribe(using: service)
        let actions = await service.subscriptionActions
        #expect(actions.map(\.subscribe) == [true, false])
    }

    @Test func reselectSubscriptionsDoesNotRefreshAnInvisibleFeed() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let all = app.feedStore(for: .subscriptions)
        await all.refresh(using: service)
        let channel = ChannelSummary(id: "C1", title: "One")
        app.openChannel(channel)
        let visible = app.feedStore(for: .channel(channel))
        let (old, fresh) = (a, c)
        await service.setChannelVideosHandler { _, _ in FeedPage(items: [old]) }
        await visible.loadIfNeeded(using: service)
        let before = all.lastRefreshedAt
        await service.setChannelVideosHandler { _, _ in FeedPage(items: [fresh]) }
        app.handleSidebarDestinationActivated(.subscriptions)
        for _ in 0..<1000 {
            if before != all.lastRefreshedAt || visible.items == [fresh] { break }
            await Task.yield()
        }
        try #require(before != all.lastRefreshedAt || visible.items == [fresh])
        #expect(app.activeFeedSource == .channel(channel))
        #expect(visible.items == [fresh])
        #expect(all.lastRefreshedAt == before)
    }

    @Test(arguments: [
        #"{"showNotificationAction":{}}"#,
        #"{"appendContinuationItemsAction":{"continuationItems":[{"continuationItemRenderer":{}}]}}"#
    ])
    func invalidContinuationKeepsPreviousIDs(command: String) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = makeApp()
        let feed = app.feedStore(for: .watchLater)
        let (saved, first) = (a, b)
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [saved]) }
        await feed.refresh(using: service)
        await service.setPlaylistFeedHandler { _, token in
            if token == nil { return FeedPage(items: [first], continuation: "p2") }
            let data = Data(#"{"onResponseReceivedActions":[\#(command)]}"#.utf8)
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
        #expect(first.isSubscribed && second.isSubscribed)
        await gate.release()
        await pending.value

        let actions = await service.subscriptionActions
        try #require(actions.map(\.subscribe) == [true, false, true])
        #expect(app.subscribedChannels.contains { $0.id == "C1" })
        #expect(first.isSubscribed && second.isSubscribed)
        #expect(first.actionMessage == nil)
    }
}
