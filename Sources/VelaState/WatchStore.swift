import Foundation
import Observation
import VelaCore

@MainActor
@Observable
public final class WatchStore {
    public let video: VideoItem
    public private(set) var activeVideoId: String
    public private(set) var activeVideoTitle: String
    public private(set) var activeChannelName: String

    public private(set) var details: WatchDetails?
    public private(set) var isLoadingDetails = false
    public private(set) var detailsError: String?

    public private(set) var isLiked = false
    public private(set) var likeCountText: String?
    public private(set) var isSubscribed = false
    public private(set) var isSavedToWatchLater = false
    public private(set) var actionMessage: String?

    public private(set) var comments: [CommentItem] = []
    public private(set) var commentsContinuation: String?
    public private(set) var isLoadingComments = false
    public private(set) var isLoadingMoreComments = false
    public private(set) var commentsError: String?

    public private(set) var expandedReplies: [String: [CommentItem]] = [:]
    public private(set) var loadingRepliesFor: Set<String> = []

    public var currentWatchURL: URL {
        URL(string: "https://www.youtube.com/watch?v=\(activeVideoId)") ?? video.watchURL
    }

    private let watchLaterLookup: (@MainActor (String) -> Bool)?
    private let onWatchLaterChanged: (@MainActor (String, Bool) -> Void)?
    private var hasTriggeredCommentsLoad = false
    private var isUpdatingWatchLater = false
    private var hasUserEditedWatchLater = false
    private var loadGeneration: UInt64 = 0

    public init(
        video: VideoItem,
        initialSavedToWatchLater: Bool = false,
        watchLaterLookup: (@MainActor (String) -> Bool)? = nil,
        onWatchLaterChanged: (@MainActor (String, Bool) -> Void)? = nil
    ) {
        self.video = video
        self.activeVideoId = video.id
        self.activeVideoTitle = video.title
        self.activeChannelName = video.channelName
        self.isSavedToWatchLater = initialSavedToWatchLater || (watchLaterLookup?(video.id) ?? false)
        self.watchLaterLookup = watchLaterLookup
        self.onWatchLaterChanged = onWatchLaterChanged
    }

    public func syncToVideo(videoId: String, using client: any InnerTubeService) async {
        let cleanID = videoId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty, cleanID != activeVideoId else { return }

        loadGeneration &+= 1
        activeVideoId = cleanID
        activeVideoTitle = ""
        activeChannelName = ""
        details = nil
        detailsError = nil
        isLoadingDetails = false
        isLiked = false
        likeCountText = nil
        isSubscribed = false
        isSavedToWatchLater = watchLaterLookup?(cleanID) ?? false
        actionMessage = nil
        hasTriggeredCommentsLoad = false
        isUpdatingWatchLater = false
        hasUserEditedWatchLater = false
        comments = []
        commentsContinuation = nil
        isLoadingComments = false
        isLoadingMoreComments = false
        commentsError = nil
        expandedReplies = [:]
        loadingRepliesFor = []

        await loadDetails(using: client)
    }

