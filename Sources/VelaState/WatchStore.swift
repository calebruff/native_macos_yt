import Foundation
import Observation
import Synchronization
import VelaCore

// SwiftUI can start a new screen task before or after cancelling the old one.
// Share a live read between overlapping appearances. Withdraw the last reader
// synchronously so a new appearance never waits for a cancelled transport.
private final class WatchRead<Result: Sendable>: Sendable {
    private struct State {
        var readers: Int = 1
        var isFinished = false
        var isCancelled = false
        var task: Task<Result, Never>?
    }

    private let state = Mutex(State())
    private let onDeactivated: @Sendable (WatchRead<Result>, Bool) -> Void

    @MainActor
    init(
        onDeactivated: @escaping @Sendable (WatchRead<Result>, Bool) -> Void = { _, _ in },
        _ operation: @escaping @MainActor @Sendable (WatchRead<Result>) async -> Result
    ) {
        self.onDeactivated = onDeactivated
        let task = Task { @MainActor [self] in
            defer {
                self.markFinished()
            }
            return await operation(self)
        }
        state.withLock { state in
            state.task = task
            if state.isCancelled {
                task.cancel()
            }
        }
    }

    var isActive: Bool {
        state.withLock { !$0.isFinished && !$0.isCancelled && $0.readers > 0 }
    }

    func join() -> Bool {
        state.withLock { state in
            guard !state.isFinished, !state.isCancelled, state.readers > 0 else { return false }
            state.readers += 1
            return true
        }
    }

    func markFinished() {
        let shouldNotify = state.withLock { state -> Bool in
            guard !state.isFinished else { return false }
            let wasActive = !state.isCancelled && state.readers > 0
            state.isFinished = true
            return wasActive
        }
        if shouldNotify {
            onDeactivated(self, false)
        }
    }

    func cancel() {
        let shouldNotify = state.withLock { state -> Bool in
            let wasActive = !state.isFinished && !state.isCancelled && state.readers > 0
            state.isCancelled = true
            state.task?.cancel()
            return wasActive
        }
        if shouldNotify {
            onDeactivated(self, true)
        }
    }

    @MainActor
    func value() async -> Result {
        guard let task = state.withLock({ $0.task }) else {
            preconditionFailure("WatchRead task was not initialized")
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            let becameInactive = self.state.withLock { state -> Bool in
                guard state.readers > 0 else { return false }
                state.readers -= 1
                guard state.readers == 0 else { return false }
                let wasActive = !state.isFinished && !state.isCancelled
                state.isCancelled = true
                state.task?.cancel()
                return wasActive
            }
            if becameInactive {
                self.onDeactivated(self, true)
            }
        }
    }
}

@MainActor
@Observable
public final class WatchStore {
    public private(set) var video: VideoItem
    public private(set) var activeVideoId: String
    public private(set) var activeVideoTitle: String
    public private(set) var activeChannelName: String
    public private(set) var activeChannelId: String?
    public var activeChannelAvatarURL: URL? {
        if let avatar = details?.channelAvatarURL { return avatar }
        guard video.id == activeVideoId, video.channelId == activeChannelId else { return nil }
        return video.channelAvatarURL
    }
    var activeChannelSummary: ChannelSummary? {
        guard let activeChannelId, !activeChannelId.isEmpty, !activeChannelName.isEmpty else { return nil }
        return ChannelSummary(id: activeChannelId, title: activeChannelName, avatarURL: activeChannelAvatarURL)
    }

    public private(set) var details: WatchDetails?
    @ObservationIgnored private var detailsRead: WatchRead<Bool>?
    private var detailsReadActive = false
    public var isLoadingDetails: Bool { detailsReadActive && detailsRead?.isActive == true }
    public private(set) var detailsError: String?

