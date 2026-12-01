import Foundation
import Observation
import VelaCore

@MainActor
@Observable
public final class FeedStore {
    public let source: FeedSource
    public let cacheNamespace: String?
    public private(set) var items: [VideoItem] = []
    public private(set) var continuation: String?
    public private(set) var isLoading = false
    public private(set) var isLoadingMore = false
    public private(set) var errorMessage: String?
    public private(set) var refreshErrorMessage: String?
    public private(set) var lastRefreshedAt: Date?

    @ObservationIgnored private var hasLoadedOnce = false
    @ObservationIgnored private var requestGeneration: UInt64 = 0
    @ObservationIgnored private var activeRefreshTask: Task<FeedPage, Error>?
    @ObservationIgnored private var activeLoadMoreTask: Task<FeedPage, Error>?

    @ObservationIgnored private let snapshotCache: SnapshotCache
    @ObservationIgnored private let thumbnailPipeline: ThumbnailPipeline
    @ObservationIgnored private let maxConsecutiveEmptyFilteredPages: Int
    @ObservationIgnored private let onItemsLoaded: (@MainActor ([VideoItem]) -> Void)?
    @ObservationIgnored private let isSessionActive: (@MainActor () -> Bool)?

    public init(
        source: FeedSource,
        snapshotCache: SnapshotCache = .shared,
        thumbnailPipeline: ThumbnailPipeline = .shared,
        cacheNamespace: String? = nil,
        maxConsecutiveEmptyFilteredPages: Int = 4,
        onItemsLoaded: (@MainActor ([VideoItem]) -> Void)? = nil,
        isSessionActive: (@MainActor () -> Bool)? = nil
    ) {
        self.source = source
        self.snapshotCache = snapshotCache
        self.thumbnailPipeline = thumbnailPipeline
        self.cacheNamespace = cacheNamespace
        self.maxConsecutiveEmptyFilteredPages = max(0, maxConsecutiveEmptyFilteredPages)
        self.onItemsLoaded = onItemsLoaded
        self.isSessionActive = isSessionActive
    }

    public func loadCachedSnapshotIfNeeded() async {
        guard items.isEmpty,
              !hasLoadedOnce,
              isSessionStillActive(),
              let snapshotKey,
              let cacheNamespace else {
            return
        }
        let generation = requestGeneration
        if let cached = await snapshotCache.load(FeedPage.self, key: snapshotKey, namespace: cacheNamespace),
           generation == requestGeneration,
           !Task.isCancelled,
           isSessionStillActive(),
           items.isEmpty,
           !cached.items.isEmpty {
            items = ContentFilter.filterVideos(cached.items)
            continuation = cached.continuation
            onItemsLoaded?(items)
        }
    }

    public func loadIfNeeded(using client: any InnerTubeService) async {
        guard !hasLoadedOnce, isSessionStillActive() else { return }
        let generation = requestGeneration
        await loadCachedSnapshotIfNeeded()
        guard generation == requestGeneration, !Task.isCancelled, isSessionStillActive() else { return }
        await refresh(using: client)
    }

    public func refresh(using client: any InnerTubeService, force: Bool = false) async {
        guard isSessionStillActive() else { return }
        if isLoading {
            guard force else { return }
            activeRefreshTask?.cancel()
            activeRefreshTask = nil
        }
        requestGeneration &+= 1
        let generation = requestGeneration
        activeLoadMoreTask?.cancel()
        activeLoadMoreTask = nil
        isLoadingMore = false
        isLoading = true
        errorMessage = nil
        refreshErrorMessage = nil

        defer {
            if requestGeneration == generation {
                activeRefreshTask = nil
                isLoading = false
            }
        }

        do {
            let firstPage = try await runRefreshStep(continuation: nil, using: client)
            guard requestGeneration == generation, !Task.isCancelled, isSessionStillActive() else { return }

            var filtered = ContentFilter.filterVideos(firstPage.items)
            var nextToken = firstPage.continuation
            var visitedTokens: Set<String> = []
            var extraPages = 0

            while filtered.isEmpty,
                  let token = nextToken,
                  !token.isEmpty,
                  extraPages < maxConsecutiveEmptyFilteredPages,
                  visitedTokens.insert(token).inserted {
                guard requestGeneration == generation, !Task.isCancelled, isSessionStillActive() else { return }
                extraPages += 1
                let nextPage = try await runRefreshStep(continuation: token, using: client)
                guard requestGeneration == generation, !Task.isCancelled, isSessionStillActive() else { return }
                filtered = ContentFilter.filterVideos(nextPage.items)
                nextToken = nextPage.continuation
            }

            items = filtered
            continuation = nextToken
            hasLoadedOnce = true
            lastRefreshedAt = Date()
            refreshErrorMessage = nil
            onItemsLoaded?(items)

            if let snapshotKey, let cacheNamespace, isSessionStillActive() {
                await snapshotCache.save(
                    FeedPage(items: Array(items.prefix(40)), continuation: continuation),
                    key: snapshotKey,
                    namespace: cacheNamespace
                )
            }
            guard requestGeneration == generation, !Task.isCancelled, isSessionStillActive() else { return }
            prefetchThumbnails(for: items.prefix(12))
        } catch {
            if error is CancellationError || Task.isCancelled {
                return
            }
            guard requestGeneration == generation, isSessionStillActive() else { return }
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            if items.isEmpty {
                errorMessage = message
            } else {
                refreshErrorMessage = message
            }
        }
    }

