import Foundation
import Observation
import VelaCore

// Keep the FeedPage keys so existing snapshots remain readable. Older builds
// capped snapshots at 40 rows even when the cursor pointed past a longer page.
private struct CachedFeedPage: Codable {
    let items: [VideoItem]
    let continuation: String?
    let pageItemCount: Int?

    var usableContinuation: String? {
        if let pageItemCount {
            return pageItemCount == items.count ? continuation : nil
        }
        return items.count == 40 ? nil : continuation
    }
}

public struct FeedPageLoadOutcome: Sendable {
    public let items: [VideoItem]
    public let isFullRefresh: Bool
    public let hasMorePages: Bool
    public let externalVersionAtStart: UInt64
    public let reconcilesCompleteCollection: Bool
    public let readVersionAtStart: UInt64

    public init(
        items: [VideoItem],
        isFullRefresh: Bool,
        hasMorePages: Bool,
        externalVersionAtStart: UInt64,
        reconcilesCompleteCollection: Bool? = nil,
        readVersionAtStart: UInt64 = 0
    ) {
        self.items = items
        self.isFullRefresh = isFullRefresh
        self.hasMorePages = hasMorePages
        self.externalVersionAtStart = externalVersionAtStart
        self.reconcilesCompleteCollection = reconcilesCompleteCollection ?? (isFullRefresh && !hasMorePages)
        self.readVersionAtStart = readVersionAtStart
    }
}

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
    public private(set) var paginationErrorMessage: String?
    public private(set) var lastRefreshedAt: Date?

    @ObservationIgnored var libraryMembership: LibraryMembership?
    @ObservationIgnored private var hasLoadedOnce = false
    @ObservationIgnored private(set) var needsRefreshAfterInsertion = false
    @ObservationIgnored private var requestGeneration: UInt64 = 0
    @ObservationIgnored private var loadMoreGeneration: UInt64 = 0
    @ObservationIgnored private var committedGeneration: UInt64 = 0
    @ObservationIgnored private var itemMutationVersion: UInt64 = 0
    @ObservationIgnored private var removedVideoVersions: [String: UInt64] = [:]
    @ObservationIgnored private var activeRefreshTask: Task<FeedPage, Error>?
    @ObservationIgnored private var activeRefreshReadVersion: UInt64 = 0
    @ObservationIgnored private var activeRefreshMutationVersion: UInt64 = 0
    @ObservationIgnored private var activeLoadMoreTask: Task<FeedPage, Error>?
    @ObservationIgnored private var fullTraversalStartExternalVersion: UInt64?
    @ObservationIgnored private var fullTraversalGeneration: UInt64?
    @ObservationIgnored private var paginationSnapshotGeneration: UInt64?
    @ObservationIgnored private var paginationSnapshotLocalVersion: UInt64?
    @ObservationIgnored private var paginationSnapshotExternalVersion: UInt64?
    @ObservationIgnored private var paginationReadVersion: UInt64 = 0
    @ObservationIgnored private var seenPaginationTokens: Set<String> = []
    @ObservationIgnored private var pendingWatchLaterPage: (items: [VideoItem], externalVersion: UInt64)?

    @ObservationIgnored private let snapshotCache: SnapshotCache
    @ObservationIgnored private let thumbnailPipeline: ThumbnailPipeline
    @ObservationIgnored private let maxConsecutiveEmptyFilteredPages: Int
    @ObservationIgnored private let onItemsLoaded: (@MainActor ([VideoItem]) -> Void)?
    @ObservationIgnored private let onRefreshStarted: (@MainActor () -> UInt64)?
    @ObservationIgnored private let externalVersionProvider: (@MainActor () -> UInt64)?
    @ObservationIgnored private let externalItemFilter: (@MainActor ([VideoItem], UInt64) -> [VideoItem])?
    @ObservationIgnored private let onFeedPageLoaded: (@MainActor (FeedPageLoadOutcome) -> Void)?
    @ObservationIgnored private let isSessionActive: (@MainActor () -> Bool)?
    @ObservationIgnored private let shouldCommitPage: (@MainActor (FeedPageLoadOutcome) -> Bool)?

    public init(
        source: FeedSource,
        snapshotCache: SnapshotCache = .shared,
        thumbnailPipeline: ThumbnailPipeline = .shared,
        cacheNamespace: String? = nil,
        maxConsecutiveEmptyFilteredPages: Int = 4,
        onItemsLoaded: (@MainActor ([VideoItem]) -> Void)? = nil,
        onRefreshStarted: (@MainActor () -> UInt64)? = nil,
        externalVersionProvider: (@MainActor () -> UInt64)? = nil,
        externalItemFilter: (@MainActor ([VideoItem], UInt64) -> [VideoItem])? = nil,
        onFeedPageLoaded: (@MainActor (FeedPageLoadOutcome) -> Void)? = nil,
        isSessionActive: (@MainActor () -> Bool)? = nil,
        shouldCommitPage: (@MainActor (FeedPageLoadOutcome) -> Bool)? = nil
    ) {
        self.source = source
        self.snapshotCache = snapshotCache
        self.thumbnailPipeline = thumbnailPipeline
        self.cacheNamespace = cacheNamespace
        self.maxConsecutiveEmptyFilteredPages = max(0, maxConsecutiveEmptyFilteredPages)
        self.onItemsLoaded = onItemsLoaded
        self.onRefreshStarted = onRefreshStarted
        self.externalVersionProvider = externalVersionProvider
        self.externalItemFilter = externalItemFilter
        self.onFeedPageLoaded = onFeedPageLoaded
        self.isSessionActive = isSessionActive
        self.shouldCommitPage = shouldCommitPage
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
        let localStartVersion = itemMutationVersion
        let externalStartVersion = externalVersionProvider?() ?? 0
        if let cached = await snapshotCache.load(CachedFeedPage.self, key: snapshotKey, namespace: cacheNamespace),
           generation == requestGeneration,
           !Task.isCancelled,
           isSessionStillActive(),
           items.isEmpty,
           !cached.items.isEmpty {
            let resolved = applyingMutations(
                to: ContentFilter.filterVideos(cached.items),
                localStartVersion: localStartVersion,
                externalStartVersion: externalStartVersion
            )
            resetPagination()
            items = resolved
            continuation = cached.usableContinuation
            onItemsLoaded?(resolved)
            onFeedPageLoaded?(
                FeedPageLoadOutcome(
                    items: resolved,
                    isFullRefresh: false,
                    hasMorePages: true,
                    externalVersionAtStart: externalStartVersion,
                    reconcilesCompleteCollection: false
                )
            )
        }
    }

    // Membership has already been reconciled per ID. Only the presentation
    // depends on the age of the grid's current traversal and its cursor.
    func receiveWatchLaterPage(_ page: FeedPage, readVersion: UInt64, isVisible: Bool) {
        guard source == .watchLater, isSessionStillActive(), readVersion >= paginationReadVersion else { return }
        if page.continuation != nil {
            // New rows can precede the old cursor. Invalidate the first page even
            // with pagination left, without superseding a newer refresh in flight.
            let visible = Set(items.map(\.id))
            if let missing = page.items.first(where: {
                !visible.contains($0.id) && libraryMembership?.ids.contains($0.id) == true
            }) {
                if isLoading && activeRefreshReadVersion > readVersion {
                    needsRefreshAfterInsertion = true
                } else {
                    expectInsertion(id: missing.id)
                }
            }
            return
        }
        let keepExistingGrid = isLoading && !items.isEmpty && (!isVisible || activeRefreshReadVersion > readVersion)
        if isLoading, activeRefreshReadVersion < readVersion {
            requestGeneration &+= 1
            activeRefreshTask?.cancel()
            activeRefreshTask = nil
            isLoading = false
        }
        pendingWatchLaterPage = (page.items, readVersion)
        // Keep an existing grid stable during an explicit refresh. A successful
        // newer refresh supersedes this page, otherwise use it on the next read.
        if !keepExistingGrid {
            applyPendingWatchLaterPage()
        }
    }

    @discardableResult
    public func applyPendingWatchLaterPageIfNeeded() -> Bool {
        applyPendingWatchLaterPage()
    }

    @discardableResult
    private func applyPendingWatchLaterPage() -> Bool {
        guard let page = pendingWatchLaterPage, isSessionStillActive() else { return false }
        pendingWatchLaterPage = nil
        if isLoadingMore {
            requestGeneration &+= 1
            loadMoreGeneration &+= 1
            activeLoadMoreTask?.cancel()
            activeLoadMoreTask = nil
            isLoadingMore = false
        }
        let filtered = ContentFilter.filterVideos(page.items)
        let visible = filterLibraryRows(filtered, at: page.externalVersion)
        needsRefreshAfterInsertion = false
        items = preservingConfirmedRows(visible)
        resetPagination()
        paginationReadVersion = page.externalVersion
        hasLoadedOnce = true
        lastRefreshedAt = Date()
        errorMessage = nil
        refreshErrorMessage = nil
        prefetchThumbnails(for: items.prefix(12))
        return true
    }

    public func loadIfNeeded(using client: any InnerTubeService) async {
        if applyPendingWatchLaterPage(), !needsRefreshAfterInsertion { return }
        if needsRefreshAfterInsertion {
            await refreshAfterInsertion(using: client)
            return
        }
        guard !hasLoadedOnce, isSessionStillActive() else { return }
        let generation = requestGeneration
        await loadCachedSnapshotIfNeeded()
        guard generation == requestGeneration, !Task.isCancelled, isSessionStillActive() else { return }
        await refresh(using: client)
    }

    // The destination change and the view task can both request the same
    // refresh. Only supersede a request that predates the latest insertion.
    func refreshAfterInsertion(using client: any InnerTubeService) async {
        guard needsRefreshAfterInsertion,
              !isLoading || activeRefreshTask?.isCancelled == true
                || activeRefreshMutationVersion != itemMutationVersion else { return }
        await refresh(using: client, force: true)
    }

    public func refresh(using client: any InnerTubeService, force: Bool = false) async {
        _ = await performRefresh(using: client, force: force)
    }

    @discardableResult
    func performRefresh(using client: any InnerTubeService, force: Bool = false) async -> Bool {
        guard isSessionStillActive() else { return false }
        if isLoading {
            let canSupersedeCancelled = activeRefreshTask?.isCancelled == true
            guard force || canSupersedeCancelled else { return false }
            activeRefreshTask?.cancel()
            activeRefreshTask = nil
        }
        requestGeneration &+= 1
        loadMoreGeneration &+= 1
        let generation = requestGeneration
        let localStartVersion = itemMutationVersion
        activeRefreshMutationVersion = localStartVersion
        let readVersionAtStart = libraryMembership?.beginRead() ?? onRefreshStarted?() ?? 0
        let externalStartVersion = externalVersionProvider?() ?? readVersionAtStart
        activeRefreshReadVersion = readVersionAtStart
        activeLoadMoreTask?.cancel()
        activeLoadMoreTask = nil
        isLoadingMore = false
        isLoading = true
        errorMessage = nil
        refreshErrorMessage = nil
        paginationErrorMessage = nil

        defer {
            if requestGeneration == generation {
                activeRefreshTask = nil
                isLoading = false
            }
        }

        do {
            let firstPage = try await runRefreshStep(continuation: nil, using: client)
            guard requestGeneration == generation, !Task.isCancelled, isSessionStillActive() else { return false }

            var filtered = applyingMutations(
                to: ContentFilter.filterVideos(firstPage.items),
                localStartVersion: localStartVersion,
                externalStartVersion: externalStartVersion
            )
            var nextToken = firstPage.continuation
            var seenTokens: Set<String> = []
            var hitCircularToken = false
            var extraPages = 0

            while filtered.isEmpty,
                  let token = nextToken,
                  !token.isEmpty,
                  extraPages < maxConsecutiveEmptyFilteredPages,
                  seenTokens.insert(token).inserted {
                guard requestGeneration == generation, !Task.isCancelled, isSessionStillActive() else { return false }
                extraPages += 1
                let nextPage = try await runRefreshStep(continuation: token, using: client)
                guard requestGeneration == generation, !Task.isCancelled, isSessionStillActive() else { return false }
                filtered = applyingMutations(
                    to: ContentFilter.filterVideos(nextPage.items),
                    localStartVersion: localStartVersion,
                    externalStartVersion: externalStartVersion
                )
                let candidateNext = nextPage.continuation
                if let candidateNext, !candidateNext.isEmpty, seenTokens.contains(candidateNext) {
                    hitCircularToken = true
                    nextToken = nil
                    break
                }
                nextToken = candidateNext
            }

            filtered = applyingMutations(
                to: filtered,
                localStartVersion: localStartVersion,
                externalStartVersion: externalStartVersion
            )
            let hasMore = !(nextToken?.isEmpty ?? true)
            let reconcilesAll = !hasMore && !hitCircularToken
            let outcome = FeedPageLoadOutcome(
                items: filtered,
                isFullRefresh: true,
                hasMorePages: hasMore,
                externalVersionAtStart: externalStartVersion,
                reconcilesCompleteCollection: reconcilesAll,
                readVersionAtStart: readVersionAtStart
            )
            guard commitMembership(outcome) else {
                return false
            }
            pendingWatchLaterPage = nil
            committedGeneration = generation
            seenPaginationTokens = seenTokens
            paginationSnapshotGeneration = generation
            paginationSnapshotLocalVersion = localStartVersion
            paginationSnapshotExternalVersion = externalStartVersion
            paginationReadVersion = readVersionAtStart
            if hasMore && !hitCircularToken {
                fullTraversalStartExternalVersion = externalStartVersion
                fullTraversalGeneration = generation
            } else {
                fullTraversalStartExternalVersion = nil
                fullTraversalGeneration = nil
            }
            if itemMutationVersion == localStartVersion {
                // A newer sidebar read can confirm a row still on screen and
                // therefore see no insertion. Check again just before replacing
                // the grid: the older cursor may start *after* the displaced row.
                needsRefreshAfterInsertion = !reconcilesAll &&
                    displacesNewerWatchLaterRow(with: filtered, at: readVersionAtStart)
            }
            items = reconcilesAll ? preservingConfirmedRows(filtered) : filtered
            continuation = nextToken
            hasLoadedOnce = true
            lastRefreshedAt = Date()
            refreshErrorMessage = nil
            onItemsLoaded?(items)
            onFeedPageLoaded?(outcome)

            if let snapshotKey, let cacheNamespace, isSessionStillActive() {
                await snapshotCache.save(
                    CachedFeedPage(items: items, continuation: continuation, pageItemCount: items.count),
                    key: snapshotKey,
                    namespace: cacheNamespace
                )
            }
            guard requestGeneration == generation, !Task.isCancelled, isSessionStillActive() else { return true }
            prefetchThumbnails(for: items.prefix(12))
            return true
        } catch {
            if error is CancellationError || Task.isCancelled {
                return false
            }
            guard requestGeneration == generation, isSessionStillActive() else { return false }
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            if items.isEmpty {
                errorMessage = message
            } else {
                refreshErrorMessage = message
            }
            return false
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
              paginationErrorMessage == nil,
              !isLoading,
              !isLoadingMore || activeLoadMoreTask?.isCancelled == true,
              isSessionStillActive() else {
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
        if applyPendingWatchLaterPage() { return }
        let canSupersedeCancelledLoadMore = isLoadingMore && activeLoadMoreTask?.isCancelled == true
        guard let initialToken = continuation, !initialToken.isEmpty,
              !isLoading,
              !isLoadingMore || canSupersedeCancelledLoadMore,
              isSessionStillActive() else {
            return
        }
        if canSupersedeCancelledLoadMore {
            activeLoadMoreTask?.cancel()
            activeLoadMoreTask = nil
        }

        let generation = requestGeneration
        loadMoreGeneration &+= 1
        let currentLoadMoreGeneration = loadMoreGeneration
        let committedSnapshotAtStart = committedGeneration
        let filterLocalVersion = (paginationSnapshotGeneration == committedSnapshotAtStart)
            ? (paginationSnapshotLocalVersion ?? itemMutationVersion)
            : itemMutationVersion
        let filterExternalVersion = (paginationSnapshotGeneration == committedSnapshotAtStart)
            ? (paginationSnapshotExternalVersion ?? (externalVersionProvider?() ?? 0))
            : (externalVersionProvider?() ?? 0)
        let outcomeReadVersion = (paginationSnapshotGeneration == committedSnapshotAtStart) ? paginationReadVersion : 0
        let chainStartVersion = (fullTraversalGeneration == committedSnapshotAtStart) ? fullTraversalStartExternalVersion : nil
        let existingIDsAtStart = Set(items.map(\.id))
        isLoadingMore = true
        paginationErrorMessage = nil

        defer {
            if requestGeneration == generation, loadMoreGeneration == currentLoadMoreGeneration {
                activeLoadMoreTask = nil
                isLoadingMore = false
            }
        }

        do {
            var fetchedItems: [VideoItem] = []
            var seenNewIDs: Set<String> = []
            var nextToken: String? = initialToken
            var seenTokens = seenPaginationTokens
            var hitCircularToken = false
            var pagesFetched = 0
            var newlyFetchedItems: [VideoItem] = []

            while let token = nextToken,
                  !token.isEmpty,
                  pagesFetched <= maxConsecutiveEmptyFilteredPages {
                guard seenTokens.insert(token).inserted else {
                    hitCircularToken = true
                    nextToken = nil
                    break
                }
                guard requestGeneration == generation,
                      loadMoreGeneration == currentLoadMoreGeneration,
                      !Task.isCancelled,
                      isSessionStillActive() else { return }
                let nextPage = try await runLoadMoreStep(continuation: token, using: client)
                guard requestGeneration == generation,
                      loadMoreGeneration == currentLoadMoreGeneration,
                      !Task.isCancelled,
                      isSessionStillActive() else { return }
                pagesFetched += 1
                newlyFetchedItems.append(contentsOf: nextPage.items)
                let filteredPage = applyingMutations(
                    to: ContentFilter.filterVideos(nextPage.items),
                    localStartVersion: filterLocalVersion,
                    externalStartVersion: filterExternalVersion
                )
                var addedNewItem = false
                for item in filteredPage {
                    fetchedItems.append(item)
                    if !existingIDsAtStart.contains(item.id) && seenNewIDs.insert(item.id).inserted {
                        addedNewItem = true
                    }
                }
                let candidateNext = nextPage.continuation
                if let candidateNext, !candidateNext.isEmpty, seenTokens.contains(candidateNext) {
                    hitCircularToken = true
                    nextToken = nil
                    break
                }
                nextToken = candidateNext
                if addedNewItem {
                    break
                }
            }

            guard requestGeneration == generation,
                  loadMoreGeneration == currentLoadMoreGeneration,
                  !Task.isCancelled,
                  isSessionStillActive() else { return }
            let survivingExisting = applyingMutations(
                to: items,
                localStartVersion: filterLocalVersion,
                externalStartVersion: filterExternalVersion
            )
            let resolvedFetched = applyingMutations(
                to: fetchedItems,
                localStartVersion: filterLocalVersion,
                externalStartVersion: filterExternalVersion
            )
            let merged = ContentFilter.filterVideos(survivingExisting + resolvedFetched)
            let hasMore = !(nextToken?.isEmpty ?? true)
            let reconcilesAll = !hasMore && !hitCircularToken && (chainStartVersion != nil)
            let outcome = FeedPageLoadOutcome(
                items: merged,
                isFullRefresh: false,
                hasMorePages: hasMore,
                externalVersionAtStart: reconcilesAll ? (chainStartVersion ?? filterExternalVersion) : filterExternalVersion,
                reconcilesCompleteCollection: reconcilesAll,
                readVersionAtStart: outcomeReadVersion
            )
            guard committedGeneration == committedSnapshotAtStart,
                  commitMembership(outcome) else {
                return
            }
            seenPaginationTokens = seenTokens
            if !hasMore || hitCircularToken {
                fullTraversalStartExternalVersion = nil
                fullTraversalGeneration = nil
            }
            items = reconcilesAll ? preservingConfirmedRows(merged) : merged
            continuation = nextToken
            onItemsLoaded?(items)
            onFeedPageLoaded?(outcome)
            prefetchThumbnails(for: newlyFetchedItems.prefix(10))
        } catch {
            // Preserve traversal and token for an explicit retry of the same page.
            guard requestGeneration == generation,
                  loadMoreGeneration == currentLoadMoreGeneration,
                  committedGeneration == committedSnapshotAtStart,
                  !Task.isCancelled, !(error is CancellationError), isSessionStillActive() else { return }
            paginationErrorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    public func removeVideo(id: String) {
        itemMutationVersion &+= 1
        removedVideoVersions[id] = itemMutationVersion
        if removedVideoVersions.count > 256 {
            let cutoff = itemMutationVersion > 128 ? itemMutationVersion - 128 : 0
            removedVideoVersions = removedVideoVersions.filter { $0.value >= cutoff }
        }
        discardVideo(id: id)
    }

    func discardVideo(id: String) {
        items.removeAll { $0.id == id }
    }

    func expectInsertion(id: String) {
        itemMutationVersion &+= 1
        clearRemovedVideo(id: id)
        needsRefreshAfterInsertion = true
        markStale()
    }

    public func clearRemovedVideo(id: String) {
        removedVideoVersions.removeValue(forKey: id)
    }

    public func reset() {
        requestGeneration &+= 1
        loadMoreGeneration &+= 1
        itemMutationVersion &+= 1
        pendingWatchLaterPage = nil
        removedVideoVersions.removeAll()
        activeRefreshTask?.cancel()
        activeRefreshTask = nil
        activeLoadMoreTask?.cancel()
        activeLoadMoreTask = nil
        resetPagination()
        isLoading = false
        isLoadingMore = false
        items = []
        errorMessage = nil
        refreshErrorMessage = nil
        lastRefreshedAt = nil
        hasLoadedOnce = false
        needsRefreshAfterInsertion = false
    }

    private func resetPagination() {
        paginationErrorMessage = nil
        continuation = nil
        committedGeneration = requestGeneration
        fullTraversalStartExternalVersion = nil
        fullTraversalGeneration = nil
        paginationSnapshotGeneration = nil
        paginationSnapshotLocalVersion = nil
        paginationSnapshotExternalVersion = nil
        paginationReadVersion = 0
        seenPaginationTokens.removeAll()
    }

    private func applyingMutations(
        to videos: [VideoItem],
        localStartVersion: UInt64,
        externalStartVersion: UInt64
    ) -> [VideoItem] {
        let result = videos.filter { item in
            if let removedVersion = removedVideoVersions[item.id], removedVersion > localStartVersion {
                return false
            }
            return true
        }
        return filterLibraryRows(result, at: externalStartVersion)
    }

    private func filterLibraryRows(_ rows: [VideoItem], at version: UInt64) -> [VideoItem] {
        let filtered = externalItemFilter?(rows, version) ?? rows
        guard let libraryMembership else { return filtered }
        return filtered.filter { libraryMembership.allowsRow($0.id, at: version) }
    }

    private func displacesNewerWatchLaterRow(with rows: [VideoItem], at version: UInt64) -> Bool {
        guard source == .watchLater, let libraryMembership, !items.isEmpty else { return false }
        let incoming = Set(rows.map(\.id))
        return items.contains {
            !incoming.contains($0.id) && libraryMembership.ids.contains($0.id)
                && libraryMembership.currentVersion(for: $0.id) > version
        }
    }

    private func commitMembership(_ page: FeedPageLoadOutcome) -> Bool {
        guard shouldCommitPage?(page) ?? true else { return false }
        guard let membership = libraryMembership else { return true }
        return membership.applyPage(Set(page.items.map(\.id)), at: page.readVersionAtStart,
                                    complete: page.reconcilesCompleteCollection)
    }

    // An older complete page can omit rows independently confirmed since
    // the request began. Keep their existing presentation if available.
    private func preservingConfirmedRows(_ rows: [VideoItem]) -> [VideoItem] {
        guard let libraryMembership else { return rows }
        let missing = libraryMembership.ids.subtracting(rows.map(\.id))
        guard !missing.isEmpty else { return rows }
        let retained = items.filter { missing.contains($0.id) }
        if retained.count < missing.count { needsRefreshAfterInsertion = true }
        return rows + retained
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
        let targetPixels = ThumbnailPipeline.targetPixelSize(
            points: ThumbnailPipeline.defaultCardThumbnailPoints,
            displayScale: ThumbnailPipeline.defaultDisplayScale()
        )
        Task {
            await pipeline.prefetch(urls: urls, maxPixelSize: targetPixels)
        }
    }
}