    public var isLiked: Bool { library.likes.value(for: activeVideoId, pending: pendingLike) }
    public var isUpdatingLike: Bool { pendingLike != nil }
    public private(set) var likeCountText: String?
    public var isSubscribed: Bool {
        guard let activeChannelId else { return false }
        return library.subscriptions.value(for: activeChannelId, pending: pendingSubscription)
    }
    public var isUpdatingSubscription: Bool { pendingSubscription != nil }
    public var isSavedToWatchLater: Bool {
        library.watchLater.value(for: activeVideoId, pending: pendingSave)
    }
    public var isUpdatingWatchLater: Bool { pendingSave != nil }
    private enum ActionNotice {
        case failure(String)
        case watchLaterConfirmation(version: UInt64)
    }
    private var actionNotice: ActionNotice?
    public var actionMessage: String? {
        switch actionNotice {
        case nil: return nil
        case .failure(let message): return message
        case .watchLaterConfirmation(let version):
            // Observe the shared membership. A subsequent decision about this
            // video invalidates the notice even if the value later flips back.
            let saved = isSavedToWatchLater
            guard library.watchLater.currentVersion(for: activeVideoId) == version else { return nil }
            return saved ? "Добавлено в «Смотреть позже»" : "Удалено из «Смотреть позже»"
        }
    }

    public private(set) var comments: [CommentItem] = []
    public private(set) var commentsContinuation: String?
    @ObservationIgnored private var commentsRead: WatchRead<Void>?
    private var commentsReadActive = false
    public var isLoadingComments: Bool { !hasTriggeredCommentsLoad && commentsReadActive && commentsRead?.isActive == true }
    public var isLoadingMoreComments: Bool { hasTriggeredCommentsLoad && commentsReadActive && commentsRead?.isActive == true }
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
    private var library = AccountLibrary()
    private var pendingLike: LibraryMembership.Edit?
    private var pendingSubscription: LibraryMembership.Edit?
    private var pendingSave: LibraryMembership.Edit?
    private let onSubscriptionChanged: (@MainActor (String, Bool) -> Void)?
    private let isSessionActive: (@MainActor () -> Bool)?
    // Closing a tab revokes its reads. Already submitted edits can still
    // confirm against the same account session after the tab disappears.
    @ObservationIgnored var isTabOpen: (@MainActor () -> Bool)?
    private var canRead: Bool {
        !Task.isCancelled && (isSessionActive?() ?? true) && (isTabOpen?() ?? true)
    }
    private let expectedSessionNamespace: String?
    private let beginSubscriptionMutation: (@MainActor (String) -> UInt64)?
    private let onSubscriptionMutationConfirmed: (@MainActor (String, Bool, UInt64) -> Bool)?
    private let beginWatchLaterMutation: (@MainActor (String) -> UInt64)?
    private let onWatchLaterMutationConfirmed: (@MainActor (String, Bool, UInt64) -> Bool)?
    private let isWatchLaterIntentObsolete: (@MainActor (String, UInt64) -> Bool)?
    private let subscriptionLookup: (@MainActor (String) -> Bool?)?
    private var hasTriggeredCommentsLoad = false
    private var lastDetailsConfirmedCommentsAvailability = false
    private var loadedCommentTokens: Set<String> = []
    private var replyGeneration: UInt64 = 0
    private var videoGeneration: UInt64 = 0
    private var detailsGeneration: UInt64 = 0
    private var commentsGeneration: UInt64 = 0
    private var commentsReadGeneration: UInt64 = 0

