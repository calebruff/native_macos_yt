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

    private struct CommentCursor {
        var next: String?
        var seen: Set<String> = []
        var error: String?
    }

    private var replyCursors: [String: CommentCursor] = [:]
    public private(set) var expandedReplies: [String: [CommentItem]] = [:]
    public private(set) var loadingRepliesFor: Set<String> = []

    public var currentWatchURL: URL {
        URL(string: "https://www.youtube.com/watch?v=\(activeVideoId)") ?? video.watchURL
    }

    private let watchLaterLookup: (@MainActor (String) -> Bool)?
    private let onWatchLaterChanged: (@MainActor (String, Bool) -> Void)?
    @ObservationIgnored var nextAccountEvent: (@MainActor () -> UInt64)?
    @ObservationIgnored var onLikeConfirmed: (@MainActor (String, Bool, UInt64) -> Void)?
    @ObservationIgnored var onWatchLaterDetails: (@MainActor (String, Bool, UInt64) -> Void)?
    @ObservationIgnored var onSubscriptionDetails: (@MainActor (String, Bool?, UInt64) -> Bool?)?
    @ObservationIgnored private var detailsReadVersion: UInt64 = 0
    private let onSubscriptionChanged: (@MainActor (String, Bool) -> Void)?
    private let isSessionActive: (@MainActor () -> Bool)?
    private let expectedSessionNamespace: String?
    private let beginSubscriptionMutation: (@MainActor (String) -> UInt64)?
    private let onSubscriptionMutationConfirmed: (@MainActor (String, Bool, UInt64) -> Bool)?
    private let beginWatchLaterMutation: (@MainActor (String) -> UInt64)?
    private let onWatchLaterMutationConfirmed: (@MainActor (String, Bool, UInt64) -> Bool)?
    private let isWatchLaterIntentObsolete: (@MainActor (String, UInt64) -> Bool)?
    private let subscriptionLookup: (@MainActor (String) -> Bool?)?
    private var activeChannelId: String?
    private var hasTriggeredCommentsLoad = false
    private var lastDetailsConfirmedCommentsAvailability = false
    private var loadedCommentTokens: Set<String> = []
    private var isUpdatingWatchLater = false
    private var watchLaterConfirmationDuringEdit: Bool?
    private var hasConfirmedWatchLaterEdit = false
    private var confirmedLiked = false
    private var confirmedSubscribed = false
    private var latestLikeRequestFailed = false
    private var latestConfirmedLikeOpVersion: UInt64 = 0
    private var latestConfirmedSubscribeOpVersion: UInt64 = 0
    private var pendingLikeCount = 0
    // Local mutation ID -> account-wide operation ID (0 for standalone stores).
    private var pendingSubscriptions: [UInt64: UInt64] = [:]
    private var latestWatchLaterOpVersionByVideo: [String: UInt64] = [:]
    private var latestConfirmedSubscribeOpVersionByChannel: [String: UInt64] = [:]
    private var subscriptionConfirmations: [String: (version: UInt64, subscribed: Bool)] = [:]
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
        onSubscriptionMutationConfirmed: (@MainActor (String, Bool, UInt64) -> Bool)? = nil,
        beginWatchLaterMutation: (@MainActor (String) -> UInt64)? = nil,
        onWatchLaterMutationConfirmed: (@MainActor (String, Bool, UInt64) -> Bool)? = nil,
        isWatchLaterIntentObsolete: (@MainActor (String, UInt64) -> Bool)? = nil,
        subscriptionLookup: (@MainActor (String) -> Bool?)? = nil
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
        self.beginWatchLaterMutation = beginWatchLaterMutation
        self.onWatchLaterMutationConfirmed = onWatchLaterMutationConfirmed
        self.isWatchLaterIntentObsolete = isWatchLaterIntentObsolete
        self.subscriptionLookup = subscriptionLookup
        if let channelId = video.channelId, let subscribed = subscriptionLookup?(channelId) {
            self.isSubscribed = subscribed
            self.confirmedSubscribed = subscribed
        }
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

    public func syncExternalWatchLaterState(for videoId: String, saved: Bool, readVersion: UInt64? = nil) {
        guard activeVideoId == videoId else { return }
        if isUpdatingWatchLater {
            watchLaterConfirmationDuringEdit = saved
            return
        }
        // An older playlist can provide a fallback while details are loading,
        // but must not invalidate a newer explicit answer for this video.
        if isLoadingDetails, let readVersion, readVersion < detailsReadVersion {
            isSavedToWatchLater = saved
            return
        }
        watchLaterMutationVersion &+= 1
        watchLaterConfirmedVersion &+= 1
        latestWatchLaterOpVersionByVideo[videoId] = watchLaterMutationVersion
        hasConfirmedWatchLaterEdit = true
        isSavedToWatchLater = saved
    }

    func observeSubscription(for channelId: String, subscribed: Bool) {
        guard activeChannelId == channelId else { return }
        confirmedSubscribed = subscribed
        if pendingSubscriptions.isEmpty { isSubscribed = subscribed }
    }

    public func syncExternalSubscriptionState(
        for channelId: String,
        subscribed: Bool,
        operationVersion: UInt64 = 0
    ) {
        if operationVersion > 0 {
            guard operationVersion >= (subscriptionConfirmations[channelId]?.version ?? 0) else {
                return
            }
            subscriptionConfirmations[channelId] = (operationVersion, subscribed)
        }
        guard (details?.channelId ?? activeChannelId) == channelId else {
            return
        }
        if !pendingSubscriptions.isEmpty {
            confirmedSubscribed = subscribed
            subscribeConfirmedVersion &+= 1
            if pendingSubscriptions.values.allSatisfy({ $0 > 0 && $0 <= operationVersion }) {
                isSubscribed = subscribed
            }
            return
        }
        subscribeMutationVersion &+= 1
        subscribeConfirmedVersion &+= 1
        latestConfirmedSubscribeOpVersion = subscribeMutationVersion
        latestConfirmedSubscribeOpVersionByChannel[channelId] = subscribeMutationVersion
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
        let knownSubscription = channelId.flatMap { subscriptionLookup?($0) ?? subscriptionConfirmations[$0]?.subscribed }
        isSubscribed = knownSubscription ?? false
        confirmedSubscribed = knownSubscription ?? false
        latestConfirmedSubscribeOpVersion = subscribeMutationVersion
        isSavedToWatchLater = savedToWatchLater
        actionMessage = nil
        hasTriggeredCommentsLoad = false
        lastDetailsConfirmedCommentsAvailability = false
        loadedCommentTokens.removeAll()
        isUpdatingWatchLater = false
        watchLaterConfirmationDuringEdit = nil
        hasConfirmedWatchLaterEdit = false
        pendingLikeCount = 0
        pendingSubscriptions.removeAll()
        comments = []
        commentsContinuation = nil
        isLoadingComments = false
        isLoadingMoreComments = false
        commentsError = nil
        expandedReplies = [:]
        replyCursors = [:]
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
        let hadPendingSubscribeAtStart = !pendingSubscriptions.isEmpty
        let confirmationsAtStart = subscriptionConfirmations
        let startSubscribeVersion = subscribeMutationVersion
        let startSubscribeConfirmedVersion = subscribeConfirmedVersion
        let hadPendingWatchLaterAtStart = isUpdatingWatchLater
        let startWatchLaterVersion = watchLaterMutationVersion
        let startWatchLaterConfirmedVersion = watchLaterConfirmedVersion
        detailsReadVersion = nextAccountEvent?() ?? 0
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
            guard loaded.videoId == targetVideoId,
                  !loaded.title.isEmpty || !loaded.channelName.isEmpty || !loaded.descriptionText.isEmpty
                  || loaded.channelId != nil || !loaded.chapters.isEmpty || loaded.commentsContinuation != nil else {
                throw InnerTubeError.invalidResponse
            }
            let previousChannel = activeChannelId
            let hadDetails = details != nil
            details = loaded.preservingOmittedPresentation(from: details)
            lastDetailsConfirmedCommentsAvailability = loaded.hasKnownCommentsAvailability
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
               likeConfirmedVersion == startLikeConfirmedVersion,
               let liked = loaded.likeStatus {
                confirmedLiked = liked
                latestConfirmedLikeOpVersion = likeMutationVersion
                latestLikeRequestFailed = false
                isLiked = liked
                likeCountText = loaded.likeCountText
            } else if likeCountText == nil {
                likeCountText = loaded.likeCountText
            }
            if !hadPendingSubscribeAtStart,
               pendingSubscriptions.isEmpty,
               subscribeMutationVersion == startSubscribeVersion,
               subscribeConfirmedVersion == startSubscribeConfirmedVersion {
                // The channel may only become known when the details request returns.
                var subscribed = loaded.subscriptionStatus
                if let channelId = activeChannelId,
                   let confirmation = subscriptionConfirmations[channelId],
                   confirmation.version > (confirmationsAtStart[channelId]?.version ?? 0) {
                    subscribed = confirmation.subscribed
                } else if let channelId = activeChannelId {
                    subscribed = onSubscriptionDetails?(channelId, subscribed, detailsReadVersion) ?? subscribed
                    if subscribed == nil, !hadDetails || previousChannel != channelId {
                        subscribed = subscriptionLookup?(channelId) ?? subscriptionConfirmations[channelId]?.subscribed
                    }
                }
                if let subscribed {
                    confirmedSubscribed = subscribed
                    latestConfirmedSubscribeOpVersion = subscribeMutationVersion
                    isSubscribed = subscribed
                }
            }
            if !hadPendingWatchLaterAtStart,
               !isUpdatingWatchLater,
               watchLaterMutationVersion == startWatchLaterVersion,
               watchLaterConfirmedVersion == startWatchLaterConfirmedVersion {
                if let parsedSaved = loaded.isSavedToWatchLater {
                    isSavedToWatchLater = parsedSaved
                    hasConfirmedWatchLaterEdit = false
                    if loaded.videoId == targetVideoId {
                        onWatchLaterDetails?(targetVideoId, parsedSaved, detailsReadVersion)
                    }
                } else if let lookupSaved = watchLaterLookup?(targetVideoId) {
                    isSavedToWatchLater = lookupSaved
                    hasConfirmedWatchLaterEdit = false
                }
            }
            if lastDetailsConfirmedCommentsAvailability {
                commentsContinuation = loaded.commentsContinuation
            }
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

        // A missing comment section in a partial response does not establish that comments disappeared.
        guard lastDetailsConfirmedCommentsAvailability else { return }
        let shouldReloadComments = hadCommentsActivityBeforeReload
            || hasTriggeredCommentsLoad
            || isLoadingComments
            || !comments.isEmpty
            || commentsError != nil

        commentsGeneration &+= 1
        isLoadingComments = false
        isLoadingMoreComments = false
        hasTriggeredCommentsLoad = false
        loadedCommentTokens.removeAll()
        commentsError = nil
        loadingRepliesFor = []

        if commentsContinuation == nil {
            // Explicitly empty or disabled. Otherwise keep showing the previous
            // threads until the replacement page has arrived successfully.
            comments = []
            expandedReplies = [:]
            replyCursors = [:]
        } else if shouldReloadComments {
            await loadInitialCommentsIfNeeded(using: client)
        }
    }

    public func loadInitialCommentsIfNeeded(using client: any InnerTubeService) async {
        guard !hasTriggeredCommentsLoad else { return }
        await loadMoreComments(using: client)
    }

    public func loadMoreComments(using client: any InnerTubeService) async {
        guard let token = commentsContinuation, !isLoadingMoreComments, !isLoadingComments else { return }
        let generation = commentsGeneration
        let replacing = !hasTriggeredCommentsLoad
        isLoadingComments = replacing
        isLoadingMoreComments = !replacing
        commentsError = nil
        defer {
            if commentsGeneration == generation {
                isLoadingComments = false
                isLoadingMoreComments = false
            }
        }

        let cursor = CommentCursor(next: token, seen: loadedCommentTokens)
        guard let batch = await fetchCommentBatch(cursor, existing: replacing ? [] : comments,
                                                  generation: generation, using: client),
              generation == commentsGeneration, isSessionActive?() ?? true else { return }
        // Publish a new cursor only once. The view task is keyed by this token.
        loadedCommentTokens = batch.cursor.seen
        commentsContinuation = batch.cursor.next
        commentsError = batch.cursor.error
        guard commentsError == nil else { return }
        if replacing {
            comments = batch.items
            expandedReplies = [:]
            replyCursors = [:]
        } else {
            comments.append(contentsOf: batch.items)
        }
        hasTriggeredCommentsLoad = true
    }

    // Both top-level comments and replies may have header-only pages.
    // Stop on cycles, keep the failed token, and bound automatic traversal.
    private func fetchCommentBatch(
        _ initial: CommentCursor,
        existing: [CommentItem],
        generation: UInt64,
        using client: any InnerTubeService
    ) async -> (items: [CommentItem], cursor: CommentCursor)? {
        var cursor = initial
        cursor.error = nil
        var ids = Set(existing.map(\.id))
        for _ in 0..<5 {
            guard let token = cursor.next else { break }
            do {
                let page = try await client.fetchComments(continuation: token)
                guard generation == commentsGeneration, isSessionActive?() ?? true else { return nil }
                cursor.seen.insert(token)
                cursor.next = page.continuation.flatMap {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || cursor.seen.contains($0) ? nil : $0
                }
                let items = page.items.filter { ids.insert($0.id).inserted }
                if !items.isEmpty { return (items, cursor) }
            } catch {
                cursor.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                break
            }
        }
        return ([], cursor)
    }

    public func hasMoreReplies(for id: String) -> Bool {
        replyCursors[id]?.next != nil
    }

    public func repliesError(for id: String) -> String? {
        replyCursors[id]?.error
    }

    public func toggleReplies(for comment: CommentItem, using client: any InnerTubeService) async {
        guard !loadingRepliesFor.contains(comment.id), !isLoadingComments else { return }
        if expandedReplies.removeValue(forKey: comment.id) != nil {
            replyCursors.removeValue(forKey: comment.id)
            return
        }
        guard let token = comment.repliesContinuation else { return }
        replyCursors[comment.id] = CommentCursor(next: token)
        await loadMoreReplies(for: comment.id, using: client)
    }

    public func loadMoreReplies(for id: String, using client: any InnerTubeService) async {
        guard !isLoadingComments, let cursor = replyCursors[id], cursor.next != nil,
              loadingRepliesFor.insert(id).inserted else { return }
        let generation = commentsGeneration
        defer {
            if commentsGeneration == generation { loadingRepliesFor.remove(id) }
        }
        guard let batch = await fetchCommentBatch(cursor, existing: expandedReplies[id] ?? [],
                                                  generation: generation, using: client),
              commentsGeneration == generation, isSessionActive?() ?? true else { return }
        replyCursors[id] = batch.cursor
        expandedReplies[id, default: []].append(contentsOf: batch.items)
    }

    public func toggleLike(using client: any InnerTubeService) async {
        guard isSessionActive?() ?? true else { return }
        let targetVideoId = activeVideoId
        let targetVideoGeneration = videoGeneration
        likeMutationVersion &+= 1
        let mutationVersion = likeMutationVersion
        let target = !isLiked
        let intent = nextAccountEvent?() ?? mutationVersion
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
            guard isSessionActive?() ?? true else { return }
            // The tab may already be showing another video when the write succeeds.
            onLikeConfirmed?(targetVideoId, target, intent)
            guard videoGeneration == targetVideoGeneration, activeVideoId == targetVideoId else { return }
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
        let accountOpVersion = beginWatchLaterMutation?(targetVideoId)
        if let accountOpVersion, accountOpVersion == 0 {
            actionMessage = "Войдите в аккаунт для сохранения"
            return
        }
        latestWatchLaterOpVersionByVideo[targetVideoId] = mutationVersion
        isUpdatingWatchLater = true
        watchLaterConfirmationDuringEdit = nil
        isSavedToWatchLater = target
        defer {
            if videoGeneration == targetVideoGeneration,
               activeVideoId == targetVideoId,
               watchLaterMutationVersion == mutationVersion {
                isUpdatingWatchLater = false
                watchLaterConfirmationDuringEdit = nil
            }
        }
        do {
            try await client.editWatchLater(
                videoId: targetVideoId,
                add: target,
                expectedSessionNamespace: expectedSessionNamespace
            )
            guard isSessionActive?() ?? true else { return }
            var accepted = true
            if latestWatchLaterOpVersionByVideo[targetVideoId] == mutationVersion {
                if let onWatchLaterMutationConfirmed, let accountOpVersion {
                    accepted = onWatchLaterMutationConfirmed(targetVideoId, target, accountOpVersion)
                } else {
                    onWatchLaterChanged?(targetVideoId, target)
                }
            } else {
                accepted = false
            }
            guard videoGeneration == targetVideoGeneration,
                  activeVideoId == targetVideoId,
                  watchLaterMutationVersion == mutationVersion else { return }
            watchLaterConfirmedVersion &+= 1
            hasConfirmedWatchLaterEdit = true
            if accepted {
                isSavedToWatchLater = target
                actionMessage = target ? "Добавлено в «Смотреть позже»" : "Удалено из «Смотреть позже»"
            } else {
                // A newer account-level confirmation already won. Do not replay this obsolete result.
                isSavedToWatchLater = watchLaterLookup?(targetVideoId) ?? watchLaterConfirmationDuringEdit ?? previousSaved
            }
        } catch {
            guard videoGeneration == targetVideoGeneration,
                  activeVideoId == targetVideoId,
                  watchLaterMutationVersion == mutationVersion,
                  isSessionActive?() ?? true else { return }
            if let accountOpVersion, isWatchLaterIntentObsolete?(targetVideoId, accountOpVersion) == true {
                isSavedToWatchLater = watchLaterLookup?(targetVideoId) ?? watchLaterConfirmationDuringEdit ?? previousSaved
                hasConfirmedWatchLaterEdit = true
                return
            }
            if let confirmed = watchLaterConfirmationDuringEdit {
                isSavedToWatchLater = confirmed
                hasConfirmedWatchLaterEdit = true
                if confirmed == target { return }
            } else if !hasConfirmedWatchLaterEdit, !hadDetailsBeforeToggle, let serverSaved = details?.isSavedToWatchLater {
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
        pendingSubscriptions[mutationVersion] = accountOpVersion ?? 0
        isSubscribed = target
        do {
            try await client.setSubscription(
                channelId: channelId,
                subscribe: target,
                expectedSessionNamespace: expectedSessionNamespace
            )
            pendingSubscriptions.removeValue(forKey: mutationVersion)
            guard isSessionActive?() ?? true else { return }
            let latestAccountOp = subscriptionConfirmations[channelId]?.version ?? 0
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
                        subscriptionConfirmations[channelId] = (accountOpVersion, target)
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
        } catch {
            pendingSubscriptions.removeValue(forKey: mutationVersion)
            guard videoGeneration == targetVideoGeneration,
                  activeVideoId == targetVideoId,
                  isSessionActive?() ?? true else { return }
            let latestAccountOp = subscriptionConfirmations[channelId]?.version ?? 0
            let isNewestAccountOp = accountOpVersion.map { $0 >= latestAccountOp } ?? true
            if subscribeMutationVersion == mutationVersion, isNewestAccountOp {
                actionMessage = (error as? LocalizedError)?.errorDescription ?? "Войдите в аккаунт, чтобы подписаться"
            }
        }
        // Another tab may have confirmed a newer value while this tab still
        // had an older request in flight. Always settle on that value at rest.
        if subscribeMutationVersion == mutationVersion || pendingSubscriptions.isEmpty {
            isSubscribed = confirmedSubscribed
        }
    }
}
