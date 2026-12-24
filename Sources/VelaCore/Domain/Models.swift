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

    private enum CodingKeys: String, CodingKey {
        case videoId, title, viewsText, publishedText, descriptionText, channelName, channelId
        case channelAvatarURL, subscriberCountText, likeCountText, isSavedToWatchLater
        case chapters, commentsCountText, commentsContinuation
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
        commentsContinuation: String? = nil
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
