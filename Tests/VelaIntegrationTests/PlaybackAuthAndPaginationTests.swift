import AppKit
import Foundation
import JavaScriptCore
import Testing
import WebKit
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

    private func makePlayerBridgeJSContext(
        initialTime: Double,
        initiallyPaused: Bool,
        initialPlayerState: Int,
        autoUnpauseOnPlay: Bool
    ) throws -> JSContext {
        let ctx = try #require(JSContext())
        ctx.exceptionHandler = { _, exception in
            Issue.record("Unexpected JS exception in playerBridgeUserScript test: \(String(describing: exception))")
        }
        ctx.evaluateScript("""
        var window = this;
        var postedMessages = [];
        var timers = [];
        var nextTimerId = 1;
        var nowMs = 1000;
        Date.now = function() { return nowMs; };
        function setTimeout(fn, delay) {
          var id = nextTimerId++;
          timers.push({ id: id, fn: fn, runAt: nowMs + (delay || 0), interval: null });
          return id;
        }
        function clearTimeout(id) {
          timers = timers.filter(function(t) { return t.id !== id; });
        }
        function setInterval(fn, delay) {
          var id = nextTimerId++;
          timers.push({ id: id, fn: fn, runAt: nowMs + (delay || 0), interval: delay || 0 });
          return id;
        }
        function clearInterval(id) {
          timers = timers.filter(function(t) { return t.id !== id; });
        }
        function advanceTime(ms) {
          var target = nowMs + ms;
          while (true) {
            timers.sort(function(a, b) { return a.runAt - b.runAt; });
            var next = null;
            for (var i = 0; i < timers.length; i++) {
              if (timers[i].runAt <= target) {
                next = timers[i];
                break;
              }
            }
            if (!next) break;
            nowMs = next.runAt;
            if (next.interval !== null) {
              next.runAt = nowMs + next.interval;
            } else {
              timers = timers.filter(function(t) { return t.id !== next.id; });
            }
            next.fn();
          }
          nowMs = target;
        }

        function Event(type) { this.type = type; }
        function URLSearchParams(search) {
          this.get = function(k) { return k === 'v' ? 'vid-test' : null; };
        }
        function MutationObserver(cb) {
          this.observe = function() {};
        }

        window.location = { protocol: 'https:', hostname: 'www.youtube.com', pathname: '/watch', search: '?v=vid-test' };
        window.dispatchEvent = function() {};
        window.addEventListener = function() {};
        window.webkit = {
          messageHandlers: {
            velaPlayer: {
              postMessage: function(msg) { postedMessages.push(msg); }
            }
          }
        };

        function makeEventTarget() {
          var map = {};
          return {
            addEventListener: function(name, fn) {
              if (!map[name]) map[name] = [];
              map[name].push(fn);
            },
            dispatchEvent: function(evt) {
              var list = map[evt.type] || [];
              for (var i = 0; i < list.length; i++) {
                list[i](evt);
              }
            }
          };
        }

        var docTarget = makeEventTarget();
        var videoTarget = makeEventTarget();

        var videoEl = {
          dataset: {},
          paused: \(initiallyPaused ? "true" : "false"),
          ended: false,
          seeking: false,
          readyState: 2,
          currentTime: \(initialTime),
          duration: 300,
          playbackRate: 1,
          muted: false,
          playCount: 0,
          pauseCount: 0,
          autoUnpause: \(autoUnpauseOnPlay ? "true" : "false"),
          addEventListener: videoTarget.addEventListener,
          dispatchEvent: videoTarget.dispatchEvent,
          play: function() {
            this.playCount += 1;
            if (this.autoUnpause) {
              this.paused = false;
            }
            return Promise.resolve();
          },
          pause: function() {
            this.pauseCount += 1;
            this.paused = true;
          }
        };

        var playerEl = {
          classList: { contains: function() { return false; } },
          playerState: \(initialPlayerState),
          playVideoCount: 0,
          pauseVideoCount: 0,
          getPlayerState: function() { return this.playerState; },
          getVideoData: function() { return { video_id: 'vid-test', title: 'Test Video', author: 'Tester' }; },
          playVideo: function() {
            this.playVideoCount += 1;
            this.playerState = 1;
            if (videoEl.autoUnpause) {
              videoEl.paused = false;
            }
          },
          pauseVideo: function() {
            this.pauseVideoCount += 1;
            this.playerState = 2;
            videoEl.paused = true;
          }
        };

        var styleEl = { id: 'vela-player-style', textContent: '' };
        var document = {
          visibilityState: 'visible',
          documentElement: {},
          head: { appendChild: function() {} },
          body: { innerText: '' },
          createElement: function() { return {}; },
          getElementById: function(id) {
            if (id === 'movie_player') return playerEl;
            if (id === 'vela-player-style') return styleEl;
            return null;
          },
          querySelector: function(sel) {
            if (sel === '#movie_player video' || sel === 'video') return videoEl;
            return null;
          },
          addEventListener: docTarget.addEventListener,
          dispatchEvent: docTarget.dispatchEvent
        };
        """)
        ctx.evaluateScript(YouTubeEmbedPlayerEngine.playerBridgeUserScript)
        return ctx
    }

    @Test("Player bridge resumes paused playback at t > 0, recovers desynced UI state, respects user/bridge pauses, and suppresses superseded messages")
    func playerBridgeWatchdogAndSupersedeBehavior() throws {
        // 1. Resume at t = 45s (regression for old currentTime < 0.5 bug)
        let resumeCtx = try makePlayerBridgeJSContext(
            initialTime: 45,
            initiallyPaused: true,
            initialPlayerState: 5,
            autoUnpauseOnPlay: true
        )
        let playVideoCountAtResume = resumeCtx.evaluateScript("playerEl.playVideoCount")?.toInt32()
        let pausedAfterResume = resumeCtx.evaluateScript("videoEl.paused")?.toBool()
        #expect(playVideoCountAtResume == 1)
        #expect(pausedAfterResume == false)

        // 2. Desynced UI state: playerState == 1 (Pause icon visible) while videoEl.paused == true
        let desyncCtx = try makePlayerBridgeJSContext(
            initialTime: 10,
            initiallyPaused: true,
            initialPlayerState: 1,
            autoUnpauseOnPlay: false
        )
        #expect(desyncCtx.evaluateScript("videoEl.playCount")?.toInt32() == 1)
        #expect(desyncCtx.evaluateScript("playerEl.pauseVideoCount")?.toInt32() == 0)

        desyncCtx.evaluateScript("advanceTime(170);")
        #expect(desyncCtx.evaluateScript("playerEl.pauseVideoCount")?.toInt32() == 1)

        desyncCtx.evaluateScript("videoEl.autoUnpause = true; advanceTime(90);")
        #expect(desyncCtx.evaluateScript("playerEl.playVideoCount")?.toInt32() == 1)
        #expect(desyncCtx.evaluateScript("videoEl.paused")?.toBool() == false)

        // 3. Trusted user interaction suppresses further auto-kick
        let userPauseCtx = try makePlayerBridgeJSContext(
            initialTime: 0,
            initiallyPaused: true,
            initialPlayerState: 5,
            autoUnpauseOnPlay: false
        )
        #expect(userPauseCtx.evaluateScript("playerEl.playVideoCount")?.toInt32() == 1)
        userPauseCtx.evaluateScript("document.dispatchEvent({ type: 'pointerdown', isTrusted: true });")
        userPauseCtx.evaluateScript("advanceTime(1000);")
        #expect(userPauseCtx.evaluateScript("playerEl.playVideoCount")?.toInt32() == 1)

        // 4. Bridge pause (window.velaPause) and page supersede guard
        let bridgeCtx = try makePlayerBridgeJSContext(
            initialTime: 0,
            initiallyPaused: true,
            initialPlayerState: 5,
            autoUnpauseOnPlay: false
        )
        #expect(bridgeCtx.evaluateScript("playerEl.playVideoCount")?.toInt32() == 1)
        bridgeCtx.evaluateScript("window.velaPause(); advanceTime(1000);")
        #expect(bridgeCtx.evaluateScript("playerEl.pauseVideoCount")?.toInt32() == 1)
        #expect(bridgeCtx.evaluateScript("playerEl.playVideoCount")?.toInt32() == 1)

        let beforeCount = bridgeCtx.evaluateScript("postedMessages.length")?.toInt32() ?? 0
        bridgeCtx.evaluateScript("videoEl.dispatchEvent({ type: 'pause' });")
        let afterPauseCount = bridgeCtx.evaluateScript("postedMessages.length")?.toInt32() ?? 0
        #expect(afterPauseCount == beforeCount + 1)

        bridgeCtx.evaluateScript("window.__velaPageSuperseded = true; videoEl.dispatchEvent({ type: 'ended' });")
        let afterSupersedeCount = bridgeCtx.evaluateScript("postedMessages.length")?.toInt32() ?? 0
        #expect(afterSupersedeCount == afterPauseCount)
    }

    @Test("PlayerContainerNSView preserves non-zero frame during zero-bounds attach and fires resize callback on layout")
    func playerContainerPreservesFrameUntilLayout() {
        let container = PlayerContainerNSView(frame: .zero)
        var resizeNotificationCount = 0
        container.onBoundsSizeChanged = {
            resizeNotificationCount += 1
        }

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 450))
        let didAttach = container.attach(webView: webView)

        #expect(didAttach == true)
        #expect(webView.superview === container)
        #expect(webView.frame.size == NSSize(width: 800, height: 450))
        #expect(resizeNotificationCount == 0)

        container.frame = NSRect(x: 0, y: 0, width: 960, height: 540)
        container.layout()
        #expect(webView.frame.size == NSSize(width: 960, height: 540))
        #expect(resizeNotificationCount == 1)

        // Calling layout again with unchanged size does not spam resize notifications.
        container.layout()
        #expect(resizeNotificationCount == 1)
    }

    @Test("AppState reloadPlayback reloads active player preserving position and setAdBlockEnabled skips no-op writes")
    func appStateReloadPlaybackAndAdBlockNoOpSuppression() throws {
        let (root, snapshots, thumbs) = try Self.makeCaches()
        let suiteName = "app.vela.tests.reload.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }

        let service = MockInnerTubeService()
        let auth = MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let ruleStoreDir = root.appendingPathComponent("rules", isDirectory: true)
        try FileManager.default.createDirectory(at: ruleStoreDir, withIntermediateDirectories: true)
        let ruleStore = try #require(WKContentRuleListStore(url: ruleStoreDir))
        let engine = YouTubeEmbedPlayerEngine(ruleListStore: ruleStore)

        let appState = AppState(
            innerTube: service,
            playerEngine: engine,
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs,
            userDefaults: defaults
        )

        let video = VideoItem(id: "reload-vid-1", title: "Reload Test", channelName: "Chan")
        appState.openVideo(video, startSeconds: 10)
        let tabID = try #require(appState.activeVideoTabID)

        // Simulate playback reaching 42s in playing state.
        engine.handlePlayerEvent(type: "state", videoId: video.id, time: 42, stateCode: 1)
        #expect(engine.state == .playing)
        #expect(engine.currentTime == 42)

        // Writing the already-active value (true) is a no-op and must not interrupt playback.
        appState.setAdBlockEnabled(true)
        #expect(engine.state == .playing)

        // Explicit manual reload restarts loading while preserving position.
        appState.reloadPlayback(for: tabID)
        #expect(engine.state == .loading)
        #expect(engine.currentTime == 42)

        // Switching back to playing then toggling adBlock OFF triggers reload preserving position.
        engine.handlePlayerEvent(type: "state", videoId: video.id, time: 42, stateCode: 1)
        #expect(engine.state == .playing)
        appState.setAdBlockEnabled(false)
        #expect(engine.isAdBlockEnabled == false)
        #expect(engine.state == .loading)

        // MockPlaybackEngine path for reloadPlayback when embedPlayerEngine is nil.
        let mockPlayer = MockPlaybackEngine()
        let mockState = AppState(
            innerTube: service,
            playerEngine: mockPlayer,
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs,
            userDefaults: defaults
        )
        mockState.openVideo(video, startSeconds: 15)
        let mockTabID = try #require(mockState.activeVideoTabID)
        #expect(mockPlayer.loadCallCount == 1)
        mockState.reloadPlayback(for: mockTabID)
        #expect(mockPlayer.loadCallCount == 2)
    }

    @Test("earlyStyleUserScript injects watch-page skeleton hiding CSS only on YouTube watch URLs and promotes style into head on DOMContentLoaded")
    func earlyStyleHidesWatchSkeletonsOnYouTubeOnly() throws {
        func runEarlyStyle(hostname: String, pathname: String) throws -> (css: String?, appendedToHead: Bool, appendCount: Int32) {
            let ctx = try #require(JSContext())
            ctx.exceptionHandler = { _, exception in
                Issue.record("Unexpected JS exception in earlyStyleUserScript test: \(String(describing: exception))")
            }
            ctx.evaluateScript("""
            var window = this;
            var styleById = {};
            var docListeners = {};
            var headChildren = [];
            var rootChildren = [];
            var appendCount = 0;

            window.location = { protocol: 'https:', hostname: '\(hostname)', pathname: '\(pathname)' };

            var docEl = {
              appendChild: function(el) {
                appendCount += 1;
                el.parentNode = docEl;
                rootChildren.push(el);
                if (el.id) styleById[el.id] = el;
              }
            };

            var headEl = {
              appendChild: function(el) {
                appendCount += 1;
                el.parentNode = headEl;
                headChildren.push(el);
                if (el.id) styleById[el.id] = el;
              }
            };

            var document = {
              documentElement: docEl,
              head: null,
              getElementById: function(id) { return styleById[id] || null; },
              createElement: function(tag) { return { tagName: tag, id: '', textContent: '', parentNode: null }; },
              addEventListener: function(name, fn) {
                if (!docListeners[name]) docListeners[name] = [];
                docListeners[name].push(fn);
              },
              dispatchEvent: function(evt) {
                var list = docListeners[evt.type] || [];
                for (var i = 0; i < list.length; i++) list[i](evt);
              }
            };
            """)
            ctx.evaluateScript(YouTubeEmbedPlayerEngine.earlyStyleUserScript)

            // Simulate head appearing by DOMContentLoaded; style originally added to documentElement should move into head.
            ctx.evaluateScript("""
            document.head = headEl;
            document.dispatchEvent({ type: 'DOMContentLoaded' });
            """)

            let css = ctx.evaluateScript("styleById['vela-player-style'] ? styleById['vela-player-style'].textContent : null")
            let cssString = css?.isNull == true || css?.isUndefined == true ? nil : css?.toString()
            let inHead = ctx.evaluateScript("styleById['vela-player-style'] ? (styleById['vela-player-style'].parentNode === headEl) : false")?.toBool() ?? false
            let count = ctx.evaluateScript("appendCount")?.toInt32() ?? -1
            return (cssString, inHead, count)
        }

        let ytResult = try runEarlyStyle(hostname: "www.youtube.com", pathname: "/watch")
        let css = try #require(ytResult.css)
        #expect(ytResult.appendedToHead == true)
        #expect(ytResult.appendCount == 2)
        #expect(css.contains("#watch-page-skeleton"))
        #expect(css.contains(".watch-skeleton"))
        #expect(css.contains("#info-skeleton"))
        #expect(css.contains("#meta-skeleton"))
        #expect(css.contains("#masthead-skeleton"))
        #expect(css.contains("yt-page-navigation-progress"))

        let googleResult = try runEarlyStyle(hostname: "accounts.google.com", pathname: "/watch")
        #expect(googleResult.css == nil)
        #expect(googleResult.appendedToHead == false)
        #expect(googleResult.appendCount == 0)
    }

    @Test("PlayerWKWebView routes scroll wheel to WebKit inside scrollable player menus and forwards outside")
    func playerWebViewRoutesScrollInsideScrollableMenusAndForwardsOutside() throws {
        @MainActor
        final class SpyScrollView: NSScrollView {
            private(set) var forwardedScrollCount = 0

            override func scrollWheel(with event: NSEvent) {
                forwardedScrollCount += 1
            }
        }

        let _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 640, height: 360),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let scrollView = SpyScrollView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        let container = PlayerContainerNSView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        let webView = PlayerWKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 360), configuration: WKWebViewConfiguration())
        scrollView.documentView = container
        container.attach(webView: webView)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()

        let cgScroll = try #require(
            CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -12, wheel2: 0, wheel3: 0)
        )
        let scrollEvent = try #require(NSEvent(cgEvent: cgScroll))

        let insideMenuWindowPoint = NSPoint(x: 450, y: 120) // bottom-up NSWindow y=120 -> top-down viewport y=240
        let outsideMenuWindowPoint = NSPoint(x: 100, y: 120)

        #expect(webView.handleScrollWheelEvent(scrollEvent, in: window, locationInWindow: insideMenuWindowPoint) == nil)
        #expect(scrollView.forwardedScrollCount == 1)

        // Open menu covering CSS viewport x: 350..600, y: 160..320
        webView.scrollableMenuRects = [CGRect(x: 350, y: 160, width: 250, height: 160)]

        #expect(webView.shouldAllowWebViewScroll(at: webView.convert(insideMenuWindowPoint, from: nil)) == true)
        #expect(webView.shouldAllowWebViewScroll(at: webView.convert(outsideMenuWindowPoint, from: nil)) == false)

        let localResultInside = webView.handleScrollWheelEvent(scrollEvent, in: window, locationInWindow: insideMenuWindowPoint)
        #expect(localResultInside === scrollEvent)
        #expect(scrollView.forwardedScrollCount == 1)

        #expect(webView.handleScrollWheelEvent(scrollEvent, in: window, locationInWindow: outsideMenuWindowPoint) == nil)
        #expect(scrollView.forwardedScrollCount == 2)

        // Verify pageZoom scaling transforms local view points into CSS viewport coordinates
        webView.pageZoom = 2.0
        webView.scrollableMenuRects = [CGRect(x: 100, y: 50, width: 100, height: 60)]
        let zoomedLocalPoint = webView.isFlipped ? NSPoint(x: 300, y: 160) : NSPoint(x: 300, y: 200)
        let unzoomedOutsidePoint = webView.isFlipped ? NSPoint(x: 150, y: 80) : NSPoint(x: 150, y: 280)
        #expect(webView.shouldAllowWebViewScroll(at: zoomedLocalPoint) == true)
        #expect(webView.shouldAllowWebViewScroll(at: unzoomedOutsidePoint) == false)
    }

    @Test("playerBridgeUserScript reports only visible scrollable player menus")
    func playerBridgeReportsScrollableMenusOnlyWhenVisibleAndScrollable() throws {
        let ctx = try makePlayerBridgeJSContext(
            initialTime: 0,
            initiallyPaused: false,
            initialPlayerState: 1,
            autoUnpauseOnPlay: true
        )
        ctx.evaluateScript("""
        var popupVisible = true;
        var panelMenuScrollHeight = 420;
        var panelMenuClientHeight = 220;
        var panelMenuOverflowY = 'auto';
        var panelRect = { left: 320, top: 90, right: 570, bottom: 310, width: 250, height: 220 };
        var popupRect = { left: 320, top: 80, right: 580, bottom: 320, width: 260, height: 240 };

        var scrollablePanelMenu = {
          tagName: 'DIV',
          _style: { display: 'block', visibility: 'visible', opacity: '1' },
          get style() { return this._style; },
          get scrollHeight() { return panelMenuScrollHeight; },
          get clientHeight() { return panelMenuClientHeight; },
          getComputedStyleData: function() {
            return {
              display: this._style.display,
              visibility: this._style.visibility,
              opacity: this._style.opacity,
              overflowY: panelMenuOverflowY,
              overflow: 'hidden'
            };
          },
          getBoundingClientRect: function() { return panelRect; }
        };

        var settingsPopup = {
          tagName: 'DIV',
          _style: { display: 'block', visibility: 'visible', opacity: '1' },
          get style() {
            return {
              display: popupVisible ? 'block' : 'none',
              visibility: 'visible',
              opacity: '1'
            };
          },
          scrollHeight: 240,
          clientHeight: 240,
          getComputedStyleData: function() {
            return {
              display: popupVisible ? 'block' : 'none',
              visibility: 'visible',
              opacity: '1',
              overflowY: 'hidden',
              overflow: 'hidden'
            };
          },
          getBoundingClientRect: function() { return popupRect; },
          querySelectorAll: function() { return [scrollablePanelMenu]; }
        };

        window.getComputedStyle = function(el) {
          return typeof el.getComputedStyleData === 'function' ? el.getComputedStyleData() : { display: 'block', visibility: 'visible', opacity: '1', overflowY: 'visible', overflow: 'visible' };
        };

        playerEl.querySelectorAll = function(sel) {
          if (sel.indexOf('.ytp-popup') !== -1) return [settingsPopup];
          return [];
        };
        """)

        func syncAndLastRects() -> [[String: Any]] {
            ctx.evaluateScript("window.velaSyncScrollableMenus();")
            let raw = ctx.evaluateScript("""
            (function() {
              for (var i = postedMessages.length - 1; i >= 0; i--) {
                if (postedMessages[i].type === 'scrollableMenus') return postedMessages[i].rects;
              }
              return null;
            })();
            """)
            return (raw?.toArray() as? [[String: Any]]) ?? []
        }

        // 1. Visible scrollable .ytp-panel-menu inside .ytp-settings-menu posts popup rect
        let rectsVisible = syncAndLastRects()
        #expect(rectsVisible.count == 1)
        #expect(rectsVisible.first?["x"] as? Int == 320)
        #expect(rectsVisible.first?["y"] as? Int == 80)
        #expect(rectsVisible.first?["width"] as? Int == 260)
        #expect(rectsVisible.first?["height"] as? Int == 240)

        // 2. Non-scrollable menu (scrollHeight == clientHeight) posts empty rects
        ctx.evaluateScript("panelMenuScrollHeight = 180; panelMenuClientHeight = 180;")
        #expect(syncAndLastRects().isEmpty)

        // 3. Off-screen inactive panel (e.g. slid left outside popup bounds) posts empty rects
        ctx.evaluateScript("panelMenuScrollHeight = 420; panelMenuClientHeight = 220; panelRect = { left: 40, top: 90, right: 290, bottom: 310, width: 250, height: 220 };")
        #expect(syncAndLastRects().isEmpty)

        // 4. Hidden popup (display: none) posts empty rects
        ctx.evaluateScript("panelRect = { left: 320, top: 90, right: 570, bottom: 310, width: 250, height: 220 }; popupVisible = false;")
        #expect(syncAndLastRects().isEmpty)
    }

    @Test("Fallback ad skipper does not resume playback when paused or page superseded")
    func adBlockFallbackDoesNotResumeWhenPausedOrSuperseded() throws {
        func makeAdContext() throws -> JSContext {
            let ctx = try #require(JSContext())
            ctx.exceptionHandler = { _, exception in
                Issue.record("Unexpected JS exception in adBlockFallback test: \(String(describing: exception))")
            }
            ctx.evaluateScript("""
            var window = this, ad = false, starts = 0, stops = 0, events = [], hooks = {}, ticks = {};
            var location = { protocol: 'https:', hostname: 'www.youtube.com', pathname: '/watch', search: '?v=AAA12345678' };
            var webkit = { messageHandlers: { velaPlayer: { postMessage: function(m) { events.push(m); } } } };
            function setTimeout(fn, ms) { return 1; }
            function setInterval(fn, ms) { ticks[ms] = fn; return ms; }
            function clearInterval(ms) { delete ticks[ms]; }
            function addEventListener() {}
            function dispatchEvent() {}
            function Event() {}
            function MutationObserver(fn) { this.observe = function() {}; }
            var vid = {
              currentTime: 13, duration: 120, muted: false, playbackRate: 1.5, paused: false, ended: false, seeking: false, readyState: 4,
              dataset: {},
              play: function() { starts++; this.paused = false; return Promise.resolve(); },
              pause: function() { stops++; this.paused = true; },
              addEventListener: function(k, fn) { hooks[k] = fn; }
            };
            var player = {
              classList: { contains: function(name) { return ad && name === 'ad-showing'; } },
              querySelector: function() { return vid; },
              getVideoData: function() { return { video_id: 'AAA12345678', title: 'Demo', author: 'Author' }; }
            };
            var document = {
              documentElement: {}, readyState: 'complete',
              addEventListener: function() {},
              querySelectorAll: function() { return []; },
              querySelector: function(s) { return s.indexOf('video') >= 0 ? vid : null; },
              getElementById: function(k) { return k === 'movie_player' ? player : {}; }
            };
            """)
            ctx.evaluateScript(YouTubeAdBlockRules.adBlockUserScript)
            ctx.evaluateScript(YouTubeEmbedPlayerEngine.playerBridgeUserScript)
            try #require(ctx.evaluateScript("typeof ticks[250] === 'function' && typeof velaPause === 'function' && typeof hooks.pause === 'function'")?.toBool() == true)
            return ctx
        }

        let pausedCtx = try makeAdContext()
        pausedCtx.evaluateScript("ad = true; vid.duration = 15; vid.currentTime = 1; ticks[250](); velaPause(); hooks.pause();")
        #expect(pausedCtx.evaluateScript("vid.paused && vid.muted && starts === 0 && stops === 1")?.toBool() == true)
        pausedCtx.evaluateScript("ad = false; vid.duration = 120; vid.currentTime = 13; ticks[250]();")
        #expect(pausedCtx.evaluateScript("vid.playbackRate === 1.5 && !vid.muted")?.toBool() == true)
        #expect(pausedCtx.evaluateScript("vid.paused")?.toBool() == true)
        #expect(pausedCtx.evaluateScript("starts")?.toInt32() == 0)

        let supersededCtx = try makeAdContext()
        supersededCtx.evaluateScript("ad = true; ticks[250](); window.__velaPageSuperseded = true; velaStop(); hooks.pause(); ad = false; ticks[250]();")
        #expect(supersededCtx.evaluateScript("vid.paused && starts === 0")?.toBool() == true)
    }

    @Test("Navigation failures before and after didCommit transition player engine to error while cancelled loads are ignored", arguments: [false, true])
    func navigationFailuresBeforeAndAfterCommitTransitionToError(afterCommit: Bool) throws {
        @MainActor
        final class OfflineNavigationDelegate: NSObject, WKNavigationDelegate {
            func webView(
                _ webView: WKWebView,
                decidePolicyFor navigationAction: WKNavigationAction,
                decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
            ) {
                decisionHandler(.cancel)
            }
        }

        let guardDelegate = OfflineNavigationDelegate()
        let engine = YouTubeEmbedPlayerEngine()
        engine.setAdBlockEnabled(false)
        let view = engine.webView
        view.navigationDelegate = guardDelegate
        defer {
            engine.stop()
            view.stopLoading()
            withExtendedLifetime(guardDelegate) {}
        }

        engine.load(videoId: "AAA12345678", title: "Offline Test", channelName: "Channel")
        let nav = try #require(Mirror(reflecting: engine).children.first(where: { $0.label == "pendingNavigation" })?.value as? WKNavigation)
        #expect(engine.state == .loading)

        if afterCommit {
            engine.webView(view, didCommit: nav)
        }
        engine.webView(view, didFail: nav, withError: URLError(.notConnectedToInternet))
        if case .error = engine.state {} else {
            Issue.record("Expected .error after navigation failure, got \(engine.state)")
        }

        // Cancelled navigation errors must not enter .error.
        engine.load(videoId: "AAA12345678", title: "Cancelled Test", channelName: "Channel")
        let cancelNav = try #require(Mirror(reflecting: engine).children.first(where: { $0.label == "pendingNavigation" })?.value as? WKNavigation)
        engine.webView(view, didFailProvisionalNavigation: cancelNav, withError: URLError(.cancelled))
        #expect(engine.state == .loading)
    }
}
