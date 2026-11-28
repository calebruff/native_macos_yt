import Foundation
import Observation
import VelaCore

@MainActor
@Observable
public final class FeedStore {
    public let source: FeedSource
    public private(set) var items: [VideoItem] = []
    public private(set) var continuation: String?
    public private(set) var isLoading = false
    public private(set) var isLoadingMore = false
    public private(set) var errorMessage: String?

    private var hasLoadedOnce = false
    private var requestGeneration: UInt64 = 0
    private var activeRefreshTask: Task<FeedPage, Error>?
    private var activeLoadMoreTask: Task<FeedPage, Error>?

    private let snapshotCache: SnapshotCache
    private let thumbnailPipeline: ThumbnailPipeline

    public init(
        source: FeedSource,
        snapshotCache: SnapshotCache = .shared,
        thumbnailPipeline: ThumbnailPipeline = .shared
    ) {
        self.source = source
        self.snapshotCache = snapshotCache
        self.thumbnailPipeline = thumbnailPipeline
    }

    public func loadIfNeeded(using client: any InnerTubeService) async {
        guard !hasLoadedOnce else { return }
        let generation = requestGeneration
        if let snapshotKey,
           let cached = await snapshotCache.load(FeedPage.self, key: snapshotKey),
           generation == requestGeneration,
           !Task.isCancelled,
           !cached.items.isEmpty {
            items = ContentFilter.filterVideos(cached.items)
            continuation = cached.continuation
        }
        guard generation == requestGeneration, !Task.isCancelled else { return }
        await refresh(using: client)
    }

    public func refresh(using client: any InnerTubeService) async {
        guard !isLoading else { return }
        let generation = requestGeneration
        isLoading = true
        errorMessage = nil

        let source = self.source
        let task = Task<FeedPage, Error> {
            try await Self.fetchPage(source: source, continuation: nil, using: client)
        }
        activeRefreshTask = task

        defer {
            if requestGeneration == generation {
                activeRefreshTask = nil
                isLoading = false
            }
        }

        do {
            let page = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            guard requestGeneration == generation, !Task.isCancelled else { return }
            items = ContentFilter.filterVideos(page.items)
            continuation = page.continuation
            hasLoadedOnce = true

            if let snapshotKey {
                await snapshotCache.save(
                    FeedPage(items: Array(items.prefix(40)), continuation: continuation),
                    key: snapshotKey
                )
            }
            guard requestGeneration == generation, !Task.isCancelled else { return }
            prefetchThumbnails(for: items.prefix(12))
        } catch {
            guard requestGeneration == generation, !Task.isCancelled else { return }
            if items.isEmpty {
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    public func loadMoreIfNeeded(currentItem: VideoItem, using client: any InnerTubeService) async {
        guard let token = continuation, !token.isEmpty,
              !isLoading, !isLoadingMore else {
            return
        }
        let thresholdIndex = max(0, items.count - 5)
        guard let itemIndex = items.firstIndex(where: { $0.id == currentItem.id }),
              itemIndex >= thresholdIndex else {
            return
        }

        let generation = requestGeneration
        isLoadingMore = true

        let source = self.source
        let task = Task<FeedPage, Error> {
            try await Self.fetchPage(source: source, continuation: token, using: client)
        }
        activeLoadMoreTask = task

        defer {
            if requestGeneration == generation {
                activeLoadMoreTask = nil
                isLoadingMore = false
            }
        }

        do {
            let nextPage = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            guard requestGeneration == generation, !Task.isCancelled else { return }
            let merged = ContentFilter.filterVideos(items + nextPage.items)
            items = merged
            continuation = nextPage.continuation
            prefetchThumbnails(for: nextPage.items.prefix(10))
        } catch {
            // Keep existing items; user can scroll or retry refresh.
        }
    }

    public func reset() {
        requestGeneration &+= 1
        activeRefreshTask?.cancel()
        activeRefreshTask = nil
        activeLoadMoreTask?.cancel()
        activeLoadMoreTask = nil
        isLoading = false
        isLoadingMore = false
        items = []
        continuation = nil
        errorMessage = nil
        hasLoadedOnce = false
    }

    private nonisolated static func fetchPage(
        source: FeedSource,
        continuation: String?,
        using client: any InnerTubeService
    ) async throws -> FeedPage {
        switch source {
        case .home:
            return try await client.fetchHome(continuation: continuation)
        case .subscriptions:
            return try await client.fetchSubscriptionsFeed(continuation: continuation)
        case .channel(let channel):
            return try await client.fetchChannelVideos(channelId: channel.id, continuation: continuation)
        case .history:
            return try await client.fetchHistory(continuation: continuation)
        case .liked:
            return try await client.fetchPlaylist(playlistId: "LL", continuation: continuation)
        case .watchLater:
            return try await client.fetchPlaylist(playlistId: "WL", continuation: continuation)
        case .playlist(let playlist):
            return try await client.fetchPlaylist(playlistId: playlist.id, continuation: continuation)
        case .search(let query):
            return try await client.searchVideos(query: query, continuation: continuation)
        }
    }

    private var snapshotKey: String? {
        switch source {
        case .home: return "feed_home"
        case .subscriptions: return "feed_subscriptions"
        default: return nil
        }
    }

    private func prefetchThumbnails(for slice: ArraySlice<VideoItem>) {
        let urls = slice.compactMap(\.thumbnailURL)
        guard !urls.isEmpty else { return }
        let pipeline = thumbnailPipeline
        Task {
            await pipeline.prefetch(urls: urls, maxPixelSize: 680)
        }
    }
}
