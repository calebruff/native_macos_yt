import AppKit
import Foundation
import JavaScriptCore
import Testing
import WebKit
@testable import VelaCore
@testable import VelaPlayback

@MainActor
private final class RecordingEventWindow: NSWindow {
    var sentEvents: [NSEvent] = []

    override func sendEvent(_ event: NSEvent) {
        sentEvents.append(event)
    }
}

@Suite("P1 Playback, AdBlock, and PiP Fixes")
@MainActor
struct P1PlaybackFixTests {

    // MARK: - P1-17: Multi-label subdomain content rules & v3 identifier

    @Test("P1-17: Content rules match multi-level ad subdomains and bump ruleListIdentifier to v3")
    func contentRulesMatchMultiLevelSubdomainsAndCompileV3() async throws {
        #expect(YouTubeAdBlockRules.ruleListIdentifier == "app.vela.youtube-adblock.v3")

        let data = try #require(YouTubeAdBlockRules.contentRuleListJSON.data(using: .utf8))
        let rules = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        #expect(rules.count == 12)

        for rule in rules {
            let trigger = try #require(rule["trigger"] as? [String: Any])
            let filter = try #require(trigger["url-filter"] as? String)
            #expect(filter.contains("([a-z0-9-]+\\.)*"))
            #expect(!filter.contains("([a-z0-9-]+\\.)?"))
        }

        // Verify regex patterns match multi-level subdomains (e.g. googleads.g.doubleclick.net)
        let doubleclickFilter = try #require((rules[0]["trigger"] as? [String: Any])?["url-filter"] as? String)
        let dcRegex = try NSRegularExpression(pattern: doubleclickFilter)
        for url in [
            "https://doubleclick.net/ad",
            "https://ad.doubleclick.net/ad",
            "https://googleads.g.doubleclick.net/pagead/id",
            "https://pubads.g.doubleclick.net/gampad/ads"
        ] {
            let range = NSRange(url.startIndex..<url.endIndex, in: url)
            #expect(dcRegex.firstMatch(in: url, range: range) != nil, "Expected \(url) to match")
        }

        // Compile via real WKContentRuleListStore
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-p1-rulelist-v3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = try #require(WKContentRuleListStore(url: tempDir))
        let compiled = try await store.compileContentRuleList(
            forIdentifier: YouTubeAdBlockRules.ruleListIdentifier,
            encodedContentRuleList: YouTubeAdBlockRules.contentRuleListJSON
        )
        #expect(compiled?.identifier == "app.vela.youtube-adblock.v3")
    }

    // MARK: - P1-18 & P1-20: SSAP seek, preAdState restore, mute/rate sync, pre-roll guard, frozen pruneNode, Promise memoization

    private func makeMockDOMAdBlockContext() throws -> JSContext {
        let ctx = try #require(JSContext())
        ctx.exceptionHandler = { _, exception in
            Issue.record("Unexpected JS exception: \(String(describing: exception))")
        }
        ctx.evaluateScript("""
        var window = this;
        window.location = { protocol: 'https:', hostname: 'www.youtube.com', pathname: '/watch', search: '?v=abc' };
        window.__velaExplicitlyPaused = false;
        window.__velaPageSuperseded = false;
        window.__tickFallback = null;
        function setInterval(fn, ms) {
          window.__tickFallback = fn;
          return 1;
        }
        function makeClassList(initial) {
          var set = new Set(initial || []);
          return {
            contains: function(name) { return set.has(name); },
            add: function(name) { set.add(name); },
            remove: function(name) { set.delete(name); }
          };
        }
        var mockVideo = {
          muted: false,
          playbackRate: 1.0,
          duration: 600,
          currentTime: 30,
          paused: false,
          ended: false,
          playCalls: 0,
          play: function() {
            this.playCalls += 1;
            this.paused = false;
            return Promise.resolve();
          }
        };
        var mockPlayer = {
          classList: makeClassList([]),
          statsDebugInfo: '',
          progressDuration: 15,
          mutedState: false,
          rateState: 1.0,
          playerState: 1,
          seekCalls: [],
          muteCalls: 0,
          unMuteCalls: 0,
          rateCalls: [],
          getStatsForNerds: function() { return { debug_info: this.statsDebugInfo }; },
          getProgressState: function() { return { duration: this.progressDuration }; },
          seekTo: function(sec, allowSeekAhead) { this.seekCalls.push({ sec: sec, allowSeekAhead: allowSeekAhead }); },
          isMuted: function() { return this.mutedState; },
          mute: function() { this.muteCalls += 1; this.mutedState = true; mockVideo.muted = true; },
          unMute: function() { this.unMuteCalls += 1; this.mutedState = false; mockVideo.muted = false; },
          getPlaybackRate: function() { return this.rateState; },
          setPlaybackRate: function(r) { this.rateCalls.push(r); this.rateState = r; mockVideo.playbackRate = r; },
          getPlayerState: function() { return this.playerState; },
          querySelector: function(sel) {
            if (sel === 'video.html5-main-video' || sel === 'video') return mockVideo;
            return null;
          }
        };
        var document = {
          readyState: 'complete',
          documentElement: {},
          getElementById: function(id) { return id === 'movie_player' ? mockPlayer : null; },
          querySelectorAll: function() { return []; },
          querySelector: function() { return null; },
          addEventListener: function() {}
        };
        """)
        ctx.evaluateScript(YouTubeAdBlockRules.adBlockUserScript)
        return ctx
    }

