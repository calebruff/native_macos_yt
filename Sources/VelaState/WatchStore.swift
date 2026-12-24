import Foundation
import Observation
import VelaCore

@MainActor
@Observable
public final class WatchStore {
    public private(set) var video: VideoItem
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
    private let onSubscriptionChanged: (@MainActor (String, Bool) -> Void)?
    private let isSessionActive: (@MainActor () -> Bool)?
    private let expectedSessionNamespace: String?
    private let beginSubscriptionMutation: (@MainActor (String) -> UInt64)?
    private let onSubscriptionMutationConfirmed: (@MainActor (String, Bool, UInt64) -> Bool)?
    private var activeChannelId: String?
    private var hasTriggeredCommentsLoad = false
    private var isUpdatingWatchLater = false
    private var hasConfirmedWatchLaterEdit = false
    private var confirmedLiked = false
    private var confirmedSubscribed = false
    private var latestLikeRequestFailed = false
    private var latestSubscribeRequestFailed = false
    private var latestConfirmedLikeOpVersion: UInt64 = 0
    private var latestConfirmedSubscribeOpVersion: UInt64 = 0
    private var pendingLikeCount = 0
    private var pendingSubscribeCount = 0
    private var latestWatchLaterOpVersionByVideo: [String: UInt64] = [:]
    private var latestConfirmedSubscribeOpVersionByChannel: [String: UInt64] = [:]
    private var latestConfirmedAccountSubscribeOpVersionByChannel: [String: UInt64] = [:]
    private var videoGeneration: UInt64 = 0
    private var detailsGeneration: UInt64 = 0
    private var commentsGeneration: UInt64 = 0
    private var likeMutationVersion: UInt64 = 0
    private var likeConfirmedVersion: UInt64 = 0
    private var subscribeMutationVersion: UInt64 = 0
    private var subscribeConfirmedVersion: UInt64 = 0
    private var watchLaterMutationVersion: UInt64 = 0
    private var watchLaterConfirmedVersion: UInt64 = 0

    public init(
        video: VideoItem,
        initialSavedToWatchLater: Bool = false,
        watchLaterLookup: (@MainActor (String) -> Bool)? = nil,
        onWatchLaterChanged: (@MainActor (String, Bool) -> Void)? = nil,
        onSubscriptionChanged: (@MainActor (String, Bool) -> Void)? = nil,
        isSessionActive: (@MainActor () -> Bool)? = nil,
        expectedSessionNamespace: String? = nil,
        beginSubscriptionMutation: (@MainActor (String) -> UInt64)? = nil,
        onSubscriptionMutationConfirmed: (@MainActor (String, Bool, UInt64) -> Bool)? = nil
    ) {
        self.video = video
        self.activeVideoId = video.id
        self.activeVideoTitle = video.title
        self.activeChannelName = video.channelName
        self.activeChannelId = video.channelId
        self.isSavedToWatchLater = initialSavedToWatchLater || (watchLaterLookup?(video.id) ?? false)
        self.watchLaterLookup = watchLaterLookup
        self.onWatchLaterChanged = onWatchLaterChanged
        self.onSubscriptionChanged = onSubscriptionChanged
        self.isSessionActive = isSessionActive
        self.expectedSessionNamespace = expectedSessionNamespace
        self.beginSubscriptionMutation = beginSubscriptionMutation
        self.onSubscriptionMutationConfirmed = onSubscriptionMutationConfirmed
    }

    public func retarget(to newVideo: VideoItem, savedToWatchLater: Bool? = nil) {
        self.video = newVideo
        guard newVideo.id != activeVideoId else {
            if details == nil {
                if !newVideo.title.isEmpty {
                    activeVideoTitle = newVideo.title
                }
                if !newVideo.channelName.isEmpty {
                    activeChannelName = newVideo.channelName
                }
                if activeChannelId == nil {
                    activeChannelId = newVideo.channelId
                }
            }
            return
        }
        resetStateForVideo(
            videoId: newVideo.id,
            title: newVideo.title,
            channelName: newVideo.channelName,
            channelId: newVideo.channelId,
            savedToWatchLater: savedToWatchLater ?? (watchLaterLookup?(newVideo.id) ?? false)
        )
    }

