import Foundation

public struct VideoItem: Sendable, Identifiable, Hashable, Codable {
    public let id: String
    public let title: String
    public let channelName: String
    public let channelId: String?
    public let channelAvatarURL: URL?
    public let thumbnailURL: URL?
    public let durationText: String?
    public let viewsText: String?
    public let publishedText: String?
    public let watchedProgress: Double?
    public let isLive: Bool

    public init(
        id: String,
        title: String,
        channelName: String,
        channelId: String? = nil,
        channelAvatarURL: URL? = nil,
        thumbnailURL: URL? = nil,
        durationText: String? = nil,
        viewsText: String? = nil,
        publishedText: String? = nil,
        watchedProgress: Double? = nil,
        isLive: Bool = false
    ) {
        self.id = id
        self.title = title
        self.channelName = channelName
        self.channelId = channelId
        self.channelAvatarURL = channelAvatarURL
        self.thumbnailURL = thumbnailURL
        self.durationText = durationText
        self.viewsText = viewsText
        self.publishedText = publishedText
        self.watchedProgress = watchedProgress
        self.isLive = isLive
    }

    public var watchURL: URL {
        URL(string: "https://www.youtube.com/watch?v=\(id)")!
    }

    public var metadataLine: String {
        [viewsText, publishedText]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " • ")
    }
}

public struct ChannelSummary: Sendable, Identifiable, Hashable, Codable {
    public let id: String
    public let title: String
    public let avatarURL: URL?
    public let isLive: Bool
    public let hasNewContent: Bool

    public init(
        id: String,
        title: String,
        avatarURL: URL? = nil,
        isLive: Bool = false,
        hasNewContent: Bool = false
    ) {
        self.id = id
        self.title = title
        self.avatarURL = avatarURL
        self.isLive = isLive
        self.hasNewContent = hasNewContent
    }
}

/// A partial list can explicitly revoke a subscription. An omitted channel
/// has unknown status and must not be interpreted as an unsubscribe.
public struct SubscriptionPage: Sendable, Equatable {
    public let channels: [ChannelSummary]
    public let unsubscribedIDs: Set<String>

    public init(channels: [ChannelSummary], unsubscribedIDs: Set<String> = []) {
        self.channels = channels.filter { !unsubscribedIDs.contains($0.id) }
        self.unsubscribedIDs = unsubscribedIDs
    }
}

public struct PlaylistSummary: Sendable, Identifiable, Hashable, Codable {
    public let id: String
    public let title: String
    public let videoCountText: String?
    public let thumbnailURL: URL?

    public init(
        id: String,
        title: String,
        videoCountText: String? = nil,
        thumbnailURL: URL? = nil
    ) {
        self.id = id
        self.title = title
        self.videoCountText = videoCountText
        self.thumbnailURL = thumbnailURL
    }

    public func withThumbnailURL(_ url: URL?) -> PlaylistSummary {
        PlaylistSummary(id: id, title: title, videoCountText: videoCountText, thumbnailURL: url)
    }
}

public struct AccountInfo: Sendable, Equatable, Codable {
    public let displayName: String?
    public let handle: String?
    public let avatarURL: URL?
    public let isPremium: Bool

    public init(
        displayName: String? = nil,
        handle: String? = nil,
        avatarURL: URL? = nil,
        isPremium: Bool = false
    ) {
        self.displayName = displayName
        self.handle = handle
        self.avatarURL = avatarURL
        self.isPremium = isPremium
    }
}

public struct FeedPage: Sendable, Equatable, Codable {
    public let items: [VideoItem]
    public let continuation: String?

    public init(items: [VideoItem], continuation: String? = nil) {
        self.items = items
        self.continuation = continuation
    }
}

public struct VideoChapter: Sendable, Identifiable, Hashable, Codable {
    public let id: String
    public let title: String
    public let startSeconds: TimeInterval
    public let timeText: String
    public let thumbnailURL: URL?

    public init(
        id: String,
        title: String,
        startSeconds: TimeInterval,
        timeText: String,
        thumbnailURL: URL? = nil
    ) {
        self.id = id
        self.title = title
        self.startSeconds = startSeconds
        self.timeText = timeText
        self.thumbnailURL = thumbnailURL
    }
}

public struct WatchDetails: Sendable, Equatable, Codable {
    public let videoId: String
    public let title: String
    public let viewsText: String?
    public let publishedText: String?
    public let descriptionText: String
    public let channelName: String
    public let channelId: String?
    public let channelAvatarURL: URL?
    public let subscriberCountText: String?
    public let subscriptionStatus: Bool?
    public var isSubscribed: Bool { subscriptionStatus == true }
    public let likeCountText: String?
    public let likeStatus: Bool?
    public var isLiked: Bool { likeStatus == true }
    public let isSavedToWatchLater: Bool?
    public let chapters: [VideoChapter]
    public let commentsCountText: String?
    public let commentsContinuation: String?
    /// nil for older decoded values or callers that did not supply field provenance.
    public let descriptionWasPresent: Bool?
    public let commentsAvailabilityKnown: Bool?
    public var hasKnownCommentsAvailability: Bool {
        commentsAvailabilityKnown ?? (commentsContinuation != nil
            || commentsCountText?.trimmingCharacters(in: .whitespacesAndNewlines) == "0")
    }