    @Test("P1-18: SSAP seeks only via player.seekTo(progress.duration, true) without skipping stitched video to end")
    func ssapUsesPlayerSeekToOnly() throws {
        let ctx = try makeMockDOMAdBlockContext()
        ctx.evaluateScript("""
        mockPlayer.statsDebugInfo = 'SSAP, AD_BREAK';
        mockPlayer.classList.add('ad-showing');
        mockPlayer.progressDuration = 15;
        mockVideo.duration = 600;
        mockVideo.currentTime = 42;
        mockVideo.playbackRate = 1.25;
        mockPlayer.rateState = 1.25;
        window.__tickFallback();
        """)

        let during = ctx.evaluateScript("""
        ({
          seekCount: mockPlayer.seekCalls.length,
          seekTarget: mockPlayer.seekCalls.length ? mockPlayer.seekCalls[0].sec : -1,
          seekAllowAhead: mockPlayer.seekCalls.length ? mockPlayer.seekCalls[0].allowSeekAhead : false,
          videoCurrentTime: mockVideo.currentTime,
          videoRate: mockVideo.playbackRate,
          videoMuted: mockVideo.muted,
          muteCalls: mockPlayer.muteCalls
        })
        """)?.toDictionary()

        #expect(during?["seekCount"] as? Int == 1)
        #expect(during?["seekTarget"] as? Double == 15)
        #expect(during?["seekAllowAhead"] as? Bool == true)
        #expect(during?["videoCurrentTime"] as? Double == 42)
        #expect(during?["videoRate"] as? Double == 1.25)
        #expect(during?["videoMuted"] as? Bool == true)
        #expect((during?["muteCalls"] as? Int ?? 0) >= 1)

        // When SSAP ad ends, mute & rate restore cleanly through player API
        ctx.evaluateScript("""
        mockPlayer.statsDebugInfo = '';
        mockPlayer.classList.remove('ad-showing');
        window.__tickFallback();
        """)
        let after = ctx.evaluateScript("""
        ({
          videoMuted: mockVideo.muted,
          playerMuted: mockPlayer.mutedState,
          unMuteCalls: mockPlayer.unMuteCalls,
          videoRate: mockVideo.playbackRate,
          lastRateCall: mockPlayer.rateCalls.length ? mockPlayer.rateCalls[mockPlayer.rateCalls.length - 1] : -1
        })
        """)?.toDictionary()
        #expect(after?["videoMuted"] as? Bool == false)
        #expect(after?["playerMuted"] as? Bool == false)
        #expect((after?["unMuteCalls"] as? Int ?? 0) >= 1)
        #expect(after?["videoRate"] as? Double == 1.25)
        #expect(after?["lastRateCall"] as? Double == 1.25)
    }

