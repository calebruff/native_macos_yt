import CryptoKit
import Darwin
import Foundation
import JavaScriptCore
import Testing
import WebKit
@testable import VelaCore
@testable import VelaPlayback
@testable import VelaState

@Suite("P1 Wave 2 Updater & Playback Fixes")
@MainActor
struct P1UpdaterAndPlaybackWave2Tests {

    // MARK: - P1-19: checkEmbedError avoids document.body.innerText; MutationObserver scoped & cleaned up

    @Test("P1-19: checkEmbedError never reads document.body.innerText, scopes observer to #movie_player, and tears down cleanly")
    func embedErrorAvoidsBodyInnerTextAndObserverTeardown() throws {
        let ctx = try #require(JSContext())
        ctx.exceptionHandler = { _, exception in
            Issue.record("Unexpected JS exception: \(String(describing: exception))")
        }
        ctx.evaluateScript("""
        var window = this;
        var posted = [];
        var innerTextReads = 0;
        var observedTargets = [];
        var disconnectedCount = 0;
        var clearedIntervals = [];
        var clearedTimeouts = [];
        var nextTimerId = 100;
        var location = { protocol: 'https:', hostname: 'www.youtube.com', pathname: '/embed/abc12345678', search: '' };
        var webkit = { messageHandlers: { velaPlayer: { postMessage: function(m) { posted.push(m); } } } };
        function setTimeout(fn, ms) { return ++nextTimerId; }
        function clearTimeout(id) { clearedTimeouts.push(id); }
        function setInterval(fn, ms) { return ++nextTimerId; }
        function clearInterval(id) { clearedIntervals.push(id); }
        function addEventListener() {}
        function dispatchEvent() {}
        function Event() {}
        function MutationObserver(cb) {
          this.observe = function(target, opts) { observedTargets.push({ target: target, opts: opts }); };
          this.disconnect = function() { disconnectedCount += 1; };
        }
        var errOverlay = null;
        var videoEl = {
          currentTime: 0, duration: 100, muted: false, playbackRate: 1, paused: true, ended: false,
          seeking: false, readyState: 4, dataset: {},
          play: function() { return Promise.resolve(); },
          pause: function() {},
          addEventListener: function() {}
        };
        var playerEl = {
          id: 'movie_player',
          classList: { contains: function() { return false; } },
          querySelector: function() { return videoEl; },
          querySelectorAll: function() { return []; },
          getVideoData: function() { return { video_id: 'abc12345678', title: 'Error code: 150 tutorial', author: 'Test' }; }
        };
        var bodyEl = {};
        Object.defineProperty(bodyEl, 'innerText', {
          get: function() {
            innerTextReads += 1;
            return 'Error code: 150';
          }
        });
        var document = {
          body: bodyEl,
          head: { appendChild: function() {} },
          documentElement: { appendChild: function() {} },
          visibilityState: 'visible',
          addEventListener: function() {},
          createElement: function() { return { id: '', textContent: '' }; },
          getElementById: function(id) { return id === 'movie_player' ? playerEl : null; },
          querySelector: function(sel) {
            if (sel === '.ytp-error .ytp-error-content-wrap' || sel === '.ytp-error') return errOverlay;
            if (sel.indexOf('video') !== -1) return videoEl;
            return null;
          },
          querySelectorAll: function() { return []; }
        };
        """)
        ctx.evaluateScript(YouTubeEmbedPlayerEngine.playerBridgeUserScript)

        // Body text alone must never be read or trigger embedBlocked
        #expect(ctx.evaluateScript("innerTextReads")?.toInt32() == 0)
        #expect(ctx.evaluateScript("posted.filter(function(m){return m.type==='embedBlocked';}).length")?.toInt32() == 0)

        // Observer must target #movie_player with attributeFilter ['class', 'style']
        let obsCheck = ctx.evaluateScript("""
        (function() {
          var last = observedTargets[observedTargets.length - 1];
          return {
            targetsPlayer: !!(last && last.target === playerEl),
            filter: (last && last.opts && last.opts.attributeFilter) ? last.opts.attributeFilter.join(',') : ''
          };
        })();
        """)?.toDictionary()
        #expect(obsCheck?["targetsPlayer"] as? Bool == true)
        #expect(obsCheck?["filter"] as? String == "class,style")

        // Visible .ytp-error overlay triggers embedBlocked via textContent without touching body.innerText
        ctx.evaluateScript("""
        errOverlay = { offsetParent: {}, style: { display: 'block' }, textContent: 'Video unavailable' };
        window.velaStop();
        """)
        #expect(ctx.evaluateScript("innerTextReads")?.toInt32() == 0)
        #expect((ctx.evaluateScript("disconnectedCount")?.toInt32() ?? 0) >= 1)
        #expect((ctx.evaluateScript("clearedIntervals.length")?.toInt32() ?? 0) >= 2)
    }

