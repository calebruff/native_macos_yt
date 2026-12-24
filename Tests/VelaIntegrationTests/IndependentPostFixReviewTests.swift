import Foundation
import Testing
@testable import VelaCore
@testable import VelaState
@testable import VelaPlayback

@Suite("Independent post-fix review")
@MainActor
struct IndependentPostFixReviewTests {
    @Test func emptyPrimaryWatchResponseKeepsLoadedDetails() async throws {
        let service = MockInnerTubeService()
        let watch = WatchStore(video: VideoItem(id: "test-A", title: "A", channelName: "One"))
        let comment = CommentItem(id: "one", authorName: "Example", publishedText: "Today", contentText: "Test")
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "A", descriptionText: "Description", channelName: "One", isLiked: true, commentsContinuation: "page1")
        }
        await service.setCommentsHandler { _ in CommentsPage(items: [comment]) }
        await watch.loadDetails(using: service)
        await watch.loadInitialCommentsIfNeeded(using: service)
        try #require(watch.details?.descriptionText == "Description" && watch.comments == [comment])
        await service.setWatchDetailsHandler { id in
            try InnerTubeParsers.parseWatchDetails(videoId: id, data: Data(#"{"contents":{"twoColumnWatchNextResults":{"results":{"results":{"contents":[]}}}}}"#.utf8))
        }
        await watch.reload(using: service)
        #expect(watch.detailsError != nil)
        #expect(watch.details?.descriptionText == "Description")
        #expect(watch.comments == [comment])
    }

    @Test func olderSuccessfulWatchRemovalCannotOverwriteLaterCardSave() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshots = SnapshotCache(directory: root.appendingPathComponent("cache"))
        let thumbs = ThumbnailPipeline(diskDirectory: root.appendingPathComponent("images"))
        let service = MockInnerTubeService()
        let auth = MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let app = AppState(innerTube: service, playerEngine: MockPlaybackEngine(), auth: auth, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let video = VideoItem(id: "test-A", title: "A", channelName: "One", channelId: "C1")
        app.updateWatchLaterStatus(videoId: video.id, saved: true)
        app.openVideo(video)
        let watch = app.watchStore(for: try #require(app.activeVideoTab))
        try #require(watch.isSavedToWatchLater)
        let oldGate = AsyncGate()
        await service.setEditWatchLaterHandler { _, add in
            if !add { await oldGate.arriveAndWaitForRelease() }
        }
        let earlier = Task { await watch.toggleWatchLater(using: service) }
        await oldGate.waitUntilArrived()
        await app.saveToWatchLater(videoId: video.id)
        #expect(app.isVideoInWatchLater(video.id))
        await oldGate.release()
        await earlier.value
        #expect(app.isVideoInWatchLater(video.id))
        #expect(watch.isSavedToWatchLater)
    }

    @Test func missingSubscriptionStatusDoesNotForgetAlreadyConfirmedSameChannel() async throws {
        let service = MockInnerTubeService()
        let watch = WatchStore(video: VideoItem(id: "A", title: "A", channelName: "One", channelId: "C1"))
        watch.syncExternalSubscriptionState(for: "C1", subscribed: true, operationVersion: 1)
        try #require(watch.isSubscribed)
        watch.retarget(to: VideoItem(id: "B", title: "B", channelName: "One", channelId: "C1"))
        await service.setWatchDetailsHandler { id in WatchDetails(videoId: id, title: "B", channelName: "One", channelId: "C1") }
        await watch.loadDetails(using: service)
        #expect(watch.details?.subscriptionStatus == nil)
        #expect(watch.isSubscribed)
    }

    @Test func loadMoreFailureExposesErrorWithoutDroppingContinuation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = MockInnerTubeService()
        let feed = FeedStore(source: .home, snapshotCache: SnapshotCache(directory: root.appendingPathComponent("cache")), thumbnailPipeline: ThumbnailPipeline(diskDirectory: root.appendingPathComponent("images")))
        let item = VideoItem(id: "A", title: "Alpha", channelName: "One")
        await service.setHomeHandler { token in
            if token == nil { return FeedPage(items: [item], continuation: "p2") }
            throw URLError(.timedOut)
        }
        await feed.refresh(using: service)
        await feed.loadMore(using: service)
        #expect(feed.items == [item] && feed.continuation == "p2")
        #expect(feed.paginationErrorMessage != nil)
        let second = VideoItem(id: "B", title: "Beta", channelName: "One")
        await service.setHomeHandler { _ in FeedPage(items: [second]) }
        await feed.loadMore(using: service)
        #expect(feed.items == [item, second] && feed.continuation == nil)
        #expect(feed.paginationErrorMessage == nil)
    }
}