    @Test("P1-18: Disabling AdBlock mid-ad restores active preAdState instead of leaving video muted/sped-up")
    func disablingAdBlockMidAdRestoresPreAdState() throws {
        let ctx = try makeMockDOMAdBlockContext()
        ctx.evaluateScript("""
        mockPlayer.classList.add('ad-showing');
        mockPlayer.mutedState = false;
        mockVideo.muted = false;
        mockPlayer.rateState = 1.5;
        mockVideo.playbackRate = 1.5;
        mockVideo.duration = NaN; // trigger 16x fallback rate
        window.__tickFallback();
        """)
        #expect(ctx.evaluateScript("mockVideo.muted")?.toBool() == true)
        #expect(ctx.evaluateScript("mockVideo.playbackRate")?.toDouble() == 16)

        // Disable AdBlock while ad-showing is still active
        ctx.evaluateScript("""
        window.__velaAdBlockEnabled = false;
        window.__tickFallback();
        """)
        let restored = ctx.evaluateScript("""
        ({
          videoMuted: mockVideo.muted,
          playerMuted: mockPlayer.mutedState,
          videoRate: mockVideo.playbackRate,
          playerRate: mockPlayer.rateState
        })
        """)?.toDictionary()
        #expect(restored?["videoMuted"] as? Bool == false)
        #expect(restored?["playerMuted"] as? Bool == false)
        #expect(restored?["videoRate"] as? Double == 1.5)
        #expect(restored?["playerRate"] as? Double == 1.5)
    }

    @Test("P1-18: Pre-roll transient paused state does not stall autoplay, while explicit/mid-roll pause is respected")
    func preRollWasPausedGuard() throws {
        // 1. Pre-roll at currentTime == 0 with transient paused == true & playerState == -1 (unstarted) resumes
        let preRollCtx = try makeMockDOMAdBlockContext()
        preRollCtx.evaluateScript("""
        mockPlayer.classList.add('ad-showing');
        mockPlayer.playerState = -1;
        mockVideo.currentTime = 0;
        mockVideo.duration = 10;
        mockVideo.paused = true;
        window.__velaExplicitlyPaused = false;
        window.__tickFallback();

        mockPlayer.classList.remove('ad-showing');
        mockVideo.paused = true;
        window.__tickFallback();
        """)
        #expect(preRollCtx.evaluateScript("mockVideo.playCalls")?.toInt32() == 1)

        // 2. Mid-roll where user had paused (currentTime > 0, paused == true) must NOT resume
        let midRollPausedCtx = try makeMockDOMAdBlockContext()
        midRollPausedCtx.evaluateScript("""
        mockPlayer.classList.add('ad-showing');
        mockPlayer.playerState = 2;
        mockVideo.currentTime = 55;
        mockVideo.duration = 100;
        mockVideo.paused = true;
        window.__velaExplicitlyPaused = false;
        window.__tickFallback();

        mockPlayer.classList.remove('ad-showing');
        mockVideo.paused = true;
        window.__tickFallback();
        """)
        #expect(midRollPausedCtx.evaluateScript("mockVideo.playCalls")?.toInt32() == 0)

        // 3. Explicitly paused pre-roll must NOT resume
        let explicitPausedCtx = try makeMockDOMAdBlockContext()
        explicitPausedCtx.evaluateScript("""
        mockPlayer.classList.add('ad-showing');
        mockPlayer.playerState = -1;
        mockVideo.currentTime = 0;
        mockVideo.duration = 10;
        mockVideo.paused = true;
        window.__velaExplicitlyPaused = true;
        window.__tickFallback();

        mockPlayer.classList.remove('ad-showing');
        mockVideo.paused = true;
        window.__tickFallback();
        """)
        #expect(explicitPausedCtx.evaluateScript("mockVideo.playCalls")?.toInt32() == 0)
    }