    // App-managed stores always read the session's shared library. The public
    // initializer below also supports standalone playback and legacy callbacks.
    convenience init(
        video: VideoItem,
        library: AccountLibrary,
        isSessionActive: @escaping @MainActor () -> Bool
    ) {
        self.init(video: video, isSessionActive: isSessionActive, expectedSessionNamespace: library.namespace)
        self.library = library
    }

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
        if initialSavedToWatchLater || watchLaterLookup?(video.id) == true {
            library.watchLater.seed([video.id])
        }
        if let channelId = video.channelId, subscriptionLookup?(channelId) == true {
            library.subscriptions.seed([channelId])
        }
    }

    private func updateChannel(id: String?, name: String) {
        if let id, !id.isEmpty, id != activeChannelId {
            activeChannelId = id
            activeChannelName = name
        } else if !name.isEmpty {
            activeChannelName = name
        }
    }

    public func retarget(to newVideo: VideoItem, savedToWatchLater: Bool? = nil) {
        self.video = newVideo
        guard newVideo.id != activeVideoId else {
            if details == nil {
                if !newVideo.title.isEmpty {
                    activeVideoTitle = newVideo.title
                }
                updateChannel(id: newVideo.channelId, name: newVideo.channelName)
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
        let membership = library.watchLater
        membership.observe(videoId, value: saved, at: readVersion ?? membership.beginRead())
    }

    public func syncExternalSubscriptionState(
        for channelId: String,
        subscribed: Bool,
        operationVersion: UInt64 = 0
    ) {
        let membership = library.subscriptions
        membership.confirm(membership.beginEdit(channelId, value: subscribed,
                                               intent: operationVersion == 0 ? nil : operationVersion))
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
        commentsReadGeneration &+= 1
        pendingLike = nil
        pendingSubscription = nil
        pendingSave = nil
        activeVideoId = videoId
        activeVideoTitle = title
        activeChannelName = channelName
        activeChannelId = channelId
        details = nil
        detailsError = nil
        let previousDetailsRead = detailsRead
        detailsRead = nil
        detailsReadActive = false
        previousDetailsRead?.cancel()
        likeCountText = nil
        if savedToWatchLater { library.watchLater.seed([videoId]) }
        if let channelId, subscriptionLookup?(channelId) == true {
            library.subscriptions.seed([channelId])
        }
        actionNotice = nil
        hasTriggeredCommentsLoad = false
        lastDetailsConfirmedCommentsAvailability = false
        loadedCommentTokens.removeAll()
        comments = []
        commentsContinuation = nil
        let previousCommentsRead = commentsRead
        commentsRead = nil
        commentsReadActive = false
        previousCommentsRead?.cancel()
        commentsError = nil
        expandedReplies = [:]
        replyCursors = [:]
        loadingRepliesFor = []
    }

    public func cancelReads() {
        replyGeneration &+= 1
        detailsGeneration &+= 1
        commentsGeneration &+= 1
        commentsReadGeneration &+= 1

        let previousDetailsRead = detailsRead
        detailsRead = nil
        detailsReadActive = false
        previousDetailsRead?.cancel()

        let previousCommentsRead = commentsRead
        commentsRead = nil
        commentsReadActive = false
        previousCommentsRead?.cancel()

        loadingRepliesFor.removeAll()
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

    private nonisolated func notifyDetailsReadDeactivated(_ read: WatchRead<Bool>, cancelled: Bool) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.clearDetailsReadIfCurrent(read, bumpGeneration: cancelled)
            }
        } else {
            Task { @MainActor [weak self] in
                self?.clearDetailsReadIfCurrent(read, bumpGeneration: cancelled)
            }
        }
    }

    private func clearDetailsReadIfCurrent(_ read: WatchRead<Bool>, bumpGeneration: Bool) {
        guard detailsRead === read else { return }
        detailsRead = nil
        detailsReadActive = false
        if bumpGeneration {
            detailsGeneration &+= 1
        }
    }

    private nonisolated func notifyCommentsReadDeactivated(_ read: WatchRead<Void>, cancelled: Bool) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.clearCommentsReadIfCurrent(read, bumpGeneration: cancelled)
            }
        } else {
            Task { @MainActor [weak self] in
                self?.clearCommentsReadIfCurrent(read, bumpGeneration: cancelled)
            }
        }
    }

    private func clearCommentsReadIfCurrent(_ read: WatchRead<Void>, bumpGeneration: Bool) {
        guard commentsRead === read else { return }
        commentsRead = nil
        commentsReadActive = false
        if bumpGeneration {
            commentsReadGeneration &+= 1
        }
    }

    public func loadDetails(using client: any InnerTubeService) async {
        _ = await performLoadDetails(using: client)
    }

    @discardableResult
    private func performLoadDetails(using client: any InnerTubeService) async -> (loaded: Bool, generation: UInt64) {
        guard canRead else { return (false, detailsGeneration) }
        if let read = detailsRead, read.join() {
            let generation = detailsGeneration
            return (await read.value(), generation)
        }
        detailsError = nil
        detailsGeneration &+= 1
        let targetDetailsGeneration = detailsGeneration
        let read = WatchRead<Bool>(onDeactivated: { [weak self] finishedRead, cancelled in
            self?.notifyDetailsReadDeactivated(finishedRead, cancelled: cancelled)
        }) { [weak self] _ in
            guard let self else { return false }
            return await self.fetchDetails(using: client, targetDetailsGeneration: targetDetailsGeneration)
        }
        detailsRead = read
        detailsReadActive = read.isActive
        return (await read.value(), targetDetailsGeneration)
    }

    private func fetchDetails(using client: any InnerTubeService, targetDetailsGeneration: UInt64) async -> Bool {
        guard canRead, detailsGeneration == targetDetailsGeneration else { return false }
        let targetVideoId = activeVideoId
        let targetVideoGeneration = videoGeneration
        let likeRead = library.likes.beginRead()
        let subscriptionRead = library.subscriptions.beginRead()
        let watchLaterRead = library.watchLater.beginRead()

        do {
            let loaded = try await client.fetchWatchDetails(videoId: targetVideoId)
            guard detailsGeneration == targetDetailsGeneration,
                  videoGeneration == targetVideoGeneration,
                  activeVideoId == targetVideoId, canRead else { return false }
            guard loaded.videoId == targetVideoId,
                  !loaded.title.isEmpty || !loaded.channelName.isEmpty || !loaded.descriptionText.isEmpty
                  || loaded.channelId != nil || !loaded.chapters.isEmpty || loaded.commentsContinuation != nil else {
                throw InnerTubeError.invalidResponse
            }
            details = loaded.preservingOmittedPresentation(from: details, previousChannelId: activeChannelId)
            lastDetailsConfirmedCommentsAvailability = loaded.hasKnownCommentsAvailability
            if !loaded.title.isEmpty {
                activeVideoTitle = loaded.title
            }
            updateChannel(id: loaded.channelId, name: loaded.channelName)
            if let liked = loaded.likeStatus,
               library.likes.observe(targetVideoId, value: liked, at: likeRead) {
                likeCountText = loaded.likeCountText
            } else if likeCountText == nil {
                likeCountText = loaded.likeCountText
            }
            if let channelId = activeChannelId {
                if let subscribed = loaded.subscriptionStatus {
                    library.subscriptions.observe(channelId, value: subscribed, at: subscriptionRead)
                } else if subscriptionLookup?(channelId) == true {
                    library.subscriptions.seed([channelId])
                }
            }
            if let saved = loaded.isSavedToWatchLater {
                library.watchLater.observe(targetVideoId, value: saved, at: watchLaterRead)
            } else if watchLaterLookup?(targetVideoId) == true {
                library.watchLater.seed([targetVideoId])
            }
            if lastDetailsConfirmedCommentsAvailability {
                commentsContinuation = loaded.commentsContinuation
            }
            return true
        } catch {
            guard detailsGeneration == targetDetailsGeneration,
                  videoGeneration == targetVideoGeneration,
                  activeVideoId == targetVideoId, canRead else { return false }
            detailsError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return false
        }
    }

    public func reload(using client: any InnerTubeService) async {
        guard canRead else { return }
        let hadCommentsActivityBeforeReload = hasTriggeredCommentsLoad
            || isLoadingComments
            || !comments.isEmpty
            || commentsError != nil

        detailsGeneration &+= 1
        let targetVideoGeneration = videoGeneration
        let previousDetailsRead = detailsRead
        detailsRead = nil
        detailsReadActive = false
        previousDetailsRead?.cancel()

        let (didLoad, targetDetailsGeneration) = await performLoadDetails(using: client)
        guard didLoad, canRead,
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
        commentsReadGeneration &+= 1
        let previousCommentsRead = commentsRead
        commentsRead = nil
        commentsReadActive = false
        previousCommentsRead?.cancel()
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
        guard canRead, let token = commentsContinuation else { return }
        if let read = commentsRead, read.join() { return await read.value() }
        commentsError = nil
        commentsReadGeneration &+= 1
        let targetGeneration = commentsGeneration
        let targetReadGeneration = commentsReadGeneration
        let read = WatchRead<Void>(onDeactivated: { [weak self] finishedRead, cancelled in
            self?.notifyCommentsReadDeactivated(finishedRead, cancelled: cancelled)
        }) { [weak self] _ in
            guard let self else { return }
            await self.fetchComments(
                from: token,
                generation: targetGeneration,
                readGeneration: targetReadGeneration,
                using: client
            )
        }
        commentsRead = read
        commentsReadActive = read.isActive
        await read.value()
    }

    private func fetchComments(
        from token: String,
        generation: UInt64,
        readGeneration: UInt64,
        using client: any InnerTubeService
    ) async {
        guard generation == commentsGeneration,
              readGeneration == commentsReadGeneration,
              canRead else { return }
        let replacing = !hasTriggeredCommentsLoad

        let cursor = CommentCursor(next: token, seen: loadedCommentTokens)
        guard let batch = await fetchCommentBatch(
            cursor,
            existing: replacing ? [] : comments,
            generation: generation,
            readGeneration: readGeneration,
            using: client
        ),
              generation == commentsGeneration,
              readGeneration == commentsReadGeneration,
              canRead else { return }
        // Publish a new cursor only once. The view task is keyed by this token.
        loadedCommentTokens = batch.cursor.seen
        commentsContinuation = batch.cursor.next
        commentsError = batch.cursor.error
        guard commentsError == nil else { return }
        if replacing {
            // Replies may have started on retained rows after a failed reload.
            // IDs can be reused by the replacement page with different cursors.
            replyGeneration &+= 1
            loadingRepliesFor.removeAll()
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
        readGeneration: UInt64? = nil,
        replies: UInt64? = nil,
        using client: any InnerTubeService
    ) async -> (items: [CommentItem], cursor: CommentCursor)? {
        func isCurrent() -> Bool {
            canRead
                && generation == commentsGeneration
                && (readGeneration == nil || readGeneration == commentsReadGeneration)
                && (replies == nil || replies == replyGeneration)
        }
        var cursor = initial
        cursor.error = nil
        var ids = Set(existing.map(\.id))
        for _ in 0..<5 {
            guard let token = cursor.next else { break }
            guard isCurrent() else { return nil }
            do {
                let page = try await client.fetchComments(continuation: token)
                guard isCurrent() else { return nil }
                cursor.seen.insert(token)
                cursor.next = page.continuation.flatMap {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || cursor.seen.contains($0) ? nil : $0
                }
                let items = page.items.filter { ids.insert($0.id).inserted }
                if !items.isEmpty { return (items, cursor) }
            } catch {
                guard isCurrent() else { return nil }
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
        let replies = replyGeneration
        defer {
            if commentsGeneration == generation, replyGeneration == replies { loadingRepliesFor.remove(id) }
        }
        guard let batch = await fetchCommentBatch(cursor, existing: expandedReplies[id] ?? [],
                                                  generation: generation, replies: replies, using: client),
              commentsGeneration == generation, replyGeneration == replies, canRead else { return }
        replyCursors[id] = batch.cursor
        expandedReplies[id, default: []].append(contentsOf: batch.items)
    }

    public func toggleLike(using client: any InnerTubeService) async {
        guard isSessionActive?() ?? true else { return }
        let membership = library.likes
        let edit = membership.beginEdit(activeVideoId, value: !isLiked)
        actionNotice = nil
        pendingLike = edit
        defer { if pendingLike == edit { pendingLike = nil } }
        do {
            try await client.setLikeStatus(
                videoId: edit.id, liked: edit.value, expectedSessionNamespace: expectedSessionNamespace
            )
            guard isSessionActive?() ?? true else { return }
            // A retargeted tab still confirms the operation for its original ID.
            membership.confirm(edit)
        } catch {
            if error is CancellationError { return }
            guard pendingLike == edit, !membership.supersedes(edit), isSessionActive?() ?? true else { return }
            actionNotice = .failure((error as? LocalizedError)?.errorDescription ?? "Войдите в аккаунт, чтобы оценить видео")
        }
    }

    public func toggleWatchLater(using client: any InnerTubeService) async {
        guard pendingSave == nil, isSessionActive?() ?? true else { return }
        let membership = library.watchLater
        let intent = beginWatchLaterMutation?(activeVideoId)
        guard intent != 0 else {
            actionNotice = .failure("Войдите в аккаунт для сохранения")
            return
        }
        let edit = membership.beginEdit(activeVideoId, value: !isSavedToWatchLater, intent: intent)
        actionNotice = nil
        pendingSave = edit
        defer { if pendingSave == edit { pendingSave = nil } }
        do {
            try await client.editWatchLater(
                videoId: edit.id, add: edit.value, expectedSessionNamespace: expectedSessionNamespace
            )
            guard isSessionActive?() ?? true, !membership.supersedes(edit) else { return }
            if let intent, let onWatchLaterMutationConfirmed {
                guard onWatchLaterMutationConfirmed(edit.id, edit.value, intent) else { return }
            } else {
                onWatchLaterChanged?(edit.id, edit.value)
            }
            guard membership.confirm(edit), pendingSave == edit else { return }
            actionNotice = .watchLaterConfirmation(version: membership.currentVersion(for: edit.id))
        } catch {
            if error is CancellationError { return }
            guard pendingSave == edit, isSessionActive?() ?? true, !membership.supersedes(edit),
                  isWatchLaterIntentObsolete?(edit.id, edit.intent) != true,
                  membership.value(for: edit.id) != edit.value else { return }
            actionNotice = .failure((error as? LocalizedError)?.errorDescription ?? "Войдите в аккаунт для сохранения")
        }
    }

    public func toggleSubscribe(using client: any InnerTubeService) async {
        guard isSessionActive?() ?? true, let channelId = activeChannelId else { return }
        let membership = library.subscriptions
        let intent = beginSubscriptionMutation?(channelId)
        guard intent != 0 else { return }
        let edit = membership.beginEdit(channelId, value: !isSubscribed, intent: intent)
        // The tab can close or advance to a different channel during the write.
        let channel = edit.value ? activeChannelSummary : nil
        actionNotice = nil
        pendingSubscription = edit
        defer { if pendingSubscription == edit { pendingSubscription = nil } }
        do {
            try await client.setSubscription(
                channelId: edit.id, subscribe: edit.value, expectedSessionNamespace: expectedSessionNamespace
            )
            guard isSessionActive?() ?? true, !membership.supersedes(edit) else { return }
            if let onSubscriptionMutationConfirmed {
                guard onSubscriptionMutationConfirmed(edit.id, edit.value, intent ?? 0) else { return }
            } else {
                onSubscriptionChanged?(edit.id, edit.value)
            }
            membership.confirm(edit, channel: channel)
        } catch {
            if error is CancellationError { return }
            guard pendingSubscription == edit, activeChannelId == edit.id,
                  isSessionActive?() ?? true, !membership.supersedes(edit) else { return }
            actionNotice = .failure((error as? LocalizedError)?.errorDescription ?? "Войдите в аккаунт, чтобы подписаться")
        }
    }
}