    // MARK: - P1-21: kickStartPlayback(forceWake) resumes even after userInteracted

    @Test("P1-21: kickStartPlayback(forceWake) setTimeout callbacks honor forceWake after prior user interaction")
    func kickStartForceWakeResumesAfterUserInteraction() throws {
        let ctx = try #require(JSContext())
        ctx.exceptionHandler = { _, exception in
            Issue.record("Unexpected JS exception: \(String(describing: exception))")
        }
        ctx.evaluateScript("""
        var window = this;
        var timers = [];
        var docListeners = {};
        var pauseCalls = 0;
        var playCalls = 0;
        var location = { protocol: 'https:', hostname: 'www.youtube.com', pathname: '/watch', search: '?v=abc12345678' };
        var webkit = { messageHandlers: { velaPlayer: { postMessage: function() {} } } };
        function setTimeout(fn, ms) { timers.push(fn); return timers.length; }
        function clearTimeout() {}
        function setInterval() { return 1; }
        function clearInterval() {}
        function addEventListener() {}
        function dispatchEvent() {}
        function Event() {}
        function MutationObserver() { this.observe = function() {}; this.disconnect = function() {}; }
        var videoEl = {
          currentTime: 10, duration: 100, muted: false, playbackRate: 1, paused: true, ended: false,
          seeking: false, readyState: 4, dataset: {},
          play: function() { return Promise.resolve(); },
          pause: function() { this.paused = true; },
          addEventListener: function() {}
        };
        var playerEl = {
          classList: { contains: function() { return false; } },
          getPlayerState: function() { return 1; },
          pauseVideo: function() { pauseCalls += 1; },
          playVideo: function() { playCalls += 1; videoEl.paused = false; },
          querySelector: function() { return videoEl; },
          querySelectorAll: function() { return []; },
          getVideoData: function() { return { video_id: 'abc12345678', title: 'T', author: 'A' }; }
        };
        var document = {
          head: { appendChild: function() {} },
          documentElement: { appendChild: function() {} },
          visibilityState: 'visible',
          addEventListener: function(name, fn) { docListeners[name] = fn; },
          createElement: function() { return { id: '', textContent: '' }; },
          getElementById: function(id) { return id === 'movie_player' ? playerEl : null; },
          querySelector: function(sel) { return sel.indexOf('video') !== -1 ? videoEl : null; },
          querySelectorAll: function() { return []; }
        };
        """)
        ctx.evaluateScript(YouTubeEmbedPlayerEngine.playerBridgeUserScript)

        // Simulate prior trusted interaction (sets userInteracted = true)
        ctx.evaluateScript("""
        timers = [];
        docListeners['pointerdown']({ isTrusted: true });
        window.velaWakePlayback();
        // Flush nested setTimeout callbacks (160ms -> pauseVideo -> 80ms -> playVideo)
        while (timers.length > 0) {
          var next = timers.shift();
          next();
        }
        """)
        #expect(ctx.evaluateScript("pauseCalls")?.toInt32() == 1)
        #expect(ctx.evaluateScript("playCalls")?.toInt32() == 1)
        #expect(ctx.evaluateScript("videoEl.paused")?.toBool() == false)
    }

    // MARK: - P1-22 & P1-23: Rate 1.0 override, transient time:0 guard, prepareReload, load fast-path, process termination