extension IndependentPostFixReviewTests {
    @Test func malformedPlaylistRowsCannotClearExistingWatchLater() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshots = SnapshotCache(directory: root.appendingPathComponent("cache"))
        let thumbs = ThumbnailPipeline(diskDirectory: root.appendingPathComponent("images"))
        let service = MockInnerTubeService()
        let auth = MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let app = AppState(innerTube: service, playerEngine: MockPlaybackEngine(), auth: auth, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let a = VideoItem(id: "test-A", title: "A", channelName: "One")
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [a]) }
        let feed = app.feedStore(for: .watchLater)
        await feed.refresh(using: service)
        try #require(feed.items == [a] && app.isVideoInWatchLater(a.id))
        await service.setPlaylistFeedHandler { _, _ in
            try InnerTubeParsers.parseFeed(data: Data(#"{"contents":{"playlistVideoListRenderer":{"contents":[{"playlistVideoRenderer":{"title":{"simpleText":"Incomplete item"}}}]}}}"#.utf8), allowShelfSections: false)
        }
        await feed.refresh(using: service)
        #expect(feed.items == [a])
        #expect(app.isVideoInWatchLater(a.id))
        #expect(feed.refreshErrorMessage != nil)
    }

    @Test func freshTabUsesConfirmedSubscriptionIfDetailsOmitStatus() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshots = SnapshotCache(directory: root.appendingPathComponent("cache"))
        let thumbs = ThumbnailPipeline(diskDirectory: root.appendingPathComponent("images"))
        let service = MockInnerTubeService()
        let auth = MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let app = AppState(innerTube: service, playerEngine: MockPlaybackEngine(), auth: auth, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        app.openVideo(VideoItem(id: "A", title: "A", channelName: "One", channelId: "C1"))
        let first = app.watchStore(for: try #require(app.activeVideoTab))
        await service.setWatchDetailsHandler { id in WatchDetails(videoId: id, title: "A", channelName: "One", channelId: "C1", isSubscribed: false) }
        await first.loadDetails(using: service)
        await first.toggleSubscribe(using: service)
        try #require(first.isSubscribed)
        app.openVideo(VideoItem(id: "B", title: "B", channelName: "One", channelId: "C1"))
        let second = app.watchStore(for: try #require(app.activeVideoTab))
        await service.setWatchDetailsHandler { id in WatchDetails(videoId: id, title: "B", channelName: "One", channelId: "C1") }
        await second.loadDetails(using: service)
        #expect(second.isSubscribed)
        await second.toggleSubscribe(using: service)
        let last = await service.subscriptionActions.last
        #expect(last?.subscribe == false)
    }
}

extension IndependentPostFixReviewTests {
    @Test func otherVideoMenuActionCannotRemoveCurrentVideoFromSharedWatchLater() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshots = SnapshotCache(directory: root.appendingPathComponent("cache"))
        let thumbs = ThumbnailPipeline(diskDirectory: root.appendingPathComponent("images"))
        let service = MockInnerTubeService()
        let auth = MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let app = AppState(innerTube: service, playerEngine: MockPlaybackEngine(), auth: auth, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let video = VideoItem(id: "A", title: "A", channelName: "One")
        await service.setPlaylistFeedHandler { _, _ in FeedPage(items: [video]) }
        let feed = app.feedStore(for: .watchLater)
        await feed.refresh(using: service)
        try #require(app.isVideoInWatchLater(video.id) && feed.items == [video])
        app.openVideo(video)
        let watch = app.watchStore(for: try #require(app.activeVideoTab))
        await service.setWatchDetailsHandler { id in
            let json = """
            {"contents":{"twoColumnWatchNextResults":{"results":{"results":{"contents":[{"videoPrimaryInfoRenderer":{"title":{"simpleText":"A"},"videoActions":{"menuRenderer":{"items":[{"menuServiceItemRenderer":{"serviceEndpoint":{"playlistEditEndpoint":{"playlistId":"WL","actions":[{"action":"ACTION_ADD_VIDEO","addedVideoId":"B"}]}}}}]}}}}]}}}}}
            """
            return try InnerTubeParsers.parseWatchDetails(videoId: id, data: Data(json.utf8))
        }
        await watch.loadDetails(using: service)
        try #require(watch.details != nil)
        #expect(app.isVideoInWatchLater(video.id))
        #expect(feed.items == [video])
    }
}