    public func dismissRefreshError() {
        refreshErrorMessage = nil
    }

    public func markStale() {
        lastRefreshedAt = .distantPast
    }

    public func isStale(maxAge: TimeInterval, now: Date = Date()) -> Bool {
        guard hasLoadedOnce else { return false }
        guard let lastRefreshedAt else { return true }
        return now.timeIntervalSince(lastRefreshedAt) >= maxAge
    }

    public func loadMoreIfNeeded(currentItem: VideoItem, using client: any InnerTubeService) async {
        guard let token = continuation, !token.isEmpty,
              !isLoading, !isLoadingMore, isSessionStillActive() else {
            return
        }
        let thresholdIndex = max(0, items.count - 5)
        guard let itemIndex = items.firstIndex(where: { $0.id == currentItem.id }),
              itemIndex >= thresholdIndex else {
            return
        }

        await loadMore(using: client)
    }

    public func loadMore(using client: any InnerTubeService) async {
        guard let initialToken = continuation, !initialToken.isEmpty,
              !isLoading, !isLoadingMore, isSessionStillActive() else {
            return
        }

        let generation = requestGeneration
        isLoadingMore = true

        defer {
            if requestGeneration == generation {
                activeLoadMoreTask = nil
                isLoadingMore = false
            }
        }

        do {
            var accumulated = items
            let initialCount = accumulated.count
            var nextToken: String? = initialToken
            var visitedTokens: Set<String> = []
            var pagesFetched = 0
            var newlyFetchedItems: [VideoItem] = []

            while let token = nextToken,
                  !token.isEmpty,
                  pagesFetched <= maxConsecutiveEmptyFilteredPages,
                  visitedTokens.insert(token).inserted {
                guard requestGeneration == generation, !Task.isCancelled, isSessionStillActive() else { return }
                let nextPage = try await runLoadMoreStep(continuation: token, using: client)
                guard requestGeneration == generation, !Task.isCancelled, isSessionStillActive() else { return }
                pagesFetched += 1
                newlyFetchedItems.append(contentsOf: nextPage.items)
                accumulated = ContentFilter.filterVideos(accumulated + nextPage.items)
                nextToken = nextPage.continuation
                if accumulated.count > initialCount {
                    break
                }
            }

            guard requestGeneration == generation, !Task.isCancelled, isSessionStillActive() else { return }
            items = accumulated
            continuation = nextToken
            onItemsLoaded?(items)
            prefetchThumbnails(for: newlyFetchedItems.prefix(10))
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
        refreshErrorMessage = nil
        lastRefreshedAt = nil
        hasLoadedOnce = false
    }

    private func isSessionStillActive() -> Bool {
        isSessionActive?() ?? true
    }

    private func runRefreshStep(continuation: String?, using client: any InnerTubeService) async throws -> FeedPage {
        let source = self.source
        let task = Task<FeedPage, Error> {
            try await Self.fetchPage(source: source, continuation: continuation, using: client)
        }
        activeRefreshTask = task
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func runLoadMoreStep(continuation: String, using client: any InnerTubeService) async throws -> FeedPage {
        let source = self.source
        let task = Task<FeedPage, Error> {
            try await Self.fetchPage(source: source, continuation: continuation, using: client)
        }
        activeLoadMoreTask = task
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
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