    public func syncExternalWatchLaterState(for videoId: String, saved: Bool) {
        guard activeVideoId == videoId, !isUpdatingWatchLater else { return }
        watchLaterMutationVersion &+= 1
        watchLaterConfirmedVersion &+= 1
        latestWatchLaterOpVersionByVideo[videoId] = watchLaterMutationVersion
        hasConfirmedWatchLaterEdit = true
        isSavedToWatchLater = saved
    }

    public func syncExternalSubscriptionState(
        for channelId: String,
        subscribed: Bool,
        operationVersion: UInt64 = 0
    ) {
        if operationVersion > 0 {
            guard operationVersion >= latestConfirmedAccountSubscribeOpVersionByChannel[channelId, default: 0] else {
                return
            }
            latestConfirmedAccountSubscribeOpVersionByChannel[channelId] = operationVersion
        }
        guard (details?.channelId ?? activeChannelId) == channelId else {
            return
        }
        if pendingSubscribeCount > 0 {
            confirmedSubscribed = subscribed
            subscribeConfirmedVersion &+= 1
            return
        }
        subscribeMutationVersion &+= 1
        subscribeConfirmedVersion &+= 1
        latestConfirmedSubscribeOpVersion = subscribeMutationVersion
        latestConfirmedSubscribeOpVersionByChannel[channelId] = subscribeMutationVersion
        latestSubscribeRequestFailed = false
        confirmedSubscribed = subscribed
        isSubscribed = subscribed
    }

    private func resetStateForVideo(
        videoId: String,
        title: String,
        channelName: String,
        channelId: String?,
        savedToWatchLater: Bool
    ) {
        videoGeneration &+= 1
        detailsGeneration &+= 1
        commentsGeneration &+= 1
        likeMutationVersion &+= 1
        likeConfirmedVersion &+= 1
        subscribeMutationVersion &+= 1
        subscribeConfirmedVersion &+= 1
        watchLaterMutationVersion &+= 1
        watchLaterConfirmedVersion &+= 1
        activeVideoId = videoId
        activeVideoTitle = title
        activeChannelName = channelName
        activeChannelId = channelId
        details = nil
        detailsError = nil
        isLoadingDetails = false
        isLiked = false
        confirmedLiked = false
        latestLikeRequestFailed = false
        latestConfirmedLikeOpVersion = likeMutationVersion
        likeCountText = nil
        isSubscribed = false
        confirmedSubscribed = false
        latestSubscribeRequestFailed = false
        latestConfirmedSubscribeOpVersion = subscribeMutationVersion
        isSavedToWatchLater = savedToWatchLater
        actionMessage = nil
        hasTriggeredCommentsLoad = false
        isUpdatingWatchLater = false
        hasConfirmedWatchLaterEdit = false
        pendingLikeCount = 0
        pendingSubscribeCount = 0
        comments = []
        commentsContinuation = nil
        isLoadingComments = false
        isLoadingMoreComments = false
        commentsError = nil
        expandedReplies = [:]
        loadingRepliesFor = []
    }

    public func syncToVideo(videoId: String, using client: any InnerTubeService) async {
        let cleanID = videoId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty, cleanID != activeVideoId else { return }

        resetStateForVideo(
            videoId: cleanID,
            title: "",
            channelName: "",
            channelId: (cleanID == video.id) ? video.channelId : nil,
            savedToWatchLater: watchLaterLookup?(cleanID) ?? false
        )

        await loadDetails(using: client)
    }

    public func loadDetails(using client: any InnerTubeService) async {
        _ = await performLoadDetails(using: client)
    }