    @Test("P1-22: 1.0x rate overrides 2.0x sessionStorage, transient time:0 preserves resumePosition, mode switches & fast-path update pending state")
    func playbackSessionSettingsAndFastPathFixes() {
        let engine = YouTubeEmbedPlayerEngine()
        engine.setAdBlockEnabled(false)
        defer { engine.stop() }

        // 1. Load at 120s with rate 1.0x; transient time:0 & sessionStorage 2.0x must not clobber resumePosition or rate
        engine.load(
            videoId: "vid_p122_01",
            title: "Test",
            channelName: "Chan",
            startSeconds: 120,
            playbackRate: 1.0,
            isMuted: false,
            preferredMode: .minimalFallback
        )
        #expect(engine.currentTime == 120)

        engine.handlePlayerEvent(type: "ready", duration: 600, time: 0, rate: 2.0)
        #expect(engine.currentTime == 120)
        #expect(engine.playbackRate == 2.0)

        engine.handlePlayerEvent(type: "state", time: 0, stateCode: 1)
        #expect(engine.state == .playing)
        #expect(engine.currentTime == 120)
        #expect(engine.playbackRate == 1.0) // 1.0x overrode sessionStorage 2.0x!

        // Advancing time past 1s updates currentTime normally
        engine.handlePlayerEvent(type: "timeUpdate", time: 135)
        #expect(engine.currentTime == 135)

        // 2. Mode switches preserve position, rate, and muted state via prepareReload
        engine.setPlaybackRate(1.5)
        engine.setMuted(true)
        engine.switchToEmbedMode()
        #expect(engine.mode == .embed)
        #expect(engine.state == .loading)
        #expect(engine.currentTime == 135)
        #expect(engine.playbackRate == 1.5)
        #expect(engine.isMuted == true)

        // Transient time:0 right after switchToEmbedMode preserves 135
        engine.handlePlayerEvent(type: "ready", time: 0, muted: false, rate: 1.0)
        #expect(engine.currentTime == 135)
        engine.handlePlayerEvent(type: "state", time: 0, stateCode: 1)
        #expect(engine.playbackRate == 1.5)
        #expect(engine.isMuted == true)

        // 3. load() fast-path supports seeking explicitly back to 0 while playing
        engine.load(
            videoId: "vid_p122_01",
            title: "Test",
            channelName: "Chan",
            startSeconds: 0,
            playbackRate: 1.5,
            isMuted: true,
            preferredMode: .embed
        )
        #expect(engine.currentTime == 0)

        // 4. load() fast-path during .loading updates pending rate/muted/start
        engine.switchToMinimalFallback()
        #expect(engine.state == .loading)
        engine.load(
            videoId: "vid_p122_01",
            title: "Test",
            channelName: "Chan",
            startSeconds: 45,
            playbackRate: 1.75,
            isMuted: false,
            preferredMode: .minimalFallback
        )
        #expect(engine.currentTime == 45)
        engine.handlePlayerEvent(type: "ready", time: 0, muted: true, rate: 1.0)
        engine.handlePlayerEvent(type: "state", time: 0, stateCode: 1)
        #expect(engine.playbackRate == 1.75)
        #expect(engine.isMuted == false)
        #expect(engine.currentTime == 45)
    }

    @Test("P1-23: webViewWebContentProcessDidTerminate performs bounded position-preserving reloads then transitions to .error")
    func webContentProcessTerminationRecoveryAndErrorCap() {
        let engine = YouTubeEmbedPlayerEngine()
        engine.setAdBlockEnabled(false)
        let wv = engine.webView
        defer { engine.stop() }

        engine.load(
            videoId: "vid_crash_01",
            title: "Crash Recovery",
            channelName: "Chan",
            startSeconds: 80,
            playbackRate: 1.25,
            isMuted: false,
            preferredMode: .minimalFallback
        )
        engine.handlePlayerEvent(type: "state", time: 80, stateCode: 1)
        #expect(engine.state == .playing)

        // Crash #1 -> reloads preserving 80s & 1.25x
        engine.webViewWebContentProcessDidTerminate(wv)
        #expect(engine.state == .loading)
        #expect(engine.currentTime == 80)
        #expect(engine.playbackRate == 1.25)

        // Crash #2 -> reloads preserving 80s
        engine.webViewWebContentProcessDidTerminate(wv)
        #expect(engine.state == .loading)
        #expect(engine.currentTime == 80)

        // Crash #3 -> bounded retry cap exceeded -> .error
        engine.webViewWebContentProcessDidTerminate(wv)
        if case .error = engine.state {
            // expected
        } else {
            Issue.record("Expected .error after bounded WebContent crash retries, got \(engine.state)")
        }
    }

    // MARK: - P1-14: cancelDownload during .installing/.checking avoids deadlock and defers workDir cleanup

    private final class HangingService: AppUpdateService, @unchecked Sendable {
        let releasesPageURL = URL(string: "https://github.com/calebruff/native_macos_yt/releases")!
        private let release: AppReleaseInfo
        private let sha256: String

