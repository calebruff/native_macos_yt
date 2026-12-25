import AppKit
import Foundation
import JavaScriptCore
import Testing
import WebKit
@testable import VelaCore
@testable import VelaPlayback
@testable import VelaState

@Suite("P2 Wave 3 State and Playback Fixes")
@MainActor
struct P2StateAndPlaybackFixTests {
    private enum P2TestError: Error, LocalizedError {
        case failed

        var errorDescription: String? { "Ошибка тестовой операции" }
    }

    private actor ControlledUpdateService: AppUpdateService {
        let releasesPageURL = URL(string: "https://github.com/calebruff/native_macos_yt/releases")!
        private var lookupContinuation: CheckedContinuation<AppReleaseLookup, Error>?

        func fetchLatestRelease(includePrereleases: Bool) async throws -> AppReleaseInfo? { nil }

        func fetchLatestReleaseLookup(includePrereleases: Bool) async throws -> AppReleaseLookup {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    self.lookupContinuation = continuation
                }
            } onCancel: {
                Task { await self.cancelLookup() }
            }
        }

        private func cancelLookup() {
            lookupContinuation?.resume(throwing: CancellationError())
            lookupContinuation = nil
        }

        func downloadAsset(
            from url: URL,
            destinationDirectory: URL,
            filename: String,
            expectedBytes: Int64,
            onProgress: @escaping @Sendable (Double?) -> Void
        ) async throws -> (fileURL: URL, sha256Hex: String) {
            throw AppUpdateError.invalidResponse
        }
    }

    // MARK: - Playback & AdBlock Fixes

    @Test("AdBlock rule 12 leaves skip-ad containers unhidden and compiles cleanly, while iframe JSON.parse and XHR response cache behave per realm")
    func adBlockSkipContainersJSONRealmAndXHRCaching() async throws {
        let data = try #require(YouTubeAdBlockRules.contentRuleListJSON.data(using: .utf8))
        let rules = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        let cssRule = try #require(rules.last)
        let selector = try #require((cssRule["action"] as? [String: Any])?["selector"] as? String)
        #expect(!selector.contains(".video-ads"))
        #expect(!selector.contains(".ytp-ad-module"))
        #expect(!selector.contains(".ytp-ad-player-overlay"))

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-p2-adblock-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = try #require(WKContentRuleListStore(url: tempDir))
        let compiled = try await store.compileContentRuleList(
            forIdentifier: YouTubeAdBlockRules.ruleListIdentifier,
            encodedContentRuleList: YouTubeAdBlockRules.contentRuleListJSON
        )
        #expect(compiled != nil)

        let ctx = try #require(JSContext())
        ctx.exceptionHandler = { _, exc in
            Issue.record("Unexpected JS exception: \(String(describing: exc))")
        }
        ctx.evaluateScript("""
        var window = this;
        window.location = { protocol: 'https:', hostname: 'www.youtube.com', pathname: '/watch', search: '?v=vid1' };
        function setInterval() { return 1; }
        function clearInterval() {}
        var xhrGets = 0;
        function XMLHttpRequest() {
          this.responseType = '';
        }
        XMLHttpRequest.prototype.open = function(m, u) {};
        Object.defineProperty(XMLHttpRequest.prototype, 'response', {
          configurable: true,
          get: function() {
            xhrGets += 1;
            return '{"adPlacements":[{"x":1}],"videoDetails":{"id":"v1"}}';
          }
        });
        function Node() {}
        Node.prototype.appendChild = function(child) { return child; };
        var document = { readyState: 'complete', documentElement: {}, querySelector: function() { return null; }, querySelectorAll: function() { return []; }, getElementById: function() { return null; }, addEventListener: function() {} };
        """)
        ctx.evaluateScript(YouTubeAdBlockRules.adBlockUserScript)

        // Repeated access to xhr.response prunes adPlacements cleanly and uses WeakMap cache
        ctx.evaluateScript("""
        var req = new XMLHttpRequest();
        req.open('GET', 'https://www.youtube.com/youtubei/v1/player');
        var r1 = req.response;
        var r2 = req.response;
        var iframeJSONOrig = function(s) { return { parsedFromChild: true, adSlots: [1], ok: true }; };
        var childFrame = { tagName: 'IFRAME', contentWindow: { JSON: { parse: iframeJSONOrig }, fetch: function() { return Promise.resolve({}); } } };
        Node.prototype.appendChild(childFrame);
        var childParsed = childFrame.contentWindow.JSON.parse('{"adSlots":[1],"ok":true}');
        """)
        let r1 = ctx.evaluateScript("r1")?.toString() ?? ""
        let r2 = ctx.evaluateScript("r2")?.toString() ?? ""
        #expect(!r1.contains("adPlacements"))
        #expect(r1 == r2)
        #expect(ctx.evaluateScript("childParsed.parsedFromChild")?.toBool() == true)
        #expect(ctx.evaluateScript("childParsed.ok")?.toBool() == true)
        #expect(ctx.evaluateScript("childParsed.adSlots === undefined")?.toBool() == true)
    }

    @Test("Player engine validates seekBy/setPlaybackRate bounds, handles watchError, and guards watch videoId/metadata mismatch")
    func playerEngineGuardsAndWatchError() throws {
        let engine = YouTubeEmbedPlayerEngine()
        engine.load(videoId: "abc12345678", title: "Old", channelName: "OldCh")
        engine.setPlaybackRate(1.5)
        engine.setPlaybackRate(.nan)
        #expect(engine.playbackRate == 1.5)
        engine.setPlaybackRate(99)
        #expect(engine.playbackRate == 4.0)
        engine.setPlaybackRate(0.01)
        #expect(engine.playbackRate == 0.25)

        engine.handlePlayerEvent(type: "watchError", errorMessage: "Видео недоступно")
        #expect(engine.state == .error("Видео недоступно"))

        let ctx = try #require(JSContext())
        ctx.exceptionHandler = { _, exc in
            Issue.record("Unexpected JS exception: \(String(describing: exc))")
        }
        ctx.evaluateScript("""
        var window = this;
        var events = [];
        var location = { protocol: 'https:', hostname: 'www.youtube.com', pathname: '/watch', search: '?v=NEWVIDEO123' };
        var webkit = { messageHandlers: { velaPlayer: { postMessage: function(m) { events.push(m); } } } };
        function setTimeout() { return 1; }
        function setInterval() { return 1; }
        var __listeners = {};
        function addEventListener(name, fn) {
          (__listeners[name] = __listeners[name] || []).push(fn);
        }
        function dispatchEvent(evt) {
          var list = __listeners[evt.type] || [];
          for (var i = 0; i < list.length; i++) list[i](evt);
        }
        function Event(type) { this.type = type; }
        function URLSearchParams(s) {
          this.get = function(k) { return k === 'v' ? (location.search.split('v=')[1] || null) : null; };
        }
        function MutationObserver() { this.observe = function() {}; }
        var video = {
          currentTime: 87, duration: 420, playbackRate: 1, muted: false, paused: true, ended: false, seeking: false, readyState: 4, dataset: {},
          addEventListener: function() {}, pause: function() {}
        };
        var player = {
          classList: { contains: function() { return false; } },
          getVideoData: function() { return { video_id: 'OLDVIDEO999', title: 'Stale Title', author: 'Stale Channel' }; }
        };
        var document = {
          readyState: 'complete', documentElement: {}, head: { appendChild: function() {} },
          createElement: function() { return { style: {}, dataset: {} }; },
          addEventListener: function() {},
          querySelectorAll: function() { return []; },
          querySelector: function(s) { return s.indexOf('video') >= 0 ? video : null; },
          getElementById: function(id) { return id === 'movie_player' ? player : null; }
        };
        """)
        ctx.evaluateScript(YouTubeEmbedPlayerEngine.playerBridgeUserScript)

        // Initial report prefers ?v=NEWVIDEO123 and rejects stale title/author from OLDVIDEO999
        let firstCount = ctx.evaluateScript("events.length")?.toInt32() ?? 0
        #expect(firstCount >= 1)
        let firstChanged = ctx.evaluateScript("events.find(function(e) { return e.type === 'videoChanged'; })")?.toDictionary()
        #expect(firstChanged?["videoId"] as? String == "NEWVIDEO123")
        let firstTitle = firstChanged?["title"] as? String ?? ""
        let firstChannel = firstChanged?["channelName"] as? String ?? ""
        #expect(firstTitle.isEmpty)
        #expect(firstChannel.isEmpty)

        // Navigating to a second watch video resets stale time/duration to 0 when player still points at OLDVIDEO999
        ctx.evaluateScript("""
        events = [];
        location.search = '?v=NEXTVID4567';
        window.dispatchEvent(new Event('yt-navigate-finish'));
        """)
        let secondChanged = ctx.evaluateScript("events.find(function(e) { return e.type === 'videoChanged'; })")?.toDictionary()
        #expect(secondChanged?["videoId"] as? String == "NEXTVID4567")
        #expect((secondChanged?["time"] as? Double) == 0)
        #expect((secondChanged?["duration"] as? Double) == 0)
    }

    @Test("PiP controller updates compact state via frame resizing cleanly")
    func pipControllerFrameResizingUpdatesCompactState() throws {
        let controller = PictureInPictureWindowController()
        let webView = PlayerWKWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 270), configuration: WKWebViewConfiguration())
        controller.show(webView: webView, title: "Demo")
        defer { controller.hide() }

        let panel = try #require(controller.activePanel)
        #expect(!controller.isCompactHoverBarActive)
        panel.setContentSize(NSSize(width: 160, height: 90))
        controller.rootViewForTestingLayout()?.layoutSubtreeIfNeeded()
        #expect(controller.isCompactHoverBarActive)
    }

    // MARK: - Updater, FeedStore, WatchStore & AppState Fixes

    @Test("AppUpdateManager cancels checking state, rejects symlinked bundle targets/plists, path traversal executables, and /tmp marker")
    func updaterHardeningChecks() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-p2-updater-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. cancelCheck resets .checking back to .idle
        let service = ControlledUpdateService()
        let updater = AppUpdateManager(service: service, currentVersion: "0.4.4")
        updater.checkForUpdates(presentSheet: true)
        #expect(updater.state == .checking)
        updater.cancelCheck()
        #expect(updater.state == .idle)
        await updater.waitUntilIdle()

        // 2. validateInstallDestination rejects symlinked .app bundle
        let realApp = root.appendingPathComponent("Real.app", isDirectory: true)
        try FileManager.default.createDirectory(at: realApp, withIntermediateDirectories: true)
        let linkApp = root.appendingPathComponent("Link.app")
        try FileManager.default.createSymbolicLink(at: linkApp, withDestinationURL: realApp)
        #expect(AppUpdateManager.validateInstallDestination(linkApp) != nil)
        #expect(AppUpdateManager.validateInstallDestination(realApp) == nil)

        // 3. validateBundle rejects path-traversal CFBundleExecutable
        let badBundle = root.appendingPathComponent("BadExec.app", isDirectory: true)
        try FileManager.default.createDirectory(at: badBundle.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        let evilBin = badBundle.appendingPathComponent("Contents/evil")
        try Data("#!/bin/sh\n".utf8).write(to: evilBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: evilBin.path)
        let plist: [String: Any] = [
            "CFBundleIdentifier": "app.vela.macos",
            "CFBundleShortVersionString": "0.4.5",
            "CFBundleExecutable": "../evil"
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: badBundle.appendingPathComponent("Contents/Info.plist"))
        let installer = DefaultAppUpdateInstaller()
        await #expect(throws: AppUpdateError.self) {
            try await installer.validateBundle(
                at: badBundle,
                expectedBundleIdentifier: "app.vela.macos",
                expectedVersion: SemanticVersion(major: 0, minor: 4, patch: 5),
                expectedTeamIdentifier: nil,
                hasVerifiedEd25519Signature: true
            )
        }

        // 4. writeUpdateLaunchMarkerIfRequested ignores global /tmp path by default
        let tmpMarkerDir = URL(fileURLWithPath: "/tmp/vela-p2-tmp-marker-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpMarkerDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpMarkerDir) }
        let tmpMarker = tmpMarkerDir.appendingPathComponent("launch.ok")
        AppUpdateManager.writeUpdateLaunchMarkerIfRequested(arguments: ["Vela", "--vela-update-marker", tmpMarker.path])
        #expect(!FileManager.default.fileExists(atPath: tmpMarker.path))
    }

    @Test("AppState keeps openVideoTabVideoIDs stable across progress updates, clears metadata on autoplay switch, recovers errored feeds on active, and toggles Watch Later")
    func appStateAndStoreWave3Fixes() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-p2-state-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let snapshots = SnapshotCache(directory: root.appendingPathComponent("snaps", isDirectory: true))
        let thumbs = ThumbnailPipeline(diskDirectory: root.appendingPathComponent("thumbs", isDirectory: true))
        let service = MockInnerTubeService()
        let creds = AuthCredentials(cookieHeader: "SAPISID=p2_state_sapi", sapisid: "p2_state_sapi")
        let auth = MockAuthSession(credentials: creds, snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let player = YouTubeEmbedPlayerEngine()
        let app = AppState(
            innerTube: service,
            playerEngine: player,
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )
        await app.bootstrap()

        // 1. Autoplay switch clears stale title/channel instead of copying previous video's metadata
        let v1 = VideoItem(id: "vid11111111", title: "Old Title", channelName: "Old Channel")
        app.openVideo(v1)
        #expect(app.openVideoTabVideoIDs == ["vid11111111"])
        player.handlePlayerEvent(type: "videoChanged", videoId: "vid22222222", title: "", channelName: "")
        #expect(app.activeVideoTab?.video.id == "vid22222222")
        #expect(app.activeVideoTab?.video.title == "")
        #expect(app.activeVideoTab?.video.channelName == "")
        #expect(app.openVideoTabVideoIDs == ["vid22222222"])

        // 2. openVideoTabVideoIDs ignores playback timeUpdate observation churn while updating on open/close
        final class CounterBox: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func increment() { lock.withLock { count += 1 } }
            var value: Int { lock.withLock { count } }
        }
        let idChanges = CounterBox()
        withObservationTracking {
            _ = app.openVideoTabVideoIDs
        } onChange: {
            idChanges.increment()
        }
        player.handlePlayerEvent(type: "timeUpdate", duration: 120, time: 42)
        #expect(idChanges.value == 0)
        app.closeAllVideoTabs()
        #expect(idChanges.value == 1)
        #expect(app.openVideoTabVideoIDs.isEmpty)

        // 3. Watch Later two-way toggle adds, removes, and surfaces error banner cleanly
        await app.toggleWatchLater(videoId: "vid11111111")
        #expect(app.isVideoInWatchLater("vid11111111"))
        await app.toggleWatchLater(videoId: "vid11111111")
        #expect(!app.isVideoInWatchLater("vid11111111"))

        await service.setEditWatchLaterHandler { _, _ in throw P2TestError.failed }
        await app.toggleWatchLater(videoId: "vid11111111")
        #expect(app.watchLaterActionError == "Ошибка тестовой операции")
        app.clearWatchLaterActionError()
        #expect(app.watchLaterActionError == nil)

        // 4. handleAppDidBecomeActive recovers errored active feed with force refresh
        await service.setHomeHandler { _ in throw P2TestError.failed }
        let homeStore = app.feedStore(for: .home)
        await homeStore.refresh(using: service, force: true)
        #expect(homeStore.errorMessage != nil)
        await service.setHomeHandler { _ in FeedPage(items: [v1]) }
        await app.handleAppDidBecomeActive()
        #expect(homeStore.errorMessage == nil)
        #expect(homeStore.items.map(\.id) == ["vid11111111"])

        // 5. WatchStore cancelReads cleans up reading state cleanly
        let watchStore = app.makeWatchStore(for: v1)
        watchStore.cancelReads()
        #expect(!watchStore.isLoadingDetails)
        #expect(!watchStore.isLoadingComments)
    }
}

private extension PictureInPictureWindowController {
    func rootViewForTestingLayout() -> NSView? {
        activePanel?.contentView
    }
}
