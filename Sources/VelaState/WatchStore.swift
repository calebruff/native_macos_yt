import Foundation
import Observation
import VelaCore

@MainActor
@Observable
public final class WatchStore {
    public let video: VideoItem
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

    private var hasTriggeredCommentsLoad = false

    public init(video: VideoItem) {
        self.video = video
    }

    public func loadDetails(using client: any InnerTubeService) async {
        guard !isLoadingDetails else { return }
        isLoadingDetails = true
        detailsError = nil
        defer { isLoadingDetails = false }

        do {
            let loaded = try await client.fetchWatchDetails(videoId: video.id)
            details = loaded
            isLiked = loaded.isLiked
            likeCountText = loaded.likeCountText
            isSubscribed = loaded.isSubscribed
            commentsContinuation = loaded.commentsContinuation
        } catch {
            detailsError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    public func reload(using client: any InnerTubeService) async {
        hasTriggeredCommentsLoad = false
        comments = []
        commentsContinuation = nil
        commentsError = nil
        expandedReplies = [:]
        loadingRepliesFor = []
        await loadDetails(using: client)
    }

    public func loadInitialCommentsIfNeeded(using client: any InnerTubeService) async {
        guard !hasTriggeredCommentsLoad, !isLoadingComments, let token = commentsContinuation else { return }
        isLoadingComments = true
        commentsError = nil
        defer { isLoadingComments = false }

        do {
            let page = try await client.fetchComments(continuation: token)
            hasTriggeredCommentsLoad = true
            comments = page.items
            commentsContinuation = page.continuation
        } catch {
            commentsError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    public func loadMoreComments(using client: any InnerTubeService) async {
        guard let token = commentsContinuation, !isLoadingMoreComments, !isLoadingComments else { return }
        isLoadingMoreComments = true
        defer { isLoadingMoreComments = false }

        do {
            let page = try await client.fetchComments(continuation: token)
            let existingIDs = Set(comments.map(\.id))
            let newItems = page.items.filter { !existingIDs.contains($0.id) }
            comments.append(contentsOf: newItems)
            commentsContinuation = page.continuation
        } catch {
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
        loadingRepliesFor.insert(comment.id)
        defer { loadingRepliesFor.remove(comment.id) }

        do {
            let page = try await client.fetchComments(continuation: token)
            expandedReplies[comment.id] = page.items
        } catch {
            actionMessage = "Не удалось загрузить ответы"
        }
    }

    public func toggleLike(using client: any InnerTubeService) async {
        let target = !isLiked
        isLiked = target
        do {
            try await client.setLikeStatus(videoId: video.id, liked: target)
        } catch {
            isLiked = !target
            actionMessage = (error as? LocalizedError)?.errorDescription ?? "Войдите в аккаунт, чтобы оценить видео"
        }
    }

    public func toggleWatchLater(using client: any InnerTubeService) async {
        let target = !isSavedToWatchLater
        isSavedToWatchLater = target
        do {
            try await client.editWatchLater(videoId: video.id, add: target)
            actionMessage = target ? "Добавлено в «Смотреть позже»" : "Удалено из «Смотреть позже»"
        } catch {
            isSavedToWatchLater = !target
            actionMessage = (error as? LocalizedError)?.errorDescription ?? "Войдите в аккаунт для сохранения"
        }
    }

    public func toggleSubscribe(using client: any InnerTubeService) async {
        guard let channelId = details?.channelId ?? video.channelId else { return }
        let target = !isSubscribed
        isSubscribed = target
        do {
            try await client.setSubscription(channelId: channelId, subscribe: target)
        } catch {
            isSubscribed = !target
            actionMessage = (error as? LocalizedError)?.errorDescription ?? "Войдите в аккаунт, чтобы подписаться"
        }
    }
}