    @Test("P1-20: pruneNode survives frozen/sealed objects and Promise.prototype.then memoizes callback checks without Proxy")
    func pruneNodeFrozenSafetyAndPromiseThenMemoization() throws {
        let ctx = try #require(JSContext())
        ctx.exceptionHandler = { _, exception in
            Issue.record("Unexpected JS exception: \(String(describing: exception))")
        }
        ctx.evaluateScript("""
        var window = this;
        window.location = { protocol: 'https:', hostname: 'www.youtube.com', pathname: '/watch', search: '?v=abc' };
        var toStringCalls = 0;
        var nativeFnToString = Function.prototype.toString;
        Function.prototype.toString = function() {
          toStringCalls += 1;
          return nativeFnToString.call(this);
        };
        """)
        ctx.evaluateScript(YouTubeAdBlockRules.adBlockUserScript)

        // Frozen objects & arrays must not throw in strict mode and mutable siblings must still be pruned
        let frozenCheck = ctx.evaluateScript("""
        (function() {
          var frozenChild = Object.freeze({ adPlacements: [1], playerAds: [2] });
          var frozenArray = Object.freeze([{ adSlotRenderer: { id: 'x' } }]);
          var mutableChild = { adPlacements: [9], videoDetails: { videoId: 'ok' } };
          window.ytInitialPlayerResponse = {
            adSlots: [3],
            response: frozenChild,
            items: frozenArray,
            playerResponse: mutableChild
          };
          var r = window.ytInitialPlayerResponse;
          return {
            rootAdSlotsPruned: !('adSlots' in r),
            mutableChildPruned: !('adPlacements' in r.playerResponse),
            mutableVideoId: r.playerResponse.videoDetails.videoId
          };
        })();
        """)?.toDictionary()
        #expect(frozenCheck?["rootAdSlotsPruned"] as? Bool == true)
        #expect(frozenCheck?["mutableChildPruned"] as? Bool == true)
        #expect(frozenCheck?["mutableVideoId"] as? String == "ok")

        // Repeated callback in Promise.prototype.then only calls Function.prototype.toString once
        let memoCheck = ctx.evaluateScript("""
        (function() {
          toStringCalls = 0;
          var hotCallback = function(v) { return v + 1; };
          var abnormalityFired = false;
          var abnormalityCb = function() { /* onAbnormalityDetected */ abnormalityFired = true; };
          for (var i = 0; i < 100; i++) {
            Promise.resolve(i).then(hotCallback);
          }
          var callsAfterHot = toStringCalls;
          for (var j = 0; j < 20; j++) {
            Promise.resolve().then(abnormalityCb);
          }
          var callsAfterAbnormality = toStringCalls;
          return {
            callsAfterHot: callsAfterHot,
            callsAfterAbnormality: callsAfterAbnormality,
            abnormalityFired: abnormalityFired
          };
        })();
        """)?.toDictionary()
        #expect(memoCheck?["callsAfterHot"] as? Int == 1)
        #expect(memoCheck?["callsAfterAbnormality"] as? Int == 2)
        #expect(memoCheck?["abnormalityFired"] as? Bool == false)
    }

    // MARK: - P1-24: PictureInPictureWindowController clamping, screen observer, hoverBar hiding & top-edge resize

    @Test("P1-24: PiP frame clamping pulls off-screen frames into visible screen and preserves on-screen secondary frames")
    func pipClampedFrameLogic() {
        let mainScreen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let secondaryScreen = NSRect(x: 1440, y: 0, width: 1920, height: 1080)

        // Already visible on secondary display stays unchanged
        let onSecondary = NSRect(x: 2000, y: 200, width: 480, height: 270)
        #expect(PictureInPictureWindowController.clampedFrame(onSecondary, within: [mainScreen, secondaryScreen]) == onSecondary)

        // After external monitor disconnects, frame is clamped back into mainScreen
        let clampedAfterDisconnect = PictureInPictureWindowController.clampedFrame(onSecondary, within: [mainScreen])
        #expect(mainScreen.contains(clampedAfterDisconnect))
        #expect(clampedAfterDisconnect.size == NSSize(width: 480, height: 270))
        #expect(clampedAfterDisconnect.maxX <= mainScreen.maxX)

        // Completely off-screen negative coordinates clamp cleanly inside visible bounds
        let farNegative = NSRect(x: -2000, y: -1500, width: 480, height: 270)
        let clampedNegative = PictureInPictureWindowController.clampedFrame(farNegative, within: [mainScreen])
        #expect(clampedNegative == NSRect(x: 0, y: 0, width: 480, height: 270))

        // Oversized panel scales down to fit smaller visible screen
        let tinyScreen = NSRect(x: 0, y: 0, width: 320, height: 200)
        let largePanel = NSRect(x: 100, y: 100, width: 640, height: 360)
        let scaled = PictureInPictureWindowController.clampedFrame(largePanel, within: [tinyScreen])
        #expect(tinyScreen.contains(scaled))
        #expect(scaled.width <= tinyScreen.width)
        #expect(scaled.height <= tinyScreen.height)
    }

    @Test("P1-24: PiP controller clamps on show and screen-parameter changes, hides hoverBar when invisible, and leaves top resize edge pass-through")
    func pipControllerClampingHoverBarAndTopResizeEdge() throws {
        let _ = NSApplication.shared
        let screenVisible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1280, height: 800)

