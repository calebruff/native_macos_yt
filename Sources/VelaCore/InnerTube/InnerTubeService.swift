import Foundation

public protocol InnerTubeService: Sendable {
    func updateCredentials(_ newCredentials: AuthCredentials) async
    func bootstrapClientContext() async
    func bootstrapClientContextIfStale(maxAge: TimeInterval) async
    func resetNetworkSession() async
    func fetchHome(continuation: String?) async throws -> FeedPage
    func fetchSubscriptionsFeed(continuation: String?) async throws -> FeedPage
    func fetchSubscribedChannels() async throws -> [ChannelSummary]
    func fetchSubscriptionPage() async throws -> SubscriptionPage
    func fetchChannelVideos(channelId: String, continuation: String?) async throws -> FeedPage
    func fetchHistory(continuation: String?) async throws -> FeedPage
    func fetchPlaylist(playlistId: String, continuation: String?) async throws -> FeedPage
    func fetchUserPlaylists() async throws -> [PlaylistSummary]
    func fetchPlaylistLatestThumbnail(playlistId: String) async throws -> URL?
    func fetchAccountInfo() async throws -> AccountInfo
    func searchVideos(query: String, continuation: String?) async throws -> FeedPage
    func fetchWatchDetails(videoId: String) async throws -> WatchDetails
    func fetchComments(continuation: String) async throws -> CommentsPage
    func setLikeStatus(videoId: String, liked: Bool) async throws
    func setLikeStatus(videoId: String, liked: Bool, expectedSessionNamespace: String?) async throws
    func editWatchLater(videoId: String, add: Bool) async throws
    func editWatchLater(videoId: String, add: Bool, expectedSessionNamespace: String?) async throws
    func setSubscription(channelId: String, subscribe: Bool) async throws
    func setSubscription(channelId: String, subscribe: Bool, expectedSessionNamespace: String?) async throws
}

public extension InnerTubeService {
    func fetchSubscriptionPage() async throws -> SubscriptionPage {
        SubscriptionPage(channels: try await fetchSubscribedChannels())
    }

    func bootstrapClientContextIfStale(maxAge: TimeInterval = 1800) async {
        await bootstrapClientContext()
    }

    func resetNetworkSession() async {}

    func fetchHome() async throws -> FeedPage {
        try await fetchHome(continuation: nil)
    }

    func fetchSubscriptionsFeed() async throws -> FeedPage {
        try await fetchSubscriptionsFeed(continuation: nil)
    }

    func fetchChannelVideos(channelId: String) async throws -> FeedPage {
        try await fetchChannelVideos(channelId: channelId, continuation: nil)
    }

    func fetchHistory() async throws -> FeedPage {
        try await fetchHistory(continuation: nil)
    }

    func fetchPlaylist(playlistId: String) async throws -> FeedPage {
        try await fetchPlaylist(playlistId: playlistId, continuation: nil)
    }

    func searchVideos(query: String) async throws -> FeedPage {
        try await searchVideos(query: query, continuation: nil)
    }

    func setLikeStatus(videoId: String, liked: Bool, expectedSessionNamespace: String?) async throws {
        try await setLikeStatus(videoId: videoId, liked: liked)
    }

    func editWatchLater(videoId: String, add: Bool, expectedSessionNamespace: String?) async throws {
        try await editWatchLater(videoId: videoId, add: add)
    }

    func setSubscription(channelId: String, subscribe: Bool, expectedSessionNamespace: String?) async throws {
        try await setSubscription(channelId: channelId, subscribe: subscribe)
    }
}
