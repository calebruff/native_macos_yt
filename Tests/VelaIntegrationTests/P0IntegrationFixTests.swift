import CryptoKit
import Foundation
import Testing
import WebKit
@testable import VelaCore
@testable import VelaPlayback
@testable import VelaState

@Suite("P0 Integration, Playback & Updater Security Fixes")
@MainActor
struct P0IntegrationFixTests {
    private final class StubUpdateService: AppUpdateService, @unchecked Sendable {
        let releasesPageURL = URL(string: "https://github.com/calebruff/native_macos_yt/releases")!
        let release: AppReleaseInfo
        let sha256Hex: String

        init(release: AppReleaseInfo, sha256Hex: String) {
            self.release = release
            self.sha256Hex = sha256Hex
        }

        func fetchLatestRelease(includePrereleases: Bool) async throws -> AppReleaseInfo? {
            release
        }

        func fetchLatestReleaseLookup(includePrereleases: Bool) async throws -> AppReleaseLookup {
            .release(release)
        }

        func downloadAsset(
            from url: URL,
            destinationDirectory: URL,
            filename: String,
            expectedBytes: Int64,
            onProgress: @escaping @Sendable (Double?) -> Void
        ) async throws -> (fileURL: URL, sha256Hex: String) {
            try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
            let fileURL = destinationDirectory.appendingPathComponent(filename)
            try Data("mock-release".utf8).write(to: fileURL)
            onProgress(1.0)
            return (fileURL, sha256Hex)
        }
    }

    private final class RecordingInstaller: AppUpdateInstaller, @unchecked Sendable {
        private let lock = NSLock()
        private var _prepareCalls = 0
        private var _launchCalls = 0

        var prepareCalls: Int { lock.withLock { _prepareCalls } }
        var launchCalls: Int { lock.withLock { _launchCalls } }

        func prepareReplacementBundle(
            downloadedFileURL: URL,
            workDirectoryURL: URL,
            expectedBundleIdentifier: String,
            expectedVersion: SemanticVersion,
            expectedTeamIdentifier: String?,
            hasVerifiedEd25519Signature: Bool
        ) async throws -> URL {
            lock.withLock { _prepareCalls += 1 }
            let staged = workDirectoryURL.appendingPathComponent("Vela.app", isDirectory: true)
            try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
            return staged
        }

        func launchReplaceAndRelaunch(
            stagedAppURL: URL,
            targetAppURL: URL,
            workDirectoryURL: URL,
            currentPID: Int32
        ) throws {
            lock.withLock { _launchCalls += 1 }
        }
    }

    @Test("P0 #3: YouTubeEmbedPlayerEngine validates videoId strictly and avoids force-unwrap / path traversal")
    func embedPlayerValidatesVideoIdAndBuildsURLsSafely() {
        #expect(YouTubeEmbedPlayerEngine.isValidVideoId("dQw4w9WgXcQ") == true)
        #expect(YouTubeEmbedPlayerEngine.isValidVideoId("vid-1_ABC") == true)
        #expect(YouTubeEmbedPlayerEngine.isValidVideoId(String(repeating: "a", count: 64)) == true)

        let invalidIDs = [
            "",
            String(repeating: "a", count: 65),
            "../watch",
            "../../evil?x=1",
            "abc/def",
            "abc\\def",
            "abc?v=1",
            "abc#frag",
            "abc&list=1",
            "has space",
            "line\nbreak",
            "pct%20enc",
            "unicode-🚀"
        ]

        for invalid in invalidIDs {
            #expect(YouTubeEmbedPlayerEngine.isValidVideoId(invalid) == false)
            #expect(YouTubeEmbedPlayerEngine.makeEmbedURL(videoId: invalid, startSeconds: 10) == nil)
            #expect(YouTubeEmbedPlayerEngine.makeDirectWatchURL(videoId: invalid, startSeconds: 10) == nil)
        }

        let embedURL = YouTubeEmbedPlayerEngine.makeEmbedURL(videoId: "dQw4w9WgXcQ", startSeconds: 42)
        #expect(embedURL?.scheme == "https")
        #expect(embedURL?.host == "www.youtube.com")
        #expect(embedURL?.path == "/embed/dQw4w9WgXcQ")
        #expect(embedURL?.query?.contains("start=42") == true)

        let watchURL = YouTubeEmbedPlayerEngine.makeDirectWatchURL(videoId: "dQw4w9WgXcQ", startSeconds: 42)
        #expect(watchURL?.scheme == "https")
        #expect(watchURL?.host == "www.youtube.com")
        #expect(watchURL?.path == "/watch")
        #expect(watchURL?.query?.contains("v=dQw4w9WgXcQ") == true)
        #expect(watchURL?.query?.contains("t=42s") == true)

        // Calling load with invalid videoId must fail safely instead of crashing or navigating.
        let engine = YouTubeEmbedPlayerEngine()
        engine.load(
            videoId: "../../evil?x=1 has space",
            title: "Bad",
            channelName: "Bad",
            startSeconds: 0,
            playbackRate: 1.0,
            isMuted: false,
            preferredMode: .embed
        )
        #expect(engine.currentVideoId == nil)
        if case .error = engine.state {
            // expected
        } else {
            Issue.record("Expected .error state for invalid videoId, got \(engine.state)")
        }

        // Valid load followed by malformed bridge videoChanged event must ignore the malformed ID.
        var activeVideoChanges: [String] = []
        engine.onActiveVideoChanged = { videoId, _, _ in
            activeVideoChanges.append(videoId)
        }
        engine.load(videoId: "dQw4w9WgXcQ", title: "Good", channelName: "Chan", startSeconds: 0)
        #expect(engine.currentVideoId == "dQw4w9WgXcQ")

        engine.handlePlayerEvent(
            type: "videoChanged",
            videoId: "../../account?steal=1",
            title: "Hijacked",
            channelName: "Attacker",
            duration: 99,
            time: 5
        )
        #expect(engine.currentVideoId == "dQw4w9WgXcQ")
        #expect(engine.currentTitle == "Good")
        #expect(activeVideoChanges.isEmpty)
        engine.stop()
    }

