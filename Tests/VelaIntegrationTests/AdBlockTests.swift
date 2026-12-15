import Foundation
import JavaScriptCore
import Observation
import Testing
import WebKit
@testable import VelaCore
@testable import VelaPlayback
@testable import VelaState

private actor FakeAdBlockInnerTubeService: InnerTubeService {
    var accountInfoResult = AccountInfo(displayName: "Regular", handle: "@regular", isPremium: false)
    var homeFeedResult = FeedPage(items: [])

    func setAccountInfo(_ account: AccountInfo) {
        accountInfoResult = account
    }

    func updateCredentials(_ newCredentials: AuthCredentials) async {}
    func bootstrapClientContext() async {}
    func bootstrapClientContextIfStale(maxAge: TimeInterval) async {}
    func resetNetworkSession() async {}
    func fetchHome(continuation: String?) async throws -> FeedPage { homeFeedResult }
    func fetchSubscriptionsFeed(continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
    func fetchSubscribedChannels() async throws -> [ChannelSummary] { [] }
    func fetchChannelVideos(channelId: String, continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
    func fetchHistory(continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
    func fetchPlaylist(playlistId: String, continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
    func fetchUserPlaylists() async throws -> [PlaylistSummary] { [] }
    func fetchPlaylistLatestThumbnail(playlistId: String) async throws -> URL? { nil }
    func fetchAccountInfo() async throws -> AccountInfo { accountInfoResult }
    func searchVideos(query: String, continuation: String?) async throws -> FeedPage { FeedPage(items: []) }
    func fetchWatchDetails(videoId: String) async throws -> WatchDetails {
        WatchDetails(videoId: videoId, title: "Title", channelName: "Channel")
    }
    func fetchComments(continuation: String) async throws -> CommentsPage { CommentsPage(items: []) }
    func setLikeStatus(videoId: String, liked: Bool) async throws {}
    func editWatchLater(videoId: String, add: Bool) async throws {}
    func setSubscription(channelId: String, subscribe: Bool) async throws {}
}

@MainActor
@Observable
private final class FakeAdBlockAuthSession: AuthSessionProviding {
    var credentials: AuthCredentials
    var isCheckingSession = false
    var isShowingLoginSheet = false

    var isAuthenticated: Bool {
        credentials.isAuthenticated
    }

    init(credentials: AuthCredentials) {
        self.credentials = credentials
    }

    func restoreSession() async {}

    func syncSessionCookies() async -> SessionCookieSyncResult {
        .unchanged
    }

    @discardableResult
    func expireSession(expectedNamespace: String?) async -> Bool {
        credentials = AuthCredentials(cookieHeader: "")
        return true
    }

    func signOut() async {
        credentials = AuthCredentials(cookieHeader: "")
    }
}

@MainActor
@Observable
private final class FakeAdBlockPlayerEngine: VideoPlaybackEngine {
    var state: PlaybackState = .idle
    var mode: PlaybackMode = .minimalFallback
    var currentVideoId: String?
    var currentTitle: String = ""
    var currentChannelName: String = ""
    var currentTime: TimeInterval = 0
    var duration: TimeInterval = 0
    var playbackRate: Double = 1.0
    var isMuted: Bool = false
    var isPictureInPictureActive: Bool = false
    var isAdBlockEnabled: Bool = false
    private(set) var adBlockToggleHistory: [Bool] = []

    func load(videoId: String, title: String, channelName: String, startSeconds: TimeInterval) {
        currentVideoId = videoId
        currentTitle = title
        currentChannelName = channelName
        currentTime = startSeconds
    }

    func updateNowPlayingMetadata(videoId: String, title: String, channelName: String) {}
    func play() { state = .playing }
    func pause() { state = .paused }
    func togglePlayPause() {}
    func seek(to seconds: TimeInterval) { currentTime = seconds }
    func seekBy(_ delta: TimeInterval) { currentTime += delta }
    func setPlaybackRate(_ rate: Double) { playbackRate = rate }
    func toggleMute() { isMuted.toggle() }
    func enterPictureInPicture() {}
    func exitPictureInPicture() {}
    func togglePictureInPicture() {}
    func switchToEmbedMode() { mode = .embed }
    func switchToMinimalFallback() { mode = .minimalFallback }
    func setAdBlockEnabled(_ enabled: Bool) {
        isAdBlockEnabled = enabled
        adBlockToggleHistory.append(enabled)
    }
    func stop() {
        currentVideoId = nil
        state = .idle
    }
}

@Suite("Built-in YouTube Ad Blocker")
@MainActor
struct AdBlockTests {
    private static func makeTempCaches() throws -> (root: URL, snapshots: SnapshotCache, thumbs: ThumbnailPipeline, suiteName: String, defaults: UserDefaults) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-adblock-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let snapshots = SnapshotCache(directory: root.appendingPathComponent("snapshots", isDirectory: true))
        let thumbs = ThumbnailPipeline(
            diskDirectory: root.appendingPathComponent("thumbs", isDirectory: true),
            maxDiskBytes: 2 * 1024 * 1024
        )
        let suiteName = "app.vela.tests.adblock.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (root, snapshots, thumbs, suiteName, defaults)
    }

    private func makeJSContext(
        scheme: String = "https:",
        hostname: String = "www.youtube.com"
    ) throws -> JSContext {
        let ctx = try #require(JSContext())
        ctx.exceptionHandler = { _, exception in
            Issue.record("Unexpected JS exception: \(String(describing: exception))")
        }
        ctx.evaluateScript("""
        var window = this;
        var nativeParse = JSON.parse;
        window.location = { protocol: '\(scheme)', hostname: '\(hostname)', pathname: '/watch', search: '?v=abc' };
        window.fetch = function(url) {
          var raw = JSON.stringify({
            adPlacements: [{ adSlot: 1 }],
            playerAds: [{ ad: true }],
            adSlots: [{ id: 'slot' }],
            adBreakHeartbeatParams: 'secret',
            videoDetails: { videoId: 'vid123' },
            streamingData: { formats: [18] }
          });
          return Promise.resolve({
            url: String(url),
            status: 200,
            json: function() { return Promise.resolve(nativeParse(raw)); },
            text: function() { return Promise.resolve(raw); },
            clone: function() {
              return {
                url: String(url),
                status: 200,
                json: function() { return Promise.resolve(nativeParse(raw)); },
                text: function() { return Promise.resolve(raw); }
              };
            }
          });
        };
        """)
        ctx.evaluateScript(YouTubeAdBlockRules.adBlockUserScript)
        return ctx
    }

    @Test("WebKit WKContentRuleListStore compiles contentRuleListJSON cleanly without blocking bait or telemetry endpoints")
    func compilesContentRuleListCleanly() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-rulelist-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = try #require(WKContentRuleListStore(url: tempDir))
        let compiled = try await store.compileContentRuleList(
            forIdentifier: YouTubeAdBlockRules.ruleListIdentifier,
            encodedContentRuleList: YouTubeAdBlockRules.contentRuleListJSON
        )
        #expect(YouTubeAdBlockRules.ruleListIdentifier == "app.vela.youtube-adblock.v2")
        #expect(compiled != nil)
        #expect(compiled?.identifier == YouTubeAdBlockRules.ruleListIdentifier)

        let rawJSON = YouTubeAdBlockRules.contentRuleListJSON
        #expect(!rawJSON.contains("#player-ads"))
        #expect(!rawJSON.contains("api/stats/watchtime"))
        #expect(!rawJSON.contains("api/stats/playback"))
        #expect(!rawJSON.contains("api/stats/atr"))
        #expect(!rawJSON.contains("initplayback"))
        #expect(!rawJSON.contains("oad="))
        #expect(rawJSON.contains("doubleclick"))
        #expect(rawJSON.contains("/pagead/"))
    }

    @Test("adBlockUserScript prunes ytInitialPlayerResponse, JSON.parse, fetch, and abnormality promises")
    func scriptletPrunesPayloadsAndRespectsRuntimeToggle() throws {
        let ctx = try makeJSContext(scheme: "https:", hostname: "www.youtube.com")
        #expect(ctx.objectForKeyedSubscript("__velaAdBlockInstalled")?.toBool() == true)
        #expect(ctx.objectForKeyedSubscript("__velaAdBlockEnabled")?.toBool() == true)

        // 1. ytInitialPlayerResponse property trap
        ctx.evaluateScript("""
        window.ytInitialPlayerResponse = {
          adPlacements: [{ id: 'p1' }],
          playerAds: [{ id: 'a1' }],
          adSlots: [{ id: 's1' }],
          adBreakHeartbeatParams: 'hb',
          auxiliaryUi: {
            messageRenderers: {
              bkaEnforcementMessageViewModel: { blocked: true },
              otherBanner: { ok: true }
            }
          },
          videoDetails: { videoId: 'clean-vid' },
          streamingData: { expiresInSeconds: '21540' }
        };
        """)
        let initialCheck = ctx.evaluateScript("""
        (function() {
          var r = window.ytInitialPlayerResponse;
          return {
            hasAdPlacements: ('adPlacements' in r),
            hasPlayerAds: ('playerAds' in r),
            hasAdSlots: ('adSlots' in r),
            hasHeartbeat: ('adBreakHeartbeatParams' in r),
            hasEnforcement: ('bkaEnforcementMessageViewModel' in r.auxiliaryUi.messageRenderers),
            hasOtherBanner: !!r.auxiliaryUi.messageRenderers.otherBanner.ok,
            videoId: r.videoDetails.videoId,
            hasStreaming: !!r.streamingData
          };
        })();
        """)?.toDictionary()
        #expect(initialCheck?["hasAdPlacements"] as? Bool == false)
        #expect(initialCheck?["hasPlayerAds"] as? Bool == false)
        #expect(initialCheck?["hasAdSlots"] as? Bool == false)
        #expect(initialCheck?["hasHeartbeat"] as? Bool == false)
        #expect(initialCheck?["hasEnforcement"] as? Bool == false)
        #expect(initialCheck?["hasOtherBanner"] as? Bool == true)
        #expect(initialCheck?["videoId"] as? String == "clean-vid")
        #expect(initialCheck?["hasStreaming"] as? Bool == true)

        // 2. JSON.parse prunes both single objects and /get_watch arrays, and respects __velaAdBlockEnabled = false
        let jsonParseCheck = ctx.evaluateScript("""
        (function() {
          var obj = JSON.parse(JSON.stringify({
            adPlacements: [1],
            adSlots: [2],
            playerResponse: { playerAds: [3], videoDetails: { videoId: 'nested' } },
            contents: [{ videoRenderer: { videoId: 'keep' } }, { adSlotRenderer: { ad: true } }]
          }));
          var arr = JSON.parse(JSON.stringify([
            { playerResponse: { adPlacements: [1], adSlots: [2], videoDetails: { videoId: 'gw' } } }
          ]));
          window.__velaAdBlockEnabled = false;
          var unpruned = JSON.parse(JSON.stringify({ adPlacements: [99], videoDetails: { videoId: 'off' } }));
          window.__velaAdBlockEnabled = true;
          return {
            objHasAds: ('adPlacements' in obj) || ('adSlots' in obj) || ('playerAds' in obj.playerResponse),
            contentsLen: obj.contents.length,
            keptId: obj.contents[0].videoRenderer.videoId,
            arrHasAds: ('adPlacements' in arr[0].playerResponse) || ('adSlots' in arr[0].playerResponse),
            arrVid: arr[0].playerResponse.videoDetails.videoId,
            unprunedHasAds: ('adPlacements' in unpruned)
          };
        })();
        """)?.toDictionary()
        #expect(jsonParseCheck?["objHasAds"] as? Bool == false)
        #expect(jsonParseCheck?["contentsLen"] as? Int == 1)
        #expect(jsonParseCheck?["keptId"] as? String == "keep")
        #expect(jsonParseCheck?["arrHasAds"] as? Bool == false)
        #expect(jsonParseCheck?["arrVid"] as? String == "gw")
        #expect(jsonParseCheck?["unprunedHasAds"] as? Bool == true)

        // 3. Promise.prototype.then neutralizes onAbnormalityDetected only when enabled
        ctx.evaluateScript("""
        var abnormalityCalledEnabled = false;
        var abnormalityCalledDisabled = false;
        Promise.resolve().then(function() {
          // onAbnormalityDetected guard
          abnormalityCalledEnabled = true;
        });
        """)
        #expect(ctx.objectForKeyedSubscript("abnormalityCalledEnabled")?.toBool() == false)

        ctx.evaluateScript("""
        window.__velaAdBlockEnabled = false;
        Promise.resolve().then(function() {
          // onAbnormalityDetected allowed when disabled
          abnormalityCalledDisabled = true;
        });
        """)
        #expect(ctx.objectForKeyedSubscript("abnormalityCalledDisabled")?.toBool() == true)
        ctx.evaluateScript("window.__velaAdBlockEnabled = true;")

        // 4. fetch wrapper prunes /youtubei/v1/player responses and leaves non-player endpoints untouched
        ctx.evaluateScript("""
        var playerFetchResult = null;
        var playerCloneTextResult = null;
        var searchFetchResult = null;
        window.fetch('https://www.youtube.com/youtubei/v1/player?key=test')
          .then(function(res) {
            res.clone().text().then(function(txt) { playerCloneTextResult = JSON.parse(txt); });
            return res.json();
          })
          .then(function(data) { playerFetchResult = data; });
        window.fetch('https://www.youtube.com/youtubei/v1/search?q=swift')
          .then(function(res) { return res.json(); })
          .then(function(data) { searchFetchResult = data; });
        """)
        let fetchCheck = ctx.evaluateScript("""
        (function() {
          return {
            playerHasAds: ('adPlacements' in playerFetchResult) || ('playerAds' in playerFetchResult) || ('adSlots' in playerFetchResult),
            playerVideoId: playerFetchResult.videoDetails.videoId,
            cloneHasAds: ('adPlacements' in playerCloneTextResult) || ('adSlots' in playerCloneTextResult),
            searchStillHasRawAds: ('adPlacements' in searchFetchResult)
          };
        })();
        """)?.toDictionary()
        #expect(fetchCheck?["playerHasAds"] as? Bool == false)
        #expect(fetchCheck?["playerVideoId"] as? String == "vid123")
        #expect(fetchCheck?["cloneHasAds"] as? Bool == false)
        #expect(fetchCheck?["searchStillHasRawAds"] as? Bool == true)
    }

    @Test("adBlockUserScript preserves Window receiver for strict detached fetch and child iframes")
    func scriptletPreservesWindowReceiverForStrictFetchAndChildIframes() throws {
        let ctx = try #require(JSContext())
        ctx.exceptionHandler = { _, exception in
            Issue.record("Unexpected JS exception: \(String(describing: exception))")
        }
        ctx.evaluateScript("""
        var window = this;
        var nativeParse = JSON.parse;
        window.location = { protocol: 'https:', hostname: 'www.youtube.com', pathname: '/watch', search: '?v=abc' };
        window.lastParentReceiver = null;
        window.fetch = function(url) {
          'use strict';
          if (this !== window) {
            throw new Error('Parent fetch called with wrong receiver');
          }
          window.lastParentReceiver = this;
          var raw = JSON.stringify({
            adPlacements: [{ id: 'p1' }],
            videoDetails: { videoId: 'parent-vid' }
          });
          return Promise.resolve({
            url: String(url),
            status: 200,
            json: function() { return Promise.resolve(nativeParse(raw)); },
            text: function() { return Promise.resolve(raw); }
          });
        };
        function Node() {}
        Node.prototype.appendChild = function(child) { return child; };
        var hostNode = new Node();
        """)
        ctx.evaluateScript(YouTubeAdBlockRules.adBlockUserScript)

        ctx.evaluateScript("""
        var detachedFetchResult = null;
        (function() {
          'use strict';
          var detached = window.fetch;
          detached('https://www.youtube.com/youtubei/v1/player?key=strict')
            .then(function(r) { return r.json(); })
            .then(function(data) { detachedFetchResult = data; });
        })();

        var childWindow = {
          lastChildReceiver: null,
          JSON: { parse: nativeParse }
        };
        childWindow.fetch = function(url) {
          'use strict';
          if (this !== childWindow) {
            throw new Error('Child fetch called with wrong receiver');
          }
          childWindow.lastChildReceiver = this;
          var raw = JSON.stringify({
            playerAds: [{ id: 'child-ad' }],
            videoDetails: { videoId: 'child-vid' }
          });
          return Promise.resolve({
            url: String(url),
            status: 200,
            json: function() { return Promise.resolve(nativeParse(raw)); },
            text: function() { return Promise.resolve(raw); }
          });
        };
        var originalChildFetch = childWindow.fetch;
        var fakeIframe = { tagName: 'IFRAME', contentWindow: childWindow };
        hostNode.appendChild(fakeIframe);

        var childFetchResult = null;
        childWindow.fetch('https://www.youtube.com/youtubei/v1/player?key=child')
          .then(function(r) { return r.json(); })
          .then(function(data) { childFetchResult = data; });
        """)

        let check = ctx.evaluateScript("""
        (function() {
          return {
            parentReceiverOk: (window.lastParentReceiver === window),
            detachedHasAds: ('adPlacements' in detachedFetchResult),
            detachedVid: detachedFetchResult.videoDetails.videoId,
            childFetchReplaced: (childWindow.fetch !== originalChildFetch && childWindow.fetch !== window.fetch),
            childReceiverOk: (childWindow.lastChildReceiver === childWindow),
            childHasAds: ('playerAds' in childFetchResult),
            childVid: childFetchResult.videoDetails.videoId
          };
        })();
        """)?.toDictionary()

        #expect(check?["parentReceiverOk"] as? Bool == true)
        #expect(check?["detachedHasAds"] as? Bool == false)
        #expect(check?["detachedVid"] as? String == "parent-vid")
        #expect(check?["childFetchReplaced"] as? Bool == true)
        #expect(check?["childReceiverOk"] as? Bool == true)
        #expect(check?["childHasAds"] as? Bool == false)
        #expect(check?["childVid"] as? String == "child-vid")
    }

    @Test("adBlockUserScript never activates on Google auth or non-YouTube origins")
    func scriptletSkipsNonYouTubeOrigins() throws {
        let ctx = try makeJSContext(scheme: "https:", hostname: "accounts.google.com")
        #expect(ctx.objectForKeyedSubscript("__velaAdBlockInstalled")?.isUndefined == true)
    }

    @Test("YouTubeEmbedPlayerEngine toggles adBlockUserScript dynamically on userContentController")
    func embedPlayerEngineTogglesAdBlockUserScript() throws {
        let storeDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-engine-rulelist-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: storeDir) }

        let ruleStore = try #require(WKContentRuleListStore(url: storeDir))
        let engine = YouTubeEmbedPlayerEngine(ruleListStore: ruleStore)

        #expect(engine.isAdBlockEnabled == true)
        #expect(engine.webView.configuration.userContentController.userScripts.count == 3)
        #expect(engine.webView.configuration.userContentController.userScripts.contains {
            $0.source == YouTubeAdBlockRules.adBlockUserScript && $0.injectionTime == .atDocumentStart
        })

        engine.setAdBlockEnabled(false)
        #expect(engine.isAdBlockEnabled == false)
        #expect(engine.webView.configuration.userContentController.userScripts.count == 2)
        #expect(!engine.webView.configuration.userContentController.userScripts.contains {
            $0.source == YouTubeAdBlockRules.adBlockUserScript
        })

        engine.setAdBlockEnabled(true)
        #expect(engine.isAdBlockEnabled == true)
        #expect(engine.webView.configuration.userContentController.userScripts.count == 3)
        #expect(engine.webView.configuration.userContentController.userScripts.contains {
            $0.source == YouTubeAdBlockRules.adBlockUserScript && $0.injectionTime == .atDocumentStart
        })
    }

    @Test("AppState defaults AdBlock ON for standard/guest, OFF for Premium, and persists per-account manual overrides")
    func appStateAdBlockPremiumDefaultAndOverrides() async throws {
        let (root, snapshots, thumbs, suiteName, defaults) = try Self.makeTempCaches()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }

        // 1. Guest starts with AdBlock enabled by default
        let service = FakeAdBlockInnerTubeService()
        let guestAuth = FakeAdBlockAuthSession(credentials: AuthCredentials(cookieHeader: ""))
        let guestPlayer = FakeAdBlockPlayerEngine()
        let guestState = AppState(
            innerTube: service,
            playerEngine: guestPlayer,
            auth: guestAuth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs,
            userDefaults: defaults
        )
        #expect(guestState.isAdBlockEnabled == true)
        #expect(guestState.isAdBlockUsingPremiumDefault == false)
        #expect(guestState.hasManualAdBlockOverride == false)
        #expect(guestPlayer.isAdBlockEnabled == true)

        // 2. Signed-in non-Premium account stays ON
        await service.setAccountInfo(AccountInfo(displayName: "Free", handle: "@free", isPremium: false))
        let freeAuth = FakeAdBlockAuthSession(credentials: AuthCredentials(cookieHeader: "SID=free; SAPISID=sfree", sapisid: "sfree"))
        let freePlayer = FakeAdBlockPlayerEngine()
        let freeState = AppState(
            innerTube: service,
            playerEngine: freePlayer,
            auth: freeAuth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs,
            userDefaults: defaults
        )
        await freeState.bootstrap()
        #expect(freeState.accountInfo?.isPremium == false)
        #expect(freeState.isAdBlockEnabled == true)
        #expect(freeState.isAdBlockUsingPremiumDefault == false)
        #expect(freePlayer.isAdBlockEnabled == true)

        // Manual disable for non-Premium account persists across restart
        freeState.setAdBlockEnabled(false)
        #expect(freeState.isAdBlockEnabled == false)
        #expect(freeState.hasManualAdBlockOverride == true)

        let relaunchedFreePlayer = FakeAdBlockPlayerEngine()
        let relaunchedFreeState = AppState(
            innerTube: service,
            playerEngine: relaunchedFreePlayer,
            auth: FakeAdBlockAuthSession(credentials: AuthCredentials(cookieHeader: "SID=free; SAPISID=sfree", sapisid: "sfree")),
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs,
            userDefaults: defaults
        )
        await relaunchedFreeState.bootstrap()
        #expect(relaunchedFreeState.isAdBlockEnabled == false)
        #expect(relaunchedFreeState.hasManualAdBlockOverride == true)

        // Resetting restores standard account default (ON)
        relaunchedFreeState.resetAdBlockPreferenceToDefault()
        #expect(relaunchedFreeState.isAdBlockEnabled == true)
        #expect(relaunchedFreeState.hasManualAdBlockOverride == false)

        // 3. Premium account automatically disables AdBlock by default without interrupting other accounts
        let premService = FakeAdBlockInnerTubeService()
        await premService.setAccountInfo(AccountInfo(displayName: "Pro", handle: "@pro", isPremium: true))
        let premAuth = FakeAdBlockAuthSession(credentials: AuthCredentials(cookieHeader: "SID=prem; SAPISID=sprem", sapisid: "sprem"))
        let premPlayer = FakeAdBlockPlayerEngine()
        let premState = AppState(
            innerTube: premService,
            playerEngine: premPlayer,
            auth: premAuth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs,
            userDefaults: defaults
        )
        await premState.bootstrap()
        #expect(premState.accountInfo?.isPremium == true)
        #expect(premState.isAdBlockEnabled == false)
        #expect(premState.isAdBlockUsingPremiumDefault == true)
        #expect(premState.hasManualAdBlockOverride == false)
        #expect(premPlayer.isAdBlockEnabled == false)

        // Manual override ON for Premium account persists and clears Premium-default banner
        premState.setAdBlockEnabled(true)
        #expect(premState.isAdBlockEnabled == true)
        #expect(premState.hasManualAdBlockOverride == true)
        #expect(premState.isAdBlockUsingPremiumDefault == false)
        #expect(premPlayer.isAdBlockEnabled == true)

        let relaunchedPremPlayer = FakeAdBlockPlayerEngine()
        let relaunchedPremState = AppState(
            innerTube: premService,
            playerEngine: relaunchedPremPlayer,
            auth: FakeAdBlockAuthSession(credentials: AuthCredentials(cookieHeader: "SID=prem; SAPISID=sprem", sapisid: "sprem")),
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs,
            userDefaults: defaults
        )
        await relaunchedPremState.bootstrap()
        #expect(relaunchedPremState.isAdBlockEnabled == true)
        #expect(relaunchedPremState.hasManualAdBlockOverride == true)
        #expect(relaunchedPremPlayer.isAdBlockEnabled == true)

        // Signing out reverts cleanly to guest default (ON)
        await relaunchedPremState.signOut()
        #expect(relaunchedPremState.isAdBlockEnabled == true)
        #expect(relaunchedPremState.isAdBlockUsingPremiumDefault == false)
        #expect(relaunchedPremPlayer.isAdBlockEnabled == true)
    }
}