        init(release: AppReleaseInfo, sha256: String) {
            self.release = release
            self.sha256 = sha256
        }

        func fetchLatestRelease(includePrereleases: Bool) async throws -> AppReleaseInfo? { release }
        func fetchLatestReleaseLookup(includePrereleases: Bool) async throws -> AppReleaseLookup {
            try await Task.sleep(for: .seconds(10))
            return .release(release)
        }

        func downloadAsset(
            from url: URL,
            destinationDirectory: URL,
            filename: String,
            expectedBytes: Int64,
            onProgress: @escaping @Sendable (Double?) -> Void
        ) async throws -> (fileURL: URL, sha256Hex: String) {
            try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
            let file = destinationDirectory.appendingPathComponent(filename)
            try Data("dmg".utf8).write(to: file)
            return (file, sha256)
        }
    }

    private final class GatedInstaller: AppUpdateInstaller, @unchecked Sendable {
        private let lock = NSLock()
        private var enteredCont: CheckedContinuation<URL, Never>?
        private var enteredDir: URL?
        private var releaseCont: CheckedContinuation<Void, Never>?
        private var workDirExistedAtUnwind = false

        func waitForEnter() async -> URL {
            await withCheckedContinuation { cont in
                let existing: URL? = lock.withLock {
                    if let dir = enteredDir { return dir }
                    enteredCont = cont
                    return nil
                }
                if let existing { cont.resume(returning: existing) }
            }
        }

        func release() {
            let cont: CheckedContinuation<Void, Never>? = lock.withLock {
                let c = releaseCont
                releaseCont = nil
                return c
            }
            cont?.resume()
        }

        func didWorkDirExistAtUnwind() -> Bool {
            lock.withLock { workDirExistedAtUnwind }
        }

        func prepareReplacementBundle(
            downloadedFileURL: URL,
            workDirectoryURL: URL,
            expectedBundleIdentifier: String,
            expectedVersion: SemanticVersion,
            expectedTeamIdentifier: String?,
            hasVerifiedEd25519Signature: Bool
        ) async throws -> URL {
            let notify: CheckedContinuation<URL, Never>? = lock.withLock {
                enteredDir = workDirectoryURL
                let c = enteredCont
                enteredCont = nil
                return c
            }
            notify?.resume(returning: workDirectoryURL)

            await withCheckedContinuation { cont in
                lock.withLock { releaseCont = cont }
            }
            let stillExists = FileManager.default.fileExists(atPath: workDirectoryURL.path)
            lock.withLock { workDirExistedAtUnwind = stillExists }
            throw CancellationError()
        }

        func launchReplaceAndRelaunch(stagedAppURL: URL, targetAppURL: URL, workDirectoryURL: URL, currentPID: Int32) throws {}
    }