    public func loadDetails(using client: any InnerTubeService) async {
        guard !isLoadingDetails else { return }
        let targetVideoId = activeVideoId
        let generation = loadGeneration
        isLoadingDetails = true
        detailsError = nil
        defer {
            if loadGeneration == generation, activeVideoId == targetVideoId {
                isLoadingDetails = false
            }
        }

        do {
            let loaded = try await client.fetchWatchDetails(videoId: targetVideoId)
            guard loadGeneration == generation, activeVideoId == targetVideoId else { return }
            details = loaded
            if !loaded.title.isEmpty {
                activeVideoTitle = loaded.title
            }
            if !loaded.channelName.isEmpty {
                activeChannelName = loaded.channelName
            }
            isLiked = loaded.isLiked
            likeCountText = loaded.likeCountText
            isSubscribed = loaded.isSubscribed
            if !hasUserEditedWatchLater && !isUpdatingWatchLater {
                if let parsedSaved = loaded.isSavedToWatchLater {
                    isSavedToWatchLater = parsedSaved
                } else if let lookupSaved = watchLaterLookup?(targetVideoId) {
                    isSavedToWatchLater = lookupSaved
                }
            }
            commentsContinuation = loaded.commentsContinuation
        } catch {
            guard loadGeneration == generation, activeVideoId == targetVideoId else { return }
            detailsError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    public func reload(using client: any InnerTubeService) async {
        let shouldReloadComments = hasTriggeredCommentsLoad
            || isLoadingComments
            || !comments.isEmpty
            || commentsError != nil

        loadGeneration &+= 1
        let generation = loadGeneration
        isLoadingDetails = false
        isLoadingComments = false
        isLoadingMoreComments = false
        hasTriggeredCommentsLoad = false
        isUpdatingWatchLater = false
        hasUserEditedWatchLater = false
        comments = []
        commentsContinuation = nil
        commentsError = nil
        expandedReplies = [:]
        loadingRepliesFor = []

        await loadDetails(using: client)
        guard loadGeneration == generation else { return }

        if shouldReloadComments, commentsContinuation != nil {
            await loadInitialCommentsIfNeeded(using: client)
        }
    }

    public func loadInitialCommentsIfNeeded(using client: any InnerTubeService) async {
        guard !hasTriggeredCommentsLoad, !isLoadingComments, let token = commentsContinuation else { return }
        let targetVideoId = activeVideoId
        let generation = loadGeneration
        isLoadingComments = true
        commentsError = nil
        defer {
            if loadGeneration == generation, activeVideoId == targetVideoId {
                isLoadingComments = false
            }
        }

        do {
            let page = try await client.fetchComments(continuation: token)
            guard loadGeneration == generation, activeVideoId == targetVideoId else { return }
            hasTriggeredCommentsLoad = true
            comments = page.items
            commentsContinuation = page.continuation
        } catch {
            guard loadGeneration == generation, activeVideoId == targetVideoId else { return }
            commentsError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    public func loadMoreComments(using client: any InnerTubeService) async {
        guard let token = commentsContinuation, !isLoadingMoreComments, !isLoadingComments else { return }
        let targetVideoId = activeVideoId
        let generation = loadGeneration
        isLoadingMoreComments = true
        defer {
            if loadGeneration == generation, activeVideoId == targetVideoId {
                isLoadingMoreComments = false
            }
        }

        do {
            let page = try await client.fetchComments(continuation: token)
            guard loadGeneration == generation, activeVideoId == targetVideoId else { return }
            let existingIDs = Set(comments.map(\.id))
            let newItems = page.items.filter { !existingIDs.contains($0.id) }
            comments.append(contentsOf: newItems)
            commentsContinuation = page.continuation
        } catch {
            guard loadGeneration == generation, activeVideoId == targetVideoId else { return }
            commentsError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    public func toggleReplies(for comment: CommentItem, using client: any InnerTubeService) async {
        if expandedReplies[comment.id] != nil {
            expandedReplies.removeValue(forKey: comment.id)
            return
        }
        guard let token = comment.repliesContinuation, !loadingRepliesFor.contains(comment.id) else {
            return
        }
        let targetVideoId = activeVideoId
        let generation = loadGeneration
        loadingRepliesFor.insert(comment.id)
        defer {
            if loadGeneration == generation, activeVideoId == targetVideoId {
                loadingRepliesFor.remove(comment.id)
            }
        }

        do {
            let page = try await client.fetchComments(continuation: token)
            guard loadGeneration == generation, activeVideoId == targetVideoId else { return }
            expandedReplies[comment.id] = page.items
        } catch {
            guard loadGeneration == generation, activeVideoId == targetVideoId else { return }
            actionMessage = "Не удалось загрузить ответы"
        }
    }

    public func toggleLike(using client: any InnerTubeService) async {
        let targetVideoId = activeVideoId
        let generation = loadGeneration
        let target = !isLiked
        isLiked = target
        do {
            try await client.setLikeStatus(videoId: targetVideoId, liked: target)
        } catch {
            guard loadGeneration == generation, activeVideoId == targetVideoId else { return }
            isLiked = !target
            actionMessage = (error as? LocalizedError)?.errorDescription ?? "Войдите в аккаунт, чтобы оценить видео"
        }
    }

    public func toggleWatchLater(using client: any InnerTubeService) async {
        guard !isUpdatingWatchLater else { return }
        let targetVideoId = activeVideoId
        let generation = loadGeneration
        let previousSaved = isSavedToWatchLater
        let hadDetailsBeforeToggle = (details != nil)
        let target = !previousSaved
        isUpdatingWatchLater = true
        isSavedToWatchLater = target
        defer {
            if loadGeneration == generation, activeVideoId == targetVideoId {
                isUpdatingWatchLater = false
            }
        }
        do {
            try await client.editWatchLater(videoId: targetVideoId, add: target)
            guard loadGeneration == generation, activeVideoId == targetVideoId else { return }
            hasUserEditedWatchLater = true
            isSavedToWatchLater = target
            onWatchLaterChanged?(targetVideoId, target)
            actionMessage = target ? "Добавлено в «Смотреть позже»" : "Удалено из «Смотреть позже»"
        } catch {
            guard loadGeneration == generation, activeVideoId == targetVideoId else { return }
            if !hasUserEditedWatchLater, !hadDetailsBeforeToggle, let serverSaved = details?.isSavedToWatchLater {
                isSavedToWatchLater = serverSaved
            } else {
                isSavedToWatchLater = previousSaved
            }
            actionMessage = (error as? LocalizedError)?.errorDescription ?? "Войдите в аккаунт для сохранения"
        }
    }

    public func toggleSubscribe(using client: any InnerTubeService) async {
        let fallbackChannelId = (activeVideoId == video.id) ? video.channelId : nil
        guard let channelId = details?.channelId ?? fallbackChannelId else { return }
        let targetVideoId = activeVideoId
        let generation = loadGeneration
        let target = !isSubscribed
        isSubscribed = target
        do {
            try await client.setSubscription(channelId: channelId, subscribe: target)
        } catch {
            guard loadGeneration == generation, activeVideoId == targetVideoId else { return }
            isSubscribed = !target
            actionMessage = (error as? LocalizedError)?.errorDescription ?? "Войдите в аккаунт, чтобы подписаться"
        }
    }
}
