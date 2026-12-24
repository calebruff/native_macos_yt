import Foundation
import Testing
@testable import VelaCore
@testable import VelaState

@Suite("Feed snapshots and comment pagination")
@MainActor
struct FeedAndCommentRecoveryTests {
    private let service = MockInnerTubeService()
    private let watch = WatchStore(video: VideoItem(id: "A", title: "Alpha", channelName: "One"))
    private let comment = CommentItem(id: "m", authorName: "User", publishedText: "Today", contentText: "Text")

    private func loadVideo() async {
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "Alpha", channelName: "One", channelId: "C1",
                         isSubscribed: true, isLiked: true, commentsContinuation: "p1")
        }
        await watch.loadDetails(using: service)
    }

    @Test func metadataOnlyReloadPreservesDetailsAndComments() async throws {
        await loadVideo()
        let item = comment
        await service.setCommentsHandler { _ in CommentsPage(items: [item]) }
        await watch.loadInitialCommentsIfNeeded(using: service)
        try #require(watch.comments == [item] && watch.isLiked && watch.isSubscribed)
        await service.setWatchDetailsHandler { id in
            try InnerTubeParsers.parseWatchDetails(videoId: id, data: Data(#"{"responseContext":{}}"#.utf8))
        }
        await watch.reload(using: service)
        #expect(watch.isLiked && watch.isSubscribed)
        #expect(watch.comments == [item])
        #expect(watch.detailsError != nil)

        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "Renamed", channelName: "One")
        }
        await watch.reload(using: service)
        #expect(watch.details?.title == "Renamed")
        #expect(watch.isLiked && watch.isSubscribed)
        #expect(watch.detailsError == nil)
    }

    @Test func emptyPagesAreBoundedAndCanBeContinuedManually() async throws {
        await loadVideo()
        let item = comment
        await service.setCommentsHandler { token in
            let index = Int(token.dropFirst()) ?? 0
            if index == 6 { return CommentsPage(items: [item]) }
            return CommentsPage(items: [], continuation: "p\(index + 1)")
        }
        await watch.loadInitialCommentsIfNeeded(using: service)
        try #require(watch.comments.isEmpty && watch.commentsContinuation == "p6")
        await watch.loadMoreComments(using: service)
        #expect(watch.comments == [item])
        #expect(watch.commentsContinuation == nil)
    }

    @Test func emptyInitialPageAndCyclicContinuation() async {
        await loadVideo()
        let item = comment
        await service.setCommentsHandler { token in
            if token == "p1" { return CommentsPage(items: [], continuation: "p2") }
            return CommentsPage(items: [item], continuation: "p1")
        }
        await watch.loadInitialCommentsIfNeeded(using: service)
        #expect(watch.comments == [item])
        #expect(watch.commentsContinuation == nil)
    }

    @Test func failedCommentsPagePreservesRetryTokenAndClearsErrorOnSuccess() async throws {
        await loadVideo()
        let item = comment
        await service.setCommentsHandler { token in
            if token == "p1" { return CommentsPage(items: [item], continuation: "p2") }
            return try InnerTubeParsers.parseComments(data: Data(#"{"error":{"code":500}}"#.utf8))
        }
        await watch.loadInitialCommentsIfNeeded(using: service)
        try #require(watch.commentsContinuation == "p2")
        await watch.loadMoreComments(using: service)
        #expect(watch.commentsContinuation == "p2")
        #expect(watch.comments == [item] && watch.commentsError != nil)
        let another = CommentItem(id: "n", authorName: "Other", publishedText: "Today", contentText: "More")
        await service.setCommentsHandler { token in
            #expect(token == "p2")
            return CommentsPage(items: [item, another, another])
        }
        await watch.loadMoreComments(using: service)
        #expect(watch.comments == [item, another])
        #expect(watch.commentsError == nil && watch.commentsContinuation == nil)
    }

    @Test func legacySnapshotAtOldLimitWaitsForARefreshBeforeResuming() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = SnapshotCache(directory: root.appendingPathComponent("cache"))
        let thumbs = ThumbnailPipeline(diskDirectory: root.appendingPathComponent("images"))
        let videos = (1...40).map { VideoItem(id: "\($0)", title: "Video \($0)", channelName: "One") }
        let old = FeedPage(items: videos, continuation: "unknown-boundary")
        await cache.save(old, key: "feed_home", namespace: "case")
        let feed = FeedStore(source: .home, snapshotCache: cache, thumbnailPipeline: thumbs, cacheNamespace: "case")
        await feed.loadCachedSnapshotIfNeeded()
        #expect(feed.items == videos && feed.continuation == nil)
        await service.setHomeHandler { _ in FeedPage(items: videos, continuation: "after-40") }
        await feed.refresh(using: service)
        feed.reset()
        await feed.loadCachedSnapshotIfNeeded()
        #expect(feed.items == videos && feed.continuation == "after-40")
    }

    @Test func truncatedCacheCannotSkipVideos() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = SnapshotCache(directory: root.appendingPathComponent("cache"))
        let thumbs = ThumbnailPipeline(diskDirectory: root.appendingPathComponent("images"))
        func makeFeed() -> FeedStore {
            FeedStore(source: .home, snapshotCache: cache, thumbnailPipeline: thumbs, cacheNamespace: "case")
        }
        let videos = (1...42).map { VideoItem(id: "\($0)", title: "Video \($0)", channelName: "One") }
        let feed = makeFeed()
        await service.setHomeHandler { _ in FeedPage(items: Array(videos.prefix(41)), continuation: "after-41") }
        await feed.refresh(using: service)
        try #require(feed.items.count == 41)
        await service.setHomeHandler { token in
            if token == "after-41" { return FeedPage(items: [videos[41]]) }
            throw URLError(.timedOut)
        }
        let reopened = makeFeed()
        await reopened.loadIfNeeded(using: service)
        try #require(reopened.refreshErrorMessage != nil && !reopened.items.isEmpty)
        await reopened.loadMore(using: service)
        #expect(reopened.items == videos)
    }
}