    @Test("P1-14: cancelDownload unblocks .checking and .installing and lets task defer clean workDir after unwind")
    func cancelDownloadUnblocksCheckingAndInstallingWithoutMidExtractionDelete() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let pubB64 = key.publicKey.rawRepresentation.base64EncodedString()
        let sha = String(repeating: "a", count: 64)
        let sig = try key.signature(for: GitHubReleaseUpdateClient.ed25519SignaturePayload(sha256Hex: sha)).base64EncodedString()
        let release = AppReleaseInfo(
            tagName: "v0.9.0",
            version: try #require(SemanticVersion("0.9.0")),
            title: "Vela 0.9.0",
            notes: "",
            isPrerelease: false,
            publishedAt: Date(),
            htmlURL: URL(string: "https://github.com/calebruff/native_macos_yt/releases/tag/v0.9.0")!,
            assetName: "Vela-0.9.0.dmg",
            assetDownloadURL: URL(string: "https://github.com/calebruff/native_macos_yt/releases/download/v0.9.0/Vela-0.9.0.dmg")!,
            assetSizeBytes: 100,
            expectedSHA256: sha,
            expectedEd25519Signature: sig
        )

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vela-p114-\(UUID().uuidString)", isDirectory: true)
        let appURL = root.appendingPathComponent("Vela.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Cancel while .checking transitions to .idle
        let checkingManager = AppUpdateManager(
            service: HangingService(release: release, sha256: sha),
            installer: GatedInstaller(),
            currentVersion: "0.4.4",
            bundleIdentifier: "app.vela.macos",
            pinnedUpdatePublicKeyBase64: pubB64,
            targetAppURLProvider: { appURL },
            terminateApp: {}
        )
        checkingManager.checkForUpdates(presentSheet: false)
        #expect(checkingManager.state == .checking)
        checkingManager.cancelDownload()
        #expect(checkingManager.state == .idle)

        // 2. Cancel while .installing transitions to .available(release) AND keeps workDir until unwind defer runs
        final class InstantLookupService: AppUpdateService, @unchecked Sendable {
            let releasesPageURL = URL(string: "https://github.com/calebruff/native_macos_yt/releases")!
            let release: AppReleaseInfo
            let sha256: String
            init(release: AppReleaseInfo, sha256: String) { self.release = release; self.sha256 = sha256 }
            func fetchLatestRelease(includePrereleases: Bool) async throws -> AppReleaseInfo? { release }
            func fetchLatestReleaseLookup(includePrereleases: Bool) async throws -> AppReleaseLookup { .release(release) }
            func downloadAsset(
                from url: URL,
                destinationDirectory: URL,
                filename: String,
                expectedBytes: Int64,
                onProgress: @escaping @Sendable (Double?) -> Void
            ) async throws -> (fileURL: URL, sha256Hex: String) {
                try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
                let file = destinationDirectory.appendingPathComponent(filename)
                try Data("dmg".utf8).write(to: file)
                return (file, sha256)
            }
        }

        let installer = GatedInstaller()
        let manager = AppUpdateManager(
            service: InstantLookupService(release: release, sha256: sha),
            installer: installer,
            currentVersion: "0.4.4",
            bundleIdentifier: "app.vela.macos",
            pinnedUpdatePublicKeyBase64: pubB64,
            targetAppURLProvider: { appURL },
            terminateApp: {}
        )
        manager.checkForUpdates(presentSheet: false)
        await manager.waitUntilIdle()
        #expect(manager.state == .available(release))

        manager.downloadAndInstallUpdate()
        let workDir = await installer.waitForEnter()
        if case .installing = manager.state {} else {
            Issue.record("Expected .installing state, got \(manager.state)")
        }

        // Cancel while .installing: state must unblock immediately AND workDir must still exist until installer unwinds
        manager.cancelDownload()
        #expect(manager.state == .available(release))
        #expect(manager.isBusy == false)
        #expect(FileManager.default.fileExists(atPath: workDir.path))

        installer.release()
        for _ in 0..<100 where FileManager.default.fileExists(atPath: workDir.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(installer.didWorkDirExistAtUnwind() == true)
        #expect(!FileManager.default.fileExists(atPath: workDir.path))
    }

    // MARK: - P1-15 & P1-16: LAUNCH_TICKS=250, no createDirectory on marker, rollback relaunch, SIGTERM defer, setsid detach

    @Test("P1-15 & P1-16: Script uses LAUNCH_TICKS=250, defers SIGTERM during swap, relaunches on rollback, marker requires existing dir, helper runs detached")
    func updaterScriptHardeningRollbackRelaunchAndDetachedSpawn() async throws {
        let prodScript = DefaultAppUpdateInstaller.makeApplyUpdateScript()
        #expect(prodScript.contains("LAUNCH_TICKS=250"))
        #expect(prodScript.contains("trap 'handle_term' TERM"))
        #expect(prodScript.contains("IN_SWAP=1"))
        #expect(prodScript.contains("terminate_unverified_target"))
        #expect(prodScript.contains("relaunch_existing_target"))
        #expect(prodScript.contains("/usr/bin/open -n \"$TARGET_APP\""))

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-p115-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. writeUpdateLaunchMarkerIfRequested must NOT create non-existent parent directory
        let missingDir = root.appendingPathComponent("does-not-exist", isDirectory: true)
        let missingMarker = missingDir.appendingPathComponent("launch.ok")
        AppUpdateManager.writeUpdateLaunchMarkerIfRequested(
            arguments: ["Vela", "--vela-update-marker", missingMarker.path],
            allowedTempDirectories: [root]
        )
        #expect(!FileManager.default.fileExists(atPath: missingDir.path))
        #expect(!FileManager.default.fileExists(atPath: missingMarker.path))

        // 2. Rollback invokes relaunch_existing_target AND survives SIGTERM sent during launch/swap window
        let targetApp = root.appendingPathComponent("VelaRelaunch.app", isDirectory: true)
        try FileManager.default.createDirectory(at: targetApp.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try Data("orig-v1".utf8).write(to: targetApp.appendingPathComponent("Contents/Info.plist"))

        let workDir = root.appendingPathComponent("work", isDirectory: true)
        let stagedApp = workDir.appendingPathComponent("Vela.app", isDirectory: true)
        try FileManager.default.createDirectory(at: stagedApp.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try Data("broken-v2".utf8).write(to: stagedApp.appendingPathComponent("Contents/Info.plist"))

        let relaunchLog = root.appendingPathComponent("relaunch.log")
        let relaunchSpy = root.appendingPathComponent("relaunch_spy.sh")
        try Data("#!/bin/sh\necho \"$1\" > \"\(relaunchLog.path)\"\nexit 0\n".utf8).write(to: relaunchSpy)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: relaunchSpy.path)

        // Launcher sends SIGTERM to its parent (apply_update.sh) mid-swap, then exits 1 to force rollback
        let termAndFailLauncher = root.appendingPathComponent("term_and_fail.sh")
        try Data("#!/bin/sh\n/bin/kill -TERM \"$PPID\" 2>/dev/null || true\n/bin/sleep 0.1\nexit 1\n".utf8).write(to: termAndFailLauncher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: termAndFailLauncher.path)

        let scriptURL = workDir.appendingPathComponent("apply_update.sh")
        try DefaultAppUpdateInstaller.makeApplyUpdateScriptForTesting(
            launchTicks: 2,
            launchCommandPath: termAndFailLauncher.path,
            rollbackLaunchCommandPath: relaunchSpy.path
        ).write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

        final class UncheckedProcBox: @unchecked Sendable {
            let proc: Process
            init(_ proc: Process) { self.proc = proc }
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = [scriptURL.path, "99999999", targetApp.path, stagedApp.path, workDir.path]
        proc.environment = DefaultAppUpdateInstaller.makeMinimalHelperEnvironment()
        let procBox = UncheckedProcBox(proc)
        let exitCode = try await Task.detached {
            try procBox.proc.run()
            procBox.proc.waitUntilExit()
            return procBox.proc.terminationStatus
        }.value

        #expect(exitCode == 1)
        #expect(try String(contentsOf: targetApp.appendingPathComponent("Contents/Info.plist"), encoding: .utf8) == "orig-v1")
        #expect(FileManager.default.fileExists(atPath: relaunchLog.path))
        let relaunchedPath = try String(contentsOf: relaunchLog, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(relaunchedPath == targetApp.path)

        // 3. spawnDetachedHelper launches in a new POSIX session (setsid) with minimal env
        let sidOut = root.appendingPathComponent("sid.txt")
        let childPID = try DefaultAppUpdateInstaller.spawnDetachedHelper(
            executablePath: "/bin/sh",
            arguments: ["-c", "echo \"$$|$PATH\" > \"\(sidOut.path)\"; /bin/sleep 10"],
            environment: DefaultAppUpdateInstaller.makeMinimalHelperEnvironment()
        )
        defer {
            Darwin.kill(childPID, SIGKILL)
            var status: Int32 = 0
            _ = waitpid(childPID, &status, 0)
        }
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: sidOut.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(FileManager.default.fileExists(atPath: sidOut.path))
        let childSID = Darwin.getsid(childPID)
        let childPGID = Darwin.getpgid(childPID)
        let parentSID = Darwin.getsid(0)
        #expect(childSID == childPID)
        #expect(childPGID == childPID)
        #expect(childSID != parentSID)

        let sidLine = try String(contentsOf: sidOut, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = sidLine.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        try #require(parts.count == 2)
        let reportedPID = try #require(Int32(parts[0]))
        #expect(reportedPID == childPID)
        #expect(parts[1] == "/usr/bin:/bin:/usr/sbin:/sbin")
    }

    @Test("P1-14 regression: cancelling DefaultAppUpdateInstaller.runProcess terminates child and throws CancellationError")
    func runProcessCancellationTerminatesChildAndThrowsCancellationError() async throws {
        let task = Task {
            try await DefaultAppUpdateInstaller.runProcess(
                executablePath: "/bin/sleep",
                arguments: ["30"]
            )
        }
        try await Task.sleep(for: .milliseconds(80))
        task.cancel()

        let start = Date()
        do {
            _ = try await task.value
            Issue.record("Expected CancellationError when runProcess task is cancelled")
        } catch {
            #expect(error is CancellationError)
        }
        #expect(Date().timeIntervalSince(start) < 3.0)
    }
}