    @discardableResult
    private func performLoadDetails(using client: any InnerTubeService) async -> Bool {
        guard !isLoadingDetails else { return false }
        let targetVideoId = activeVideoId
        let targetVideoGeneration = videoGeneration
        let targetDetailsGeneration = detailsGeneration
        let hadPendingLikeAtStart = (pendingLikeCount > 0)
        let startLikeVersion = likeMutationVersion
        let startLikeConfirmedVersion = likeConfirmedVersion
        let hadPendingSubscribeAtStart = (pendingSubscribeCount > 0)
        let startSubscribeVersion = subscribeMutationVersion
        let startSubscribeConfirmedVersion = subscribeConfirmedVersion
        let hadPendingWatchLaterAtStart = isUpdatingWatchLater
        let startWatchLaterVersion = watchLaterMutationVersion
        let startWatchLaterConfirmedVersion = watchLaterConfirmedVersion
        isLoadingDetails = true
        detailsError = nil
        defer {
            if detailsGeneration == targetDetailsGeneration,
               videoGeneration == targetVideoGeneration,
               activeVideoId == targetVideoId {
                isLoadingDetails = false
            }
        }

        do {
            let loaded = try await client.fetchWatchDetails(videoId: targetVideoId)
            guard detailsGeneration == targetDetailsGeneration,
                  videoGeneration == targetVideoGeneration,
                  activeVideoId == targetVideoId,
                  isSessionActive?() ?? true else { return false }
            details = loaded
            if !loaded.title.isEmpty {
                activeVideoTitle = loaded.title
            }
            if !loaded.channelName.isEmpty {
                activeChannelName = loaded.channelName
            }
            if let loadedChannelId = loaded.channelId, !loadedChannelId.isEmpty {
                activeChannelId = loadedChannelId
            }
            if !hadPendingLikeAtStart,
               pendingLikeCount == 0,
               likeMutationVersion == startLikeVersion,
               likeConfirmedVersion == startLikeConfirmedVersion {
                confirmedLiked = loaded.isLiked
                latestConfirmedLikeOpVersion = likeMutationVersion
                latestLikeRequestFailed = false
                isLiked = loaded.isLiked
                likeCountText = loaded.likeCountText
            } else if likeCountText == nil {
                likeCountText = loaded.likeCountText
            }
            if !hadPendingSubscribeAtStart,
               pendingSubscribeCount == 0,
               subscribeMutationVersion == startSubscribeVersion,
               subscribeConfirmedVersion == startSubscribeConfirmedVersion {
                confirmedSubscribed = loaded.isSubscribed
                latestConfirmedSubscribeOpVersion = subscribeMutationVersion
                latestSubscribeRequestFailed = false
                isSubscribed = loaded.isSubscribed
            }
            if !hadPendingWatchLaterAtStart,
               !isUpdatingWatchLater,
               watchLaterMutationVersion == startWatchLaterVersion,
               watchLaterConfirmedVersion == startWatchLaterConfirmedVersion {
                if let parsedSaved = loaded.isSavedToWatchLater {
                    isSavedToWatchLater = parsedSaved
                    hasConfirmedWatchLaterEdit = false
                } else if let lookupSaved = watchLaterLookup?(targetVideoId) {
                    isSavedToWatchLater = lookupSaved
                    hasConfirmedWatchLaterEdit = false
                }
            }
            commentsContinuation = loaded.commentsContinuation
            return true
        } catch {
            guard detailsGeneration == targetDetailsGeneration,
                  videoGeneration == targetVideoGeneration,
                  activeVideoId == targetVideoId,
                  isSessionActive?() ?? true else { return false }
            detailsError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return false
        }
    }

    public func reload(using client: any InnerTubeService) async {
        let hadCommentsActivityBeforeReload = hasTriggeredCommentsLoad
            || isLoadingComments
            || !comments.isEmpty
            || commentsError != nil

        detailsGeneration &+= 1
        let targetVideoGeneration = videoGeneration
        let targetDetailsGeneration = detailsGeneration
        isLoadingDetails = false

        let didLoad = await performLoadDetails(using: client)
        guard didLoad,
              detailsGeneration == targetDetailsGeneration,
              videoGeneration == targetVideoGeneration else { return }

        let shouldReloadComments = hadCommentsActivityBeforeReload
            || hasTriggeredCommentsLoad
            || isLoadingComments
            || !comments.isEmpty
            || commentsError != nil

        commentsGeneration &+= 1
        isLoadingComments = false
        isLoadingMoreComments = false
        hasTriggeredCommentsLoad = false
        comments = []
        commentsError = nil
        expandedReplies = [:]
        loadingRepliesFor = []

        if shouldReloadComments, commentsContinuation != nil {
            await loadInitialCommentsIfNeeded(using: client)
        }
    }

