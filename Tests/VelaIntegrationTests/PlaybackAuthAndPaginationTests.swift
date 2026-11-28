import Foundation
import Testing
@testable import VelaCore
@testable import VelaPlayback
@testable import VelaState

@Suite("Playback, Auth Cookies, Watch Sync & Pagination")
@MainActor
struct PlaybackAuthAndPaginationTests {
    private static func makeCaches() throws -> (root: URL, snapshots: SnapshotCache, thumbs: ThumbnailPipeline) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-harden-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let snapshots = SnapshotCache(directory: root.appendingPathComponent("snapshots", isDirectory: true))
        let thumbs = ThumbnailPipeline(
            diskDirectory: root.appendingPathComponent("thumbs", isDirectory: true),
            maxDiskBytes: 2 * 1024 * 1024
        )
        return (root, snapshots, thumbs)
    }

    @Test("WebKit bridge validates origin and frame, and link opener restricts external URL schemes")
    func bridgeOriginAndExternalURLPolicies() {
        #expect(YouTubeEmbedPlayerEngine.isAllowedBridgeOrigin(protocol: "https", host: "www.youtube.com", isMainFrame: true) == true)
        #expect(YouTubeEmbedPlayerEngine.isAllowedBridgeOrigin(protocol: "https", host: "m.youtube.com", isMainFrame: true) == true)
        #expect(YouTubeEmbedPlayerEngine.isAllowedBridgeOrigin(protocol: "https", host: "www.youtube-nocookie.com", isMainFrame: true) == true)

        // Subframes, non-HTTPS, and lookalike domains must be rejected.
        #expect(YouTubeEmbedPlayerEngine.isAllowedBridgeOrigin(protocol: "https", host: "www.youtube.com", isMainFrame: false) == false)
        #expect(YouTubeEmbedPlayerEngine.isAllowedBridgeOrigin(protocol: "http", host: "www.youtube.com", isMainFrame: true) == false)
        #expect(YouTubeEmbedPlayerEngine.isAllowedBridgeOrigin(protocol: "https", host: "evil-youtube.com", isMainFrame: true) == false)
        #expect(YouTubeEmbedPlayerEngine.isAllowedBridgeOrigin(protocol: "https", host: "youtube.com.attacker.test", isMainFrame: true) == false)

        // External navigation allows only http/https with valid host.
        #expect(YouTubeEmbedPlayerEngine.isAllowedExternalURL(URL(string: "https://example.com/path")!) == true)
        #expect(YouTubeEmbedPlayerEngine.isAllowedExternalURL(URL(string: "http://example.com")!) == true)
        #expect(YouTubeEmbedPlayerEngine.isAllowedExternalURL(URL(string: "file:///etc/passwd")!) == false)
        #expect(YouTubeEmbedPlayerEngine.isAllowedExternalURL(URL(string: "javascript:alert(1)")!) == false)
        #expect(YouTubeEmbedPlayerEngine.isAllowedExternalURL(URL(string: "tel:+123456")!) == false)

        // Main-frame navigations require about:blank or https with host.
        #expect(YouTubeEmbedPlayerEngine.isAllowedMainFrameNavigationURL(URL(string: "about:blank")!) == true)
        #expect(YouTubeEmbedPlayerEngine.isAllowedMainFrameNavigationURL(URL(string: "https://www.youtube.com/watch?v=123")!) == true)
        #expect(YouTubeEmbedPlayerEngine.isAllowedMainFrameNavigationURL(URL(string: "http://www.youtube.com/watch?v=123")!) == false)
        #expect(YouTubeEmbedPlayerEngine.isAllowedMainFrameNavigationURL(URL(string: "file:///tmp/test.html")!) == false)
    }

    @Test("Embed player updates currentVideoId and metadata when autoplay navigates in-page")
    func embedPlayerHandlesAutoplayVideoChange() {
        let engine = YouTubeEmbedPlayerEngine()
        engine.load(videoId: "vid-1", title: "Initial Title", channelName: "Initial Channel", startSeconds: 15)
        #expect(engine.currentVideoId == "vid-1")
        #expect(engine.currentTime == 15)

        engine.handlePlayerEvent(
            type: "videoChanged",
            videoId: "vid-2",
            title: "Autoplayed Title",
            channelName: "Next Channel",
            duration: 240,
            time: 0,
            stateCode: nil,
            errorCode: nil,
            muted: nil,
            rate: nil
        )
        #expect(engine.currentVideoId == "vid-2")
        #expect(engine.currentTime == 0)
        #expect(engine.duration == 240)

        engine.stop()
        #expect(engine.currentVideoId == nil)

        // Buffered message arriving after stop must not resurrect playback state.
        engine.handlePlayerEvent(
            type: "videoChanged",
            videoId: "vid-3",
            title: "Ghost Video",
            channelName: "Ghost",
            duration: 100,
            time: 5,
            stateCode: 1,
            errorCode: nil,
            muted: nil,
            rate: nil
        )
        #expect(engine.currentVideoId == nil)
        #expect(engine.state == .idle)
    }

    @Test("WatchStore retargets details, Watch Later, like, and subscribe actions after autoplay transition")
    func watchStoreSyncsActiveVideoOnAutoplay() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        await service.setWatchDetailsHandler { videoId in
            if videoId == "vid-1" {
                return WatchDetails(
                    videoId: "vid-1",
                    title: "First Video",
                    channelName: "Channel One",
                    channelId: "ch-1",
                    isSubscribed: false,
                    isLiked: true,
                    isSavedToWatchLater: true
                )
            }
            return WatchDetails(
                videoId: videoId,
                title: "Second Autoplayed Video",
                channelName: "Channel Two",
                channelId: "ch-2",
                isSubscribed: false,
                isLiked: false,
                isSavedToWatchLater: false
            )
        }

        let auth = MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let appState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        let initialVideo = VideoItem(id: "vid-1", title: "First Video", channelName: "Channel One", channelId: "ch-1")
        let watchStore = WatchStore(
            video: initialVideo,
            initialSavedToWatchLater: appState.isVideoInWatchLater(initialVideo.id),
            watchLaterLookup: { appState.isVideoInWatchLater($0) },
            onWatchLaterChanged: { appState.updateWatchLaterStatus(videoId: $0, saved: $1) }
        )

        await watchStore.loadDetails(using: service)
        #expect(watchStore.activeVideoId == "vid-1")
        #expect(watchStore.isLiked == true)
        #expect(watchStore.isSavedToWatchLater == true)

        await watchStore.syncToVideo(videoId: "vid-2", using: service)
        #expect(watchStore.activeVideoId == "vid-2")
        #expect(watchStore.activeVideoTitle == "Second Autoplayed Video")
        #expect(watchStore.activeChannelName == "Channel Two")
        #expect(watchStore.currentWatchURL.absoluteString == "https://www.youtube.com/watch?v=vid-2")
        #expect(watchStore.isLiked == false)
        #expect(watchStore.isSavedToWatchLater == false)

        await watchStore.toggleLike(using: service)
        await watchStore.toggleWatchLater(using: service)
        await watchStore.toggleSubscribe(using: service)

        let likes = await service.likedActions
        let watchLater = await service.watchLaterActions
        let subs = await service.subscriptionActions

        #expect(likes.count == 1 && likes[0].videoId == "vid-2" && likes[0].liked == true)
        #expect(watchLater.count == 1 && watchLater[0].videoId == "vid-2" && watchLater[0].add == true)
        #expect(subs.count == 1 && subs[0].channelId == "ch-2" && subs[0].subscribe == true)
        #expect(appState.isVideoInWatchLater("vid-2") == true)
        #expect(appState.isVideoInWatchLater("vid-1") == false)
    }

    @Test("Cookie extraction preserves domain, host-only, path boundary, security, and specificity")
    func cookieExtractionDomainAndPathMatching() throws {
        let now = Date()
        let cookies: [HTTPCookie] = try [
            #require(HTTPCookie(properties: [
                .domain: ".youtube.com", .path: "/", .name: "SAPISID", .value: "root_sapi", .secure: "TRUE"
            ])),
            #require(HTTPCookie(properties: [
                .domain: "www.youtube.com", .path: "/youtubei", .name: "SAPISID", .value: "specific_sapi", .secure: "TRUE"
            ])),
            #require(HTTPCookie(properties: [
                .domain: "youtube.com", .path: "/", .name: "APEX_ONLY", .value: "no_sub", .secure: "TRUE"
            ])),
            #require(HTTPCookie(properties: [
                .domain: "music.youtube.com", .path: "/", .name: "MUSIC_ONLY", .value: "wrong_sub", .secure: "TRUE"
            ])),
            #require(HTTPCookie(properties: [
                .domain: ".youtube.com", .path: "/youtube", .name: "PREFIX_MISMATCH", .value: "bad", .secure: "TRUE"
            ])),
            #require(HTTPCookie(properties: [
                .domain: ".youtube.com", .path: "/", .name: "EXPIRED_SAPI", .value: "stale", .expires: now.addingTimeInterval(-30)
            ]))
        ]

        let browseURL = URL(string: "https://www.youtube.com/youtubei/v1/browse")!
        let swURL = URL(string: "https://www.youtube.com/sw.js_data")!
        let insecureURL = URL(string: "http://www.youtube.com/youtubei/v1/browse")!

        let extracted = AuthSessionManager.extractCredentials(from: cookies, for: browseURL, now: now)
        #expect(extracted.sapisid == "specific_sapi")
        #expect(extracted.cookieHeader(for: browseURL, now: now).contains("SAPISID=specific_sapi"))
        #expect(!extracted.cookieHeader(for: browseURL, now: now).contains("APEX_ONLY"))
        #expect(!extracted.cookieHeader(for: browseURL, now: now).contains("MUSIC_ONLY"))
        #expect(!extracted.cookieHeader(for: browseURL, now: now).contains("PREFIX_MISMATCH"))
        #expect(!extracted.cookieHeader(for: browseURL, now: now).contains("EXPIRED_SAPI"))

        // On /sw.js_data, path-scoped /youtubei SAPISID must not leak; root SAPISID is sent instead.
        let swHeader = extracted.cookieHeader(for: swURL, now: now)
        #expect(swHeader == "SAPISID=root_sapi")
        #expect(extracted.cookieHeader(for: insecureURL, now: now).isEmpty)
    }

    @Test("AppState seeds Watch Later state from WL playlist even when WatchDetails lacks WL toggle state")
    func watchLaterSeededFromAccountWL() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        await service.setPlaylistFeedHandler { playlistId, _ in
            if playlistId == "WL" {
                return FeedPage(items: [
                    VideoItem(id: "wl-saved-vid", title: "Saved Later", channelName: "Chan")
                ])
            }
            return FeedPage(items: [])
        }
        await service.setWatchDetailsHandler { videoId in
            WatchDetails(videoId: videoId, title: "Details Title", channelName: "Chan", isSavedToWatchLater: nil)
        }

        let auth = MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let appState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        await appState.loadSidebarMetadata()
        #expect(appState.isVideoInWatchLater("wl-saved-vid") == true)
        #expect(appState.isVideoInWatchLater("other-vid") == false)

        let video = VideoItem(id: "wl-saved-vid", title: "Saved Later", channelName: "Chan")
        let watchStore = WatchStore(
            video: video,
            initialSavedToWatchLater: appState.isVideoInWatchLater(video.id),
            watchLaterLookup: { appState.isVideoInWatchLater($0) },
            onWatchLaterChanged: { appState.updateWatchLaterStatus(videoId: $0, saved: $1) }
        )

        #expect(watchStore.isSavedToWatchLater == true)
        await watchStore.loadDetails(using: service)
        #expect(watchStore.isSavedToWatchLater == true)

        await watchStore.toggleWatchLater(using: service)
        #expect(watchStore.isSavedToWatchLater == false)
        #expect(appState.isVideoInWatchLater("wl-saved-vid") == false)
    }

    @Test("Playlist refresh error preserves previously cached user playlists")
    func playlistRefreshErrorPreservesCachedPlaylists() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        let cachedPlaylists = [
            PlaylistSummary(id: "PL-1", title: "Keep One"),
            PlaylistSummary(id: "PL-2", title: "Keep Two")
        ]
        await service.setPlaylistsHandler { cachedPlaylists }

        let auth = MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let appState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        await appState.loadSidebarMetadata()
        #expect(appState.userPlaylists.map(\.id) == ["PL-1", "PL-2"])

        await service.setPlaylistsHandler { throw InnerTubeError.httpError(503) }
        await appState.refreshPlaylists()

        #expect(appState.userPlaylists.map(\.id) == ["PL-1", "PL-2"])
        let persisted = await snapshots.load(
            [PlaylistSummary].self,
            key: "user_playlists",
            namespace: auth.credentials.cacheNamespace
        )
        #expect(persisted?.map(\.id) == ["PL-1", "PL-2"])
    }

    @Test("FeedStore chains continuations across empty filtered pages within configured cap")
    func feedStoreAutoChainsEmptyFilteredPages() async throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        defer { try? FileManager.default.removeItem(at: root) }

        let service = MockInnerTubeService()
        await service.setHomeHandler { continuation in
            switch continuation {
            case nil:
                // Only blocked/filtered Short-marked items on page 1
                return FeedPage(
                    items: [VideoItem(id: "short-1", title: "Short 1", channelName: "Chan", durationText: "SHORTS")],
                    continuation: "tok-2"
                )
            case "tok-2":
                return FeedPage(
                    items: [VideoItem(id: "short-2", title: "Short 2", channelName: "Chan", durationText: "SHORTS")],
                    continuation: "tok-3"
                )
            case "tok-3":
                return FeedPage(
                    items: [VideoItem(id: "real-3", title: "Full Video 3", channelName: "Chan", durationText: "12:00")],
                    continuation: "tok-4"
                )
            case "tok-4":
                return FeedPage(
                    items: [VideoItem(id: "short-4", title: "Short 4", channelName: "Chan", durationText: "SHORTS")],
                    continuation: "tok-5"
                )
            case "tok-5":
                return FeedPage(
                    items: [VideoItem(id: "real-5", title: "Full Video 5", channelName: "Chan", durationText: "08:30")],
                    continuation: nil
                )
            default:
                return FeedPage(items: [])
            }
        }

        let store = FeedStore(
            source: .home,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs,
            maxConsecutiveEmptyFilteredPages: 4
        )
        await store.refresh(using: service)

        #expect(store.items.map(\.id) == ["real-3"])
        #expect(store.continuation == "tok-4")
        #expect(await service.fetchedHomeCount == 3)

        // Trigger loadMore via the only visible card; page 4 is filtered out so page 5 is chained automatically.
        await store.loadMoreIfNeeded(currentItem: store.items[0], using: service)
        #expect(store.items.map(\.id) == ["real-3", "real-5"])
        #expect(store.continuation == nil)
        #expect(await service.fetchedHomeCount == 5)

        // Verify infinite empty continuation chain stops cleanly at the configured cap.
        let cappedService = MockInnerTubeService()
        await cappedService.setHomeHandler { continuation in
            let nextNumber = (continuation.flatMap { Int($0.replacingOccurrences(of: "c-", with: "")) } ?? 0) + 1
            return FeedPage(
                items: [VideoItem(id: "s-\(nextNumber)", title: "Short", channelName: "C", durationText: "SHORTS")],
                continuation: "c-\(nextNumber)"
            )
        }
        let cappedStore = FeedStore(
            source: .home,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs,
            maxConsecutiveEmptyFilteredPages: 2
        )
        await cappedStore.refresh(using: cappedService)

        #expect(cappedStore.items.isEmpty)
        #expect(cappedStore.continuation == "c-3")
        #expect(await cappedService.fetchedHomeCount == 3)
    }
}