    @Test("P0 #4: WKWebView navigation restricts main-frame HTTPS hosts and subframe URL schemes")
    func webViewMainFrameAndSubframeNavigationPolicies() {
        // Allowed main-frame URLs
        let allowedMainFrame = [
            "about:blank",
            "https://youtube.com/watch?v=dQw4w9WgXcQ",
            "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
            "https://m.youtube.com/watch?v=dQw4w9WgXcQ",
            "https://youtube-nocookie.com/embed/dQw4w9WgXcQ",
            "https://www.youtube-nocookie.com/embed/dQw4w9WgXcQ",
            "https://consent.youtube.com/m",
            "https://consent.google.com/m",
            "https://accounts.google.com/ServiceLogin",
            "https://accounts.youtube.com/accounts/CheckConnection"
        ]
        for raw in allowedMainFrame {
            let url = URL(string: raw)!
            #expect(YouTubeEmbedPlayerEngine.isAllowedMainFrameNavigationURL(url) == true)
            let decision = YouTubeEmbedPlayerEngine.navigationDecision(url: url, isMainFrame: true, isLinkActivated: false)
            #expect(decision.policy == .allow)
            #expect(decision.shouldOpenExternally == false)
        }

        // Disallowed main-frame URLs (arbitrary third-party HTTPS, lookalikes, non-HTTPS)
        let disallowedMainFrame = [
            "https://evil.example/phish",
            "https://example.com/",
            "https://google.com/",
            "https://youtube.com.evil.example/watch?v=1",
            "https://evil-youtube.com/watch?v=1",
            "http://www.youtube.com/watch?v=1",
            "file:///etc/passwd",
            "javascript:alert(1)",
            "about:srcdoc",
            "tel:+15551234567"
        ]
        for raw in disallowedMainFrame {
            let url = URL(string: raw)!
            #expect(YouTubeEmbedPlayerEngine.isAllowedMainFrameNavigationURL(url) == false)
            let decision = YouTubeEmbedPlayerEngine.navigationDecision(url: url, isMainFrame: true, isLinkActivated: false)
            #expect(decision.policy == .cancel)
        }

        // Allowed subframe schemes: https, http, about, blob, data
        let allowedSubframe = [
            "https://www.youtube.com/embed/dQw4w9WgXcQ",
            "http://cdn.example.com/frame",
            "about:blank",
            "about:srcdoc",
            "blob:https://www.youtube.com/550e8400-e29b-41d4-a716-446655440000",
            "data:text/html,<html></html>"
        ]
        for raw in allowedSubframe {
            let url = URL(string: raw)!
            #expect(YouTubeEmbedPlayerEngine.isAllowedSubframeNavigationURL(url) == true)
            let decision = YouTubeEmbedPlayerEngine.navigationDecision(url: url, isMainFrame: false, isLinkActivated: false)
            #expect(decision.policy == .allow)
        }

        // Disallowed subframe schemes: tel, smb, facetime, file, javascript, mailto, etc.
        let disallowedSubframe = [
            "tel:+15551234567",
            "smb://attacker.test/share",
            "facetime://victim@example.com",
            "file:///etc/passwd",
            "javascript:alert(1)",
            "mailto:victim@example.com",
            "itms-apps://apps.apple.com/app/id123",
            "ssh://attacker.test",
            "https:///missing-host"
        ]
        for raw in disallowedSubframe {
            let url = URL(string: raw)!
            #expect(YouTubeEmbedPlayerEngine.isAllowedSubframeNavigationURL(url) == false)
            let decision = YouTubeEmbedPlayerEngine.navigationDecision(url: url, isMainFrame: false, isLinkActivated: false)
            #expect(decision.policy == .cancel)
        }
        #expect(YouTubeEmbedPlayerEngine.isAllowedSubframeNavigationURL(nil) == false)
        #expect(YouTubeEmbedPlayerEngine.navigationDecision(url: nil, isMainFrame: false, isLinkActivated: false).policy == .cancel)
    }