    private enum CodingKeys: String, CodingKey {
        case videoId, title, viewsText, publishedText, descriptionText, channelName, channelId
        case channelAvatarURL, subscriberCountText, likeCountText, isSavedToWatchLater
        case chapters, commentsCountText, commentsContinuation, descriptionWasPresent, commentsAvailabilityKnown
        case subscriptionStatus = "isSubscribed"
        case likeStatus = "isLiked"
    }

    public init(
        videoId: String,
        title: String,
        viewsText: String? = nil,
        publishedText: String? = nil,
        descriptionText: String = "",
        channelName: String,
        channelId: String? = nil,
        channelAvatarURL: URL? = nil,
        subscriberCountText: String? = nil,
        isSubscribed: Bool? = nil,
        likeCountText: String? = nil,
        isLiked: Bool? = nil,
        isSavedToWatchLater: Bool? = nil,
        chapters: [VideoChapter] = [],
        commentsCountText: String? = nil,
        commentsContinuation: String? = nil,
        descriptionWasPresent: Bool? = nil,
        commentsAvailabilityKnown: Bool? = nil
    ) {
        self.videoId = videoId
        self.title = title
        self.viewsText = viewsText
        self.publishedText = publishedText
        self.descriptionText = descriptionText
        self.channelName = channelName
        self.channelId = channelId
        self.channelAvatarURL = channelAvatarURL
        self.subscriberCountText = subscriberCountText
        self.subscriptionStatus = isSubscribed
        self.likeCountText = likeCountText
        self.likeStatus = isLiked
        self.isSavedToWatchLater = isSavedToWatchLater
        self.chapters = chapters
        self.commentsCountText = commentsCountText
        self.commentsContinuation = commentsContinuation
        self.descriptionWasPresent = descriptionWasPresent
        self.commentsAvailabilityKnown = commentsAvailabilityKnown
    }

    /// Merge presentation fields only; never turn historical action status into a fresh server confirmation.
    public func preservingOmittedPresentation(from previous: WatchDetails?) -> WatchDetails {
        guard let previous, previous.videoId == videoId else { return self }
        let descriptionKnown = descriptionWasPresent ?? !descriptionText.isEmpty
        let commentsKnown = hasKnownCommentsAvailability
        return WatchDetails(
            videoId: videoId,
            title: title.isEmpty ? previous.title : title,
            viewsText: viewsText ?? previous.viewsText,
            publishedText: publishedText ?? previous.publishedText,
            descriptionText: descriptionKnown ? descriptionText : previous.descriptionText,
            channelName: channelName.isEmpty ? previous.channelName : channelName,
            channelId: channelId ?? previous.channelId,
            channelAvatarURL: channelAvatarURL ?? previous.channelAvatarURL,
            subscriberCountText: subscriberCountText ?? previous.subscriberCountText,
            isSubscribed: subscriptionStatus,
            likeCountText: likeCountText ?? previous.likeCountText,
            isLiked: likeStatus,
            isSavedToWatchLater: isSavedToWatchLater,
            chapters: descriptionKnown || !chapters.isEmpty ? chapters : previous.chapters,
            commentsCountText: commentsKnown ? commentsCountText : previous.commentsCountText,
            commentsContinuation: commentsKnown ? commentsContinuation : previous.commentsContinuation,
            descriptionWasPresent: descriptionWasPresent,
            commentsAvailabilityKnown: commentsAvailabilityKnown
        )
    }
}

public struct CommentItem: Sendable, Identifiable, Hashable, Codable {
    public let id: String
    public let authorName: String
    public let authorAvatarURL: URL?
    public let authorIsCreator: Bool
    public let publishedText: String
    public let contentText: String
    public let likeCountText: String?
    public let replyCountText: String?
    public let repliesContinuation: String?

    public init(
        id: String,
        authorName: String,
        authorAvatarURL: URL? = nil,
        authorIsCreator: Bool = false,
        publishedText: String,
        contentText: String,
        likeCountText: String? = nil,
        replyCountText: String? = nil,
        repliesContinuation: String? = nil
    ) {
        self.id = id
        self.authorName = authorName
        self.authorAvatarURL = authorAvatarURL
        self.authorIsCreator = authorIsCreator
        self.publishedText = publishedText
        self.contentText = contentText
        self.likeCountText = likeCountText
        self.replyCountText = replyCountText
        self.repliesContinuation = repliesContinuation
    }
}

public struct CommentsPage: Sendable, Equatable, Codable {
    public let items: [CommentItem]
    public let continuation: String?

    public init(items: [CommentItem], continuation: String? = nil) {
        self.items = items
        self.continuation = continuation
    }
}

public enum FeedSource: Hashable, Sendable {
    case home
    case subscriptions
    case channel(ChannelSummary)
    case history
    case liked
    case watchLater
    case playlist(PlaylistSummary)
    case search(String)
}