        let controller = PictureInPictureWindowController()
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 270), configuration: WKWebViewConfiguration())
        controller.show(webView: webView, title: "PiP Clamp Test")
        defer { controller.hide() }

        let panel = try #require(controller.activePanel)
        panel.contentView?.layoutSubtreeIfNeeded()

        // 1. hoverBar starts hidden when invisible
        #expect(controller.isHoverBarHidden == true)

        // 2. Showing after moving panel far off-screen clamps it back into visible bounds
        controller.hide()
        panel.setFrame(NSRect(x: 50_000, y: 50_000, width: 480, height: 270), display: false)
        controller.show(webView: webView, title: "PiP Reopen")
        #expect(screenVisible.intersects(panel.frame))
        #expect(panel.frame.origin.x < 50_000)

        // 3. Screen parameter notification clamps off-screen panel back
        panel.setFrame(NSRect(x: -50_000, y: -50_000, width: 480, height: 270), display: false)
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        #expect(screenVisible.intersects(panel.frame))
        #expect(panel.frame.origin.x > -50_000)

        // 4. hoverBar hitTest passes through top resize edge even when visible, while buttons remain clickable
        controller.setHoverControlsVisibleForTesting(true, animated: false)
        #expect(controller.isHoverBarHidden == false)
        let hoverBar = try #require(controller.hoverBarView)
        panel.contentView?.layoutSubtreeIfNeeded()

        // Top-most 2pt edge of the panel (in contentView coordinates) must NOT be captured by hoverBar
        let topEdgePoint = NSPoint(x: hoverBar.frame.midX, y: hoverBar.frame.maxY - 2)
        #expect(hoverBar.hitTest(topEdgePoint) == nil)

        // Center of hoverBar below top resize band IS draggable
        let dragPoint = NSPoint(x: hoverBar.frame.midX, y: hoverBar.frame.minY + 10)
        #expect(hoverBar.hitTest(dragPoint) === hoverBar)

        // hide() resets hoverBar immediately to hidden
        controller.hide()
        #expect(controller.isHoverBarHidden == true)
        #expect(hoverBar.alphaValue == 0)
    }

    // MARK: - P1-24: PlayerWKWebView event handling (Control-click, popup rects, fullscreen, double-click order)

    @Test("P1-24: PlayerWKWebView passes through Control-clicks, popup menu rects, fullscreen events, and preserves double-click order")
    func playerWebViewPipEventHandlingFixes() throws {
        let _ = NSApplication.shared
        let window = RecordingEventWindow(
            contentRect: NSRect(x: 100, y: 100, width: 480, height: 270),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        try #require(window.windowNumber > 0)

        let container = PlayerContainerNSView(frame: NSRect(x: 0, y: 0, width: 480, height: 270))
        let webView = PlayerWKWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 270), configuration: WKWebViewConfiguration())
        window.contentView = container
        container.attach(webView: webView)
        container.layoutSubtreeIfNeeded()
        webView.isInPictureInPicture = true

        var dragCount = 0
        webView.onPerformWindowDrag = { _, _ in dragCount += 1 }

        func makeMouseEvent(
            _ type: NSEvent.EventType,
            point: NSPoint,
            modifiers: NSEvent.ModifierFlags = [],
            timestamp: TimeInterval,
            eventNumber: Int,
            clickCount: Int = 1
        ) throws -> NSEvent {
            try #require(
                NSEvent.mouseEvent(
                    with: type,
                    location: point,
                    modifierFlags: modifiers,
                    timestamp: timestamp,
                    windowNumber: window.windowNumber,
                    context: nil,
                    eventNumber: eventNumber,
                    clickCount: clickCount,
                    pressure: type == .leftMouseUp ? 0 : 1
                )
            )
        }

        // 1. Control-click passes straight through without intercepting or dragging
        let ctrlDown = try makeMouseEvent(.leftMouseDown, point: NSPoint(x: 240, y: 150), modifiers: [.control], timestamp: 1.0, eventNumber: 1)
        let ctrlDrag = try makeMouseEvent(.leftMouseDragged, point: NSPoint(x: 260, y: 150), modifiers: [.control], timestamp: 1.05, eventNumber: 1)
        let ctrlUp = try makeMouseEvent(.leftMouseUp, point: NSPoint(x: 260, y: 150), modifiers: [.control], timestamp: 1.1, eventNumber: 1)
        #expect(webView.handleLocalEvent(ctrlDown) === ctrlDown)
        #expect(webView.handleLocalEvent(ctrlDrag) === ctrlDrag)
        #expect(webView.handleLocalEvent(ctrlUp) === ctrlUp)
        #expect(dragCount == 0)

        // 2. Click and drag inside open popup menu (scrollableMenuRects) passes through without dragging window
        // CSS viewport y = 120 corresponds to local y = 270 - 120 = 150 in unflipped coordinates (or y = 120 if flipped)
        webView.scrollableMenuRects = [CGRect(x: 200, y: 80, width: 160, height: 120)]
        let menuLocalY: CGFloat = webView.isFlipped ? 120 : (270 - 120)
        let menuWindowPoint = webView.convert(NSPoint(x: 240, y: menuLocalY), to: nil)
        let menuDown = try makeMouseEvent(.leftMouseDown, point: menuWindowPoint, timestamp: 2.0, eventNumber: 2)
        let menuDrag = try makeMouseEvent(.leftMouseDragged, point: NSPoint(x: menuWindowPoint.x + 20, y: menuWindowPoint.y), timestamp: 2.05, eventNumber: 2)
        let menuUp = try makeMouseEvent(.leftMouseUp, point: NSPoint(x: menuWindowPoint.x + 20, y: menuWindowPoint.y), timestamp: 2.1, eventNumber: 2)
        #expect(webView.handleLocalEvent(menuDown) === menuDown)
        #expect(webView.handleLocalEvent(menuDrag) === menuDrag)
        #expect(webView.handleLocalEvent(menuUp) === menuUp)
        #expect(dragCount == 0)
        webView.scrollableMenuRects = []

        // 3. Double-click preserves exact synchronous ordering: Click 1 Down/Up delivered BEFORE Click 2 Down/Up
        window.sentEvents.removeAll()
        let c1Down = try makeMouseEvent(.leftMouseDown, point: NSPoint(x: 240, y: 150), timestamp: 10.0, eventNumber: 10, clickCount: 1)
        let c1Up = try makeMouseEvent(.leftMouseUp, point: NSPoint(x: 240, y: 150), timestamp: 10.05, eventNumber: 10, clickCount: 1)
        let c2Down = try makeMouseEvent(.leftMouseDown, point: NSPoint(x: 240, y: 150), timestamp: 10.10, eventNumber: 11, clickCount: 2)
        let c2Up = try makeMouseEvent(.leftMouseUp, point: NSPoint(x: 240, y: 150), timestamp: 10.14, eventNumber: 11, clickCount: 2)

        #expect(webView.handleLocalEvent(c1Down) == nil)
        #expect(window.sentEvents.isEmpty)
        #expect(webView.handleLocalEvent(c1Up) == nil)
        // Synchronously replayed right on c1Up!
        try #require(window.sentEvents.count == 2)
        #expect(window.sentEvents[0] === c1Down)
        #expect(window.sentEvents[1] === c1Up)

        // Click 2 passes straight through and arrives strictly AFTER Click 1
        let passedC2Down = try #require(webView.handleLocalEvent(c2Down))
        #expect(passedC2Down === c2Down)
        window.sendEvent(passedC2Down)
        let passedC2Up = try #require(webView.handleLocalEvent(c2Up))
        #expect(passedC2Up === c2Up)
        window.sendEvent(passedC2Up)

        try #require(window.sentEvents.count == 4)
        #expect(window.sentEvents[0] === c1Down)
        #expect(window.sentEvents[1] === c1Up)
        #expect(window.sentEvents[2] === c2Down)
        #expect(window.sentEvents[3] === c2Up)

        // 4. Fullscreen window stops intercepting events
        let fsWindow = RecordingEventWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 270),
            styleMask: [.titled, .resizable, .fullScreen],
            backing: .buffered,
            defer: false
        )
        try #require(fsWindow.windowNumber > 0)
        let fsContainer = PlayerContainerNSView(frame: NSRect(x: 0, y: 0, width: 480, height: 270))
        let fsWebView = PlayerWKWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 270), configuration: WKWebViewConfiguration())
        fsWindow.contentView = fsContainer
        fsContainer.attach(webView: fsWebView)
        fsContainer.layoutSubtreeIfNeeded()
        fsWebView.isInPictureInPicture = true

        let fsDown = try #require(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: NSPoint(x: 240, y: 150),
                modifierFlags: [],
                timestamp: 20.0,
                windowNumber: fsWindow.windowNumber,
                context: nil,
                eventNumber: 20,
                clickCount: 1,
                pressure: 1
            )
        )
        #expect(fsWebView.handleLocalEvent(fsDown) === fsDown)
    }
}