    @Test("P0 #7: Production apply_update.sh removes ambient VELA_UPDATE_* env hooks and helper uses minimal environment")
    func productionApplyUpdateScriptIgnoresAmbientEnvHooks() async throws {
        let prodScript = DefaultAppUpdateInstaller.makeApplyUpdateScript()
        #expect(!prodScript.contains("VELA_UPDATE_LAUNCH_CMD"))
        #expect(!prodScript.contains("VELA_UPDATE_SKIP_OPEN"))
        #expect(!prodScript.contains("VELA_UPDATE_GRACE_TICKS"))
        #expect(!prodScript.contains("VELA_UPDATE_TERM_TICKS"))
        #expect(!prodScript.contains("VELA_UPDATE_KILL_TICKS"))
        #expect(!prodScript.contains("VELA_UPDATE_LAUNCH_TICKS"))
        #expect(prodScript.contains("/usr/bin/open -n \"$TARGET_APP\" --args --vela-update-marker \"$LAUNCH_MARKER\""))

        let minimalEnv = DefaultAppUpdateInstaller.makeMinimalHelperEnvironment(
            sourceEnvironment: [
                "PATH": "/tmp/evil:/usr/bin",
                "HOME": "/Users/tester",
                "TMPDIR": "/tmp/custom-tmp",
                "VELA_UPDATE_LAUNCH_CMD": "/tmp/pwn.sh",
                "VELA_UPDATE_SKIP_OPEN": "1",
                "DYLD_INSERT_LIBRARIES": "/tmp/evil.dylib",
                "SECRET_TOKEN": "supersecret"
            ]
        )
        #expect(Set(minimalEnv.keys) == Set(["PATH", "HOME", "TMPDIR"]))
        #expect(minimalEnv["PATH"] == "/usr/bin:/bin:/usr/sbin:/sbin")
        #expect(minimalEnv["HOME"] == "/Users/tester")
        #expect(minimalEnv["TMPDIR"] == "/tmp/custom-tmp")
        #expect(minimalEnv["VELA_UPDATE_LAUNCH_CMD"] == nil)
        #expect(minimalEnv["DYLD_INSERT_LIBRARIES"] == nil)
        #expect(minimalEnv["SECRET_TOKEN"] == nil)

        // End-to-end verification: running the production script with ambient VELA_UPDATE_LAUNCH_CMD
        // and VELA_UPDATE_SKIP_OPEN set must NOT execute the injected command and must NOT skip open.
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-p0-env-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let targetApp = root.appendingPathComponent("Vela.app", isDirectory: true)
        try FileManager.default.createDirectory(at: targetApp.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try Data("original".utf8).write(to: targetApp.appendingPathComponent("Contents/Info.plist"))

        let workDir = root.appendingPathComponent("work", isDirectory: true)
        let stagedApp = workDir.appendingPathComponent("Vela.app", isDirectory: true)
        try FileManager.default.createDirectory(at: stagedApp.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try Data("replacement".utf8).write(to: stagedApp.appendingPathComponent("Contents/Info.plist"))

        let canaryFile = root.appendingPathComponent("pwned.txt")
        let injectedLauncher = root.appendingPathComponent("evil_launcher.sh")
        try Data("#!/bin/sh\necho pwned > \"\(canaryFile.path)\"\nexit 0\n".utf8).write(to: injectedLauncher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: injectedLauncher.path)

        let scriptURL = workDir.appendingPathComponent("apply_update.sh")
        try prodScript.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

        final class ProcessBox: @unchecked Sendable {
            let process: Process
            init(_ process: Process) { self.process = process }
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = [scriptURL.path, "99999999", targetApp.path, stagedApp.path, workDir.path]
        var poisonedEnv = DefaultAppUpdateInstaller.makeMinimalHelperEnvironment()
        poisonedEnv["VELA_UPDATE_LAUNCH_CMD"] = injectedLauncher.path
        poisonedEnv["VELA_UPDATE_SKIP_OPEN"] = "1"
        proc.environment = poisonedEnv
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        let box = ProcessBox(proc)
        let status = try await Task.detached {
            try box.process.run()
            box.process.waitUntilExit()
            return box.process.terminationStatus
        }.value

        // Must NOT have executed the injected launcher, and /usr/bin/open fails on dummy bundle -> rolls back.
        #expect(!FileManager.default.fileExists(atPath: canaryFile.path))
        #expect(status != 0)
        #expect(try String(contentsOf: targetApp.appendingPathComponent("Contents/Info.plist"), encoding: .utf8) == "original")
    }

    @Test("P0 #8: Ed25519 is never skipped when pinned alongside TeamIdentifier, and codesign enforces Apple-anchored requirement")
    func ed25519NonBypassAndAppleAnchoredCodesignRequirement() async throws {
        // 1. Verify Apple-anchored designated requirement format and injection rejection.
        let req = try #require(
            DefaultAppUpdateInstaller.makeAppleDeveloperIDRequirement(
                bundleIdentifier: "app.vela.macos",
                teamIdentifier: "ABCDE12345"
            )
        )
        #expect(
            req == #"anchor apple generic and identifier "app.vela.macos" and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.13] and certificate leaf[subject.OU] = "ABCDE12345""#
        )

        // Reject unsafe characters / requirement injection in bundleId and teamId.
        #expect(DefaultAppUpdateInstaller.makeAppleDeveloperIDRequirement(bundleIdentifier: "app.vela\" or always", teamIdentifier: "ABCDE12345") == nil)
        #expect(DefaultAppUpdateInstaller.makeAppleDeveloperIDRequirement(bundleIdentifier: "app.vela.macos", teamIdentifier: "ABCDE\"or 1") == nil)
        #expect(DefaultAppUpdateInstaller.makeAppleDeveloperIDRequirement(bundleIdentifier: "../evil", teamIdentifier: "ABCDE12345") == nil)
        #expect(DefaultAppUpdateInstaller.makeAppleDeveloperIDRequirement(bundleIdentifier: "app.vela.macos", teamIdentifier: "SHORT") == nil)
        #expect(DefaultAppUpdateInstaller.makeAppleDeveloperIDRequirement(bundleIdentifier: "app.vela.macos", teamIdentifier: "abcde12345") == nil)

        // Verify codesign verification arguments carry the literal `=` Apple-anchored requirement.
        let dummyAppURL = URL(fileURLWithPath: "/tmp/Vela.app")
        let args = try DefaultAppUpdateInstaller.codesignVerifyArguments(
            for: dummyAppURL,
            expectedBundleIdentifier: "app.vela.macos",
            expectedTeamIdentifier: "ABCDE12345",
            hasVerifiedEd25519Signature: true
        )
        #expect(args == ["--verify", "--deep", "--strict", "-R", "=\(req)", dummyAppURL.path])

        // 2. Verify Ed25519 is NEVER bypassed when both VelaUpdatePublicKey and VelaUpdateTeamIdentifier are pinned.
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-p0-ed25519-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let targetApp = root.appendingPathComponent("Vela.app", isDirectory: true)
        try FileManager.default.createDirectory(at: targetApp, withIntermediateDirectories: true)

        let signingKey = Curve25519.Signing.PrivateKey()
        let publicKeyBase64 = signingKey.publicKey.rawRepresentation.base64EncodedString()
        let validHash = String(repeating: "a", count: 64)
        let unsignedRelease = AppReleaseInfo(
            tagName: "v0.5.0",
            version: try #require(SemanticVersion("0.5.0")),
            title: "Vela v0.5.0",
            notes: "Release without Ed25519 signature",
            isPrerelease: false,
            publishedAt: Date(),
            htmlURL: URL(string: "https://github.com/calebruff/native_macos_yt/releases/tag/v0.5.0")!,
            assetName: "Vela-0.5.0.dmg",
            assetDownloadURL: URL(string: "https://github.com/calebruff/native_macos_yt/releases/download/v0.5.0/Vela-0.5.0.dmg")!,
            assetSizeBytes: 1024,
            expectedSHA256: validHash,
            expectedEd25519Signature: nil
        )

        let installer = RecordingInstaller()
        let manager = AppUpdateManager(
            service: StubUpdateService(release: unsignedRelease, sha256Hex: validHash),
            installer: installer,
            currentVersion: "0.4.0",
            bundleIdentifier: "app.vela.macos",
            pinnedUpdatePublicKeyBase64: publicKeyBase64,
            pinnedTeamIdentifier: "ABCDE12345",
            targetAppURLProvider: { targetApp },
            terminateApp: {}
        )

        manager.checkForUpdates(presentSheet: false)
        await manager.waitUntilIdle()
        manager.downloadAndInstallUpdate()
        await manager.waitUntilIdle()

        #expect(installer.prepareCalls == 0)
        #expect(installer.launchCalls == 0)
        if case .failed(let message) = manager.state {
            #expect(message.contains("Ed25519"))
        } else {
            Issue.record("Expected Ed25519 failure when key is pinned alongside team ID, got \(manager.state)")
        }

        // 3. validateBundle with expectedTeamIdentifier must reject an ad-hoc bundle even when Ed25519 passed.
        let adHocApp = root.appendingPathComponent("AdHocVela.app", isDirectory: true)
        let macOSDir = adHocApp.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        let execURL = macOSDir.appendingPathComponent("Vela")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: execURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execURL.path)
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
            <key>CFBundleIdentifier</key><string>app.vela.macos</string>
            <key>CFBundleExecutable</key><string>Vela</string>
            <key>CFBundleShortVersionString</key><string>0.5.0</string>
            <key>CFBundleVersion</key><string>5</string>
        </dict></plist>
        """
        try Data(plist.utf8).write(to: adHocApp.appendingPathComponent("Contents/Info.plist"))

        let signProc = Process()
        signProc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        signProc.arguments = ["--force", "--deep", "--sign", "-", adHocApp.path]
        try signProc.run()
        signProc.waitUntilExit()
        try #require(signProc.terminationStatus == 0)

        let defaultInstaller = DefaultAppUpdateInstaller()
        let v050 = try #require(SemanticVersion("0.5.0"))
        await #expect(throws: AppUpdateError.self) {
            try await defaultInstaller.validateBundle(
                at: adHocApp,
                expectedBundleIdentifier: "app.vela.macos",
                expectedVersion: v050,
                expectedTeamIdentifier: "ABCDE12345",
                hasVerifiedEd25519Signature: true
            )
        }
    }

    @Test("P0 #2: Account switching distinguishes unchanged Account A namespace from switched Account B namespace")
    func accountSwitchNamespaceChangeDetection() async throws {
        @MainActor
        final class MutableCookieStore: CookieStoreProviding {
            var cookies: [HTTPCookie]
            init(_ cookies: [HTTPCookie]) { self.cookies = cookies }
            func allCookies() async -> [HTTPCookie] { cookies }
            func deleteCookie(_ cookie: HTTPCookie) async {
                cookies.removeAll { $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path }
            }
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-p0-acct-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let accountACookie = try #require(HTTPCookie(properties: [
            .domain: ".youtube.com", .path: "/", .name: "SAPISID", .value: "account_a_sapisid", .secure: "TRUE"
        ]))
        let accountBCookie = try #require(HTTPCookie(properties: [
            .domain: ".youtube.com", .path: "/", .name: "SAPISID", .value: "account_b_sapisid", .secure: "TRUE"
        ]))

        let cookieStore = MutableCookieStore([accountACookie])
        let auth = AuthSessionManager(
            innerTube: InnerTubeClient(),
            snapshotCache: SnapshotCache(directory: tempDir.appendingPathComponent("snapshots", isDirectory: true)),
            thumbnailPipeline: ThumbnailPipeline(diskDirectory: tempDir.appendingPathComponent("thumbs", isDirectory: true)),
            cookieStore: cookieStore
        )

        await auth.restoreSession()
        let initialNamespace = try #require(auth.credentials.cacheNamespace)
        #expect(auth.isAuthenticated == true)

        // Bouncing back to youtube.com under Account A must NOT satisfy namespace != initialNamespace.
        await auth.restoreSession()
        #expect(auth.isAuthenticated == true)
        #expect(auth.credentials.cacheNamespace == initialNamespace)

        // Switching to Account B produces a distinct cacheNamespace and satisfies switch completion.
        cookieStore.cookies = [accountBCookie]
        await auth.restoreSession()
        #expect(auth.isAuthenticated == true)
        #expect(auth.credentials.cacheNamespace != nil)
        #expect(auth.credentials.cacheNamespace != initialNamespace)
    }
}
