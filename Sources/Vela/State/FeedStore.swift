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

    public init(source: FeedSource) {
        self.source = source
    }

    public func loadIfNeeded(using client: InnerTubeClient) async {
        guard !hasLoadedOnce else { return }
        if let snapshotKey, let cached = await SnapshotCache.shared.load(FeedPage.self, key: snapshotKey), !cached.items.isEmpty {
            items = ContentFilter.filterVideos(cached.items)
            continuation = cached.continuation
        }
        await refresh(using: client)
    }

    public func refresh(using client: InnerTubeClient) async {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let page = try await fetchPage(continuation: nil, using: client)
            items = ContentFilter.filterVideos(page.items)
            continuation = page.continuation
            hasLoadedOnce = true

            if let snapshotKey {
                await SnapshotCache.shared.save(FeedPage(items: Array(items.prefix(40)), continuation: continuation), key: snapshotKey)
            }
            prefetchThumbnails(for: items.prefix(12))
        } catch {
            if items.isEmpty {
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    public func loadMoreIfNeeded(currentItem: VideoItem, using client: InnerTubeClient) async {
        guard let token = continuation, !token.isEmpty,
              !isLoading, !isLoadingMore else {
            return
        }
        let thresholdIndex = max(0, items.count - 5)
        guard let itemIndex = items.firstIndex(where: { $0.id == currentItem.id }),
              itemIndex >= thresholdIndex else {
            return
        }

        isLoadingMore = true
        defer { isLoadingMore = false }

        do {
            let nextPage = try await fetchPage(continuation: token, using: client)
            let merged = ContentFilter.filterVideos(items + nextPage.items)
            items = merged
            continuation = nextPage.continuation
            prefetchThumbnails(for: nextPage.items.prefix(10))
        } catch {
            // Keep existing items; user can scroll or retry refresh.
        }
    }

    public func reset() {
        items = []
        continuation = nil
        errorMessage = nil
        hasLoadedOnce = false
    }

    private func fetchPage(continuation: String?, using client: InnerTubeClient) async throws -> FeedPage {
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
        Task {
            await ThumbnailPipeline.shared.prefetch(urls: urls, maxPixelSize: 680)
        }
    }
}
