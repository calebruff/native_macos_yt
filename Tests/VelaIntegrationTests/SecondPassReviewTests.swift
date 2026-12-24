import Foundation
import Testing
@testable import VelaCore
@testable import VelaState
@testable import VelaPlayback

@Suite("Second pass review after the seven fixes")
@MainActor
struct SecondPassReviewTests {
    @Test func titleOnlyDetailsDoNotErasePreviousDescriptionOrComments() async throws {
        let service = MockInnerTubeService()
        let watch = WatchStore(video: VideoItem(id: "A", title: "A", channelName: "One"))
        let comment = CommentItem(id: "c", authorName: "Example", publishedText: "Now", contentText: "Test")
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "A", descriptionText: "Original", channelName: "One", commentsContinuation: "p1")
        }
        await service.setCommentsHandler { _ in CommentsPage(items: [comment]) }
        await watch.loadDetails(using: service)
        await watch.loadInitialCommentsIfNeeded(using: service)
        try #require(watch.comments == [comment])
        await service.setWatchDetailsHandler { id in
            let json = #"{"contents":{"twoColumnWatchNextResults":{"results":{"results":{"contents":[{"videoPrimaryInfoRenderer":{"title":{"simpleText":"Renamed"}}}]}}}}}"#
            return try InnerTubeParsers.parseWatchDetails(videoId: id, data: Data(json.utf8))
        }
        await watch.reload(using: service)
        #expect(watch.details?.title == "Renamed")
        #expect(watch.details?.descriptionText == "Original")
        #expect(watch.comments == [comment])
    }

    @Test func malformedPlaylistRowWithNoTitleCannotClaimEmptyCollection() throws {
        let response = #"{"contents":{"playlistVideoListRenderer":{"contents":[{"playlistVideoRenderer":{"videoId":"A"}}]}}}"#
        #expect(throws: InnerTubeError.self) {
            try InnerTubeParsers.parseFeed(data: Data(response.utf8), allowShelfSections: false)
        }
    }

    @Test func genericMenuActionWithNoTargetIsNotWatchLaterEvidence() throws {
        let response = #"{"contents":{"twoColumnWatchNextResults":{"results":{"results":{"contents":[{"videoPrimaryInfoRenderer":{"title":{"simpleText":"A"},"videoActions":{"menuRenderer":{"items":[{"menuServiceItemRenderer":{"serviceEndpoint":{"playlistEditEndpoint":{"playlistId":"WL","actions":[{"action":"ACTION_ADD_VIDEO"}]}}}}]}}}}]}}}}}"#
        let details = try InnerTubeParsers.parseWatchDetails(videoId: "A", data: Data(response.utf8))
        #expect(details.isSavedToWatchLater == nil)
    }

    @Test func staleFailureCannotDisplayErrorAfterLaterCardSave() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshots = SnapshotCache(directory: root.appendingPathComponent("cache"))
        let thumbs = ThumbnailPipeline(diskDirectory: root.appendingPathComponent("images"))
        let service = MockInnerTubeService()
        let auth = MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let app = AppState(innerTube: service, playerEngine: MockPlaybackEngine(), auth: auth, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let video = VideoItem(id: "A", title: "A", channelName: "One")
        app.updateWatchLaterStatus(videoId: video.id, saved: true)
        app.openVideo(video)
        let watch = app.watchStore(for: try #require(app.activeVideoTab))
        let oldGate = AsyncGate()
        await service.setEditWatchLaterHandler { _, add in
            if !add {
                await oldGate.arriveAndWaitForRelease()
                throw URLError(.timedOut)
            }
        }
        let earlier = Task { await watch.toggleWatchLater(using: service) }
        await oldGate.waitUntilArrived()
        await app.saveToWatchLater(videoId: video.id)
        await oldGate.release()
        await earlier.value
        #expect(watch.isSavedToWatchLater && app.isVideoInWatchLater(video.id))
        #expect(watch.actionMessage == nil)
    }

    @Test func newerExplicitSidebarMembershipWinsOverOldUnsubscribeConfirmation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshots = SnapshotCache(directory: root.appendingPathComponent("cache"))
        let thumbs = ThumbnailPipeline(diskDirectory: root.appendingPathComponent("images"))
        let service = MockInnerTubeService()
        let auth = MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let app = AppState(innerTube: service, playerEngine: MockPlaybackEngine(), auth: auth, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        app.updateSubscriptionStatus(channelId: "C1", subscribed: false)
        await service.setChannelsHandler { [ChannelSummary(id: "C1", title: "One")] }
        await app.loadSidebarMetadata(force: true)
        try #require(app.subscribedChannels.contains { $0.id == "C1" })
        let watch = app.makeWatchStore(for: VideoItem(id: "B", title: "B", channelName: "One", channelId: "C1"))
        await service.setWatchDetailsHandler { id in WatchDetails(videoId: id, title: "B", channelName: "One", channelId: "C1") }
        await watch.loadDetails(using: service)
        #expect(watch.isSubscribed)
    }
}

extension SecondPassReviewTests {
    @Test func explicitEmptyDescriptionAndZeroCommentsDoClearOldData() async throws {
        let service = MockInnerTubeService()
        let watch = WatchStore(video: VideoItem(id: "A", title: "A", channelName: "One"))
        let comment = CommentItem(id: "c", authorName: "Example", publishedText: "Now", contentText: "Test")
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "A", descriptionText: "Original", channelName: "One", commentsContinuation: "p1")
        }
        await service.setCommentsHandler { _ in CommentsPage(items: [comment]) }
        await watch.loadDetails(using: service)
        await watch.loadInitialCommentsIfNeeded(using: service)
        try #require(watch.comments == [comment])
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "A", descriptionText: "", channelName: "One",
                         commentsCountText: "0", descriptionWasPresent: true, commentsAvailabilityKnown: true)
        }
        await watch.reload(using: service)
        #expect(watch.details?.descriptionText == "")
        #expect(watch.comments.isEmpty && watch.commentsContinuation == nil)
    }

    @Test func olderCardSaveDoesNotReplayAfterLaterWatchRemoval() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshots = SnapshotCache(directory: root.appendingPathComponent("cache"))
        let thumbs = ThumbnailPipeline(diskDirectory: root.appendingPathComponent("images"))
        let service = MockInnerTubeService()
        let auth = MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let app = AppState(innerTube: service, playerEngine: MockPlaybackEngine(), auth: auth, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let video = VideoItem(id: "A", title: "A", channelName: "One")
        app.updateWatchLaterStatus(videoId: video.id, saved: true)
        app.openVideo(video)
        let watch = app.watchStore(for: try #require(app.activeVideoTab))
        let gate = AsyncGate()
        await service.setEditWatchLaterHandler { _, add in
            if add { await gate.arriveAndWaitForRelease() }
        }
        let older = Task { await app.saveToWatchLater(videoId: video.id) }
        await gate.waitUntilArrived()
        await watch.toggleWatchLater(using: service)
        try #require(!app.isVideoInWatchLater(video.id) && !watch.isSavedToWatchLater)
        await gate.release()
        await older.value
        #expect(!app.isVideoInWatchLater(video.id) && !watch.isSavedToWatchLater)
    }
}