    public func loadInitialCommentsIfNeeded(using client: any InnerTubeService) async {
        guard !hasTriggeredCommentsLoad, !isLoadingComments, let token = commentsContinuation else { return }
        let targetVideoId = activeVideoId
        let targetVideoGeneration = videoGeneration
        let targetCommentsGeneration = commentsGeneration
        isLoadingComments = true
        commentsError = nil
        defer {
            if commentsGeneration == targetCommentsGeneration,
               videoGeneration == targetVideoGeneration,
               activeVideoId == targetVideoId {
                isLoadingComments = false
            }
        }

        do {
            let page = try await client.fetchComments(continuation: token)
            guard commentsGeneration == targetCommentsGeneration,
                  videoGeneration == targetVideoGeneration,
                  activeVideoId == targetVideoId,
                  isSessionActive?() ?? true else { return }
            hasTriggeredCommentsLoad = true
            comments = page.items
            commentsContinuation = page.continuation
        } catch {
            guard commentsGeneration == targetCommentsGeneration,
                  videoGeneration == targetVideoGeneration,
                  activeVideoId == targetVideoId,
                  isSessionActive?() ?? true else { return }
            commentsError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    public func loadMoreComments(using client: any InnerTubeService) async {
        guard let token = commentsContinuation, !isLoadingMoreComments, !isLoadingComments else { return }
        let targetVideoId = activeVideoId
        let targetVideoGeneration = videoGeneration
        let targetCommentsGeneration = commentsGeneration
        isLoadingMoreComments = true
        defer {
            if commentsGeneration == targetCommentsGeneration,
               videoGeneration == targetVideoGeneration,
               activeVideoId == targetVideoId {
                isLoadingMoreComments = false
            }
        }

        do {
            let page = try await client.fetchComments(continuation: token)
            guard commentsGeneration == targetCommentsGeneration,
                  videoGeneration == targetVideoGeneration,
                  activeVideoId == targetVideoId,
                  isSessionActive?() ?? true else { return }
            let existingIDs = Set(comments.map(\.id))
            let newItems = page.items.filter { !existingIDs.contains($0.id) }
            comments.append(contentsOf: newItems)
            commentsContinuation = page.continuation
        } catch {
            guard commentsGeneration == targetCommentsGeneration,
                  videoGeneration == targetVideoGeneration,
                  activeVideoId == targetVideoId,
                  isSessionActive?() ?? true else { return }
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
        let targetVideoGeneration = videoGeneration
        let targetCommentsGeneration = commentsGeneration
        loadingRepliesFor.insert(comment.id)
        defer {
            if commentsGeneration == targetCommentsGeneration,
               videoGeneration == targetVideoGeneration,
               activeVideoId == targetVideoId {
                loadingRepliesFor.remove(comment.id)
            }
        }

        do {
            let page = try await client.fetchComments(continuation: token)
            guard commentsGeneration == targetCommentsGeneration,
                  videoGeneration == targetVideoGeneration,
                  activeVideoId == targetVideoId,
                  isSessionActive?() ?? true else { return }
            expandedReplies[comment.id] = page.items
        } catch {
            guard commentsGeneration == targetCommentsGeneration,
                  videoGeneration == targetVideoGeneration,
                  activeVideoId == targetVideoId,
                  isSessionActive?() ?? true else { return }
            actionMessage = "Не удалось загрузить ответы"
        }
    }

    public func toggleLike(using client: any InnerTubeService) async {
        guard isSessionActive?() ?? true else { return }
        let targetVideoId = activeVideoId
        let targetVideoGeneration = videoGeneration
        likeMutationVersion &+= 1
        let mutationVersion = likeMutationVersion
        let target = !isLiked
        latestLikeRequestFailed = false
        pendingLikeCount += 1
        isLiked = target
        var didDecrement = false
        func decrementPendingIfSameVideo() {
            guard !didDecrement else { return }
            didDecrement = true
            if videoGeneration == targetVideoGeneration,
               activeVideoId == targetVideoId,
               pendingLikeCount > 0 {
                pendingLikeCount -= 1
            }
        }
        defer { decrementPendingIfSameVideo() }
        do {
            try await client.setLikeStatus(
                videoId: targetVideoId,
                liked: target,
                expectedSessionNamespace: expectedSessionNamespace
            )
            decrementPendingIfSameVideo()
            guard videoGeneration == targetVideoGeneration,
                  activeVideoId == targetVideoId,
                  isSessionActive?() ?? true else { return }
            if mutationVersion >= latestConfirmedLikeOpVersion {
                confirmedLiked = target
                latestConfirmedLikeOpVersion = mutationVersion
            }
            likeConfirmedVersion &+= 1
            if likeMutationVersion == mutationVersion {
                latestLikeRequestFailed = false
                isLiked = target
            } else if latestLikeRequestFailed, pendingLikeCount == 0 {
                isLiked = confirmedLiked
            }
        } catch {
            decrementPendingIfSameVideo()
            guard videoGeneration == targetVideoGeneration,
                  activeVideoId == targetVideoId,
                  isSessionActive?() ?? true else { return }
            if likeMutationVersion == mutationVersion {
                latestLikeRequestFailed = true
                isLiked = confirmedLiked
                actionMessage = (error as? LocalizedError)?.errorDescription ?? "Войдите в аккаунт, чтобы оценить видео"
            } else if latestLikeRequestFailed, pendingLikeCount == 0 {
                isLiked = confirmedLiked
            }
        }
    }

    public func toggleWatchLater(using client: any InnerTubeService) async {
        guard !isUpdatingWatchLater, isSessionActive?() ?? true else { return }
        let targetVideoId = activeVideoId
        let targetVideoGeneration = videoGeneration
        let previousSaved = isSavedToWatchLater
        let hadDetailsBeforeToggle = (details != nil)
        let target = !previousSaved
        watchLaterMutationVersion &+= 1
        let mutationVersion = watchLaterMutationVersion
        latestWatchLaterOpVersionByVideo[targetVideoId] = mutationVersion
        isUpdatingWatchLater = true
        isSavedToWatchLater = target
        defer {
            if videoGeneration == targetVideoGeneration,
               activeVideoId == targetVideoId,
               watchLaterMutationVersion == mutationVersion {
                isUpdatingWatchLater = false
            }
        }
        do {
            try await client.editWatchLater(
                videoId: targetVideoId,
                add: target,
                expectedSessionNamespace: expectedSessionNamespace
            )
            guard isSessionActive?() ?? true else { return }
            if latestWatchLaterOpVersionByVideo[targetVideoId] == mutationVersion {
                onWatchLaterChanged?(targetVideoId, target)
            }
            guard videoGeneration == targetVideoGeneration,
                  activeVideoId == targetVideoId,
                  watchLaterMutationVersion == mutationVersion else { return }
            watchLaterConfirmedVersion &+= 1
            hasConfirmedWatchLaterEdit = true
            isSavedToWatchLater = target
            actionMessage = target ? "Добавлено в «Смотреть позже»" : "Удалено из «Смотреть позже»"
        } catch {
            guard videoGeneration == targetVideoGeneration,
                  activeVideoId == targetVideoId,
                  watchLaterMutationVersion == mutationVersion,
                  isSessionActive?() ?? true else { return }
            if !hasConfirmedWatchLaterEdit, !hadDetailsBeforeToggle, let serverSaved = details?.isSavedToWatchLater {
                isSavedToWatchLater = serverSaved
            } else {
                isSavedToWatchLater = previousSaved
            }
            actionMessage = (error as? LocalizedError)?.errorDescription ?? "Войдите в аккаунт для сохранения"
        }
    }

    public func toggleSubscribe(using client: any InnerTubeService) async {
        guard isSessionActive?() ?? true,
              let channelId = details?.channelId ?? activeChannelId else { return }
        let targetVideoId = activeVideoId
        let targetVideoGeneration = videoGeneration
        subscribeMutationVersion &+= 1
        let mutationVersion = subscribeMutationVersion
        let accountOpVersion = beginSubscriptionMutation?(channelId)
        if let accountOpVersion, accountOpVersion == 0 {
            return
        }
        let target = !isSubscribed
        latestSubscribeRequestFailed = false
        pendingSubscribeCount += 1
        isSubscribed = target
        var didDecrement = false
        func decrementPendingIfSameVideo() {
            guard !didDecrement else { return }
            didDecrement = true
            if videoGeneration == targetVideoGeneration,
               activeVideoId == targetVideoId,
               pendingSubscribeCount > 0 {
                pendingSubscribeCount -= 1
            }
        }
        defer { decrementPendingIfSameVideo() }
        do {
            try await client.setSubscription(
                channelId: channelId,
                subscribe: target,
                expectedSessionNamespace: expectedSessionNamespace
            )
            decrementPendingIfSameVideo()
            guard isSessionActive?() ?? true else { return }
            let latestAccountOp = latestConfirmedAccountSubscribeOpVersionByChannel[channelId, default: 0]
            var isNewestAccountOp = accountOpVersion.map { $0 >= latestAccountOp } ?? true
            if isNewestAccountOp,
               mutationVersion >= latestConfirmedSubscribeOpVersionByChannel[channelId, default: 0] {
                if let onSubscriptionMutationConfirmed {
                    let accepted = onSubscriptionMutationConfirmed(channelId, target, accountOpVersion ?? 0)
                    if !accepted {
                        isNewestAccountOp = false
                    }
                } else {
                    onSubscriptionChanged?(channelId, target)
                }
                if isNewestAccountOp {
                    if let accountOpVersion {
                        latestConfirmedAccountSubscribeOpVersionByChannel[channelId] = max(
                            latestConfirmedAccountSubscribeOpVersionByChannel[channelId, default: 0],
                            accountOpVersion
                        )
                    }
                    latestConfirmedSubscribeOpVersionByChannel[channelId] = max(
                        latestConfirmedSubscribeOpVersionByChannel[channelId, default: 0],
                        mutationVersion
                    )
                }
            }
            guard videoGeneration == targetVideoGeneration,
                  activeVideoId == targetVideoId else { return }
            if isNewestAccountOp, mutationVersion >= latestConfirmedSubscribeOpVersion {
                confirmedSubscribed = target
                latestConfirmedSubscribeOpVersion = mutationVersion
            }
            subscribeConfirmedVersion &+= 1
            if subscribeMutationVersion == mutationVersion {
                latestSubscribeRequestFailed = false
                isSubscribed = isNewestAccountOp ? target : confirmedSubscribed
            } else if latestSubscribeRequestFailed, pendingSubscribeCount == 0 {
                isSubscribed = confirmedSubscribed
            }
        } catch {
            decrementPendingIfSameVideo()
            guard videoGeneration == targetVideoGeneration,
                  activeVideoId == targetVideoId,
                  isSessionActive?() ?? true else { return }
            let latestAccountOp = latestConfirmedAccountSubscribeOpVersionByChannel[channelId, default: 0]
            let isNewestAccountOp = accountOpVersion.map { $0 >= latestAccountOp } ?? true
            if subscribeMutationVersion == mutationVersion {
                if isNewestAccountOp {
                    latestSubscribeRequestFailed = true
                    isSubscribed = confirmedSubscribed
                    actionMessage = (error as? LocalizedError)?.errorDescription ?? "Войдите в аккаунт, чтобы подписаться"
                } else {
                    latestSubscribeRequestFailed = false
                    isSubscribed = confirmedSubscribed
                }
            } else if latestSubscribeRequestFailed, pendingSubscribeCount == 0 {
                isSubscribed = confirmedSubscribed
            }
        }
    }
}
