import CryptoKit
import Darwin
import Foundation
import Testing
@testable import VelaCore
@testable import VelaState

@Suite("App Update Manager and Helper Script")
@MainActor
struct AppUpdateIntegrationTests {
    private final class MockUpdateService: AppUpdateService, @unchecked Sendable {
        let releasesPageURL = URL(string: "https://github.com/calebruff/native_macos_yt/releases")!
        private let lock = NSLock()
        private var lookupResult: Result<AppReleaseLookup, Error>
        private var downloadSHA256: String
        private var _downloadCount = 0
        private var customDownloadHandler: (@Sendable (Int, URL, URL, String, Int64, @escaping @Sendable (Double?) -> Void) async throws -> (URL, String))?

        var downloadCount: Int {
            lock.withLock { _downloadCount }
        }

        init(
            releaseResult: Result<AppReleaseInfo?, Error>,
            downloadSHA256: String = String(repeating: "c", count: 64),
            customDownloadHandler: (@Sendable (Int, URL, URL, String, Int64, @escaping @Sendable (Double?) -> Void) async throws -> (URL, String))? = nil
        ) {
            self.lookupResult = releaseResult.map { release in
                if let release {
                    return .release(release)
                }
                return .none
            }
            self.downloadSHA256 = downloadSHA256
            self.customDownloadHandler = customDownloadHandler
        }

        init(
            lookupResult: Result<AppReleaseLookup, Error>,
            downloadSHA256: String = String(repeating: "c", count: 64)
        ) {
            self.lookupResult = lookupResult
            self.downloadSHA256 = downloadSHA256
            self.customDownloadHandler = nil
        }

        func fetchLatestRelease(includePrereleases: Bool) async throws -> AppReleaseInfo? {
            let res = lock.withLock { lookupResult }
            switch try res.get() {
            case .release(let info):
                return info
            case .noCompatibleAsset, .none:
                return nil
            }
        }

        func fetchLatestReleaseLookup(includePrereleases: Bool) async throws -> AppReleaseLookup {
            let res = lock.withLock { lookupResult }
            return try res.get()
        }

        func downloadAsset(
            from url: URL,
            destinationDirectory: URL,
            filename: String,
            expectedBytes: Int64,
            onProgress: @escaping @Sendable (Double?) -> Void
        ) async throws -> (fileURL: URL, sha256Hex: String) {
            let (attempt, hash, custom) = lock.withLock {
                _downloadCount += 1
                return (_downloadCount, downloadSHA256, customDownloadHandler)
            }

            if let custom {
                return try await custom(attempt, url, destinationDirectory, filename, expectedBytes, onProgress)
            }

            try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
            let fileURL = destinationDirectory.appendingPathComponent(filename)
            try Data("mock-dmg".utf8).write(to: fileURL)
            onProgress(0.5)
            onProgress(1.0)
            return (fileURL, hash)
        }
    }

    private final class MockUpdateInstaller: AppUpdateInstaller, @unchecked Sendable {
        private let lock = NSLock()
        private var _preparedFiles: [(file: URL, version: SemanticVersion, team: String?, verifiedEd25519: Bool)] = []
        private var _launchedTargets: [(staged: URL, target: URL, workDir: URL, pid: Int32)] = []

        var preparedFiles: [URL] {
            lock.withLock { _preparedFiles.map(\.file) }
        }

        var preparedDetails: [(file: URL, version: SemanticVersion, team: String?, verifiedEd25519: Bool)] {
            lock.withLock { _preparedFiles }
        }

        var launchedTargets: [(staged: URL, target: URL, workDir: URL, pid: Int32)] {
            lock.withLock { _launchedTargets }
        }

        func prepareReplacementBundle(
            downloadedFileURL: URL,
            workDirectoryURL: URL,
            expectedBundleIdentifier: String,
            expectedVersion: SemanticVersion,
            expectedTeamIdentifier: String?,
            hasVerifiedEd25519Signature: Bool
        ) async throws -> URL {
            lock.withLock {
                _preparedFiles.append((downloadedFileURL, expectedVersion, expectedTeamIdentifier, hasVerifiedEd25519Signature))
            }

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
            lock.withLock {
                _launchedTargets.append((stagedAppURL, targetAppURL, workDirectoryURL, currentPID))
            }
        }
    }

    private static let testSigningKey = Curve25519.Signing.PrivateKey()
    private static var testPublicKeyBase64: String {
        testSigningKey.publicKey.rawRepresentation.base64EncodedString()
    }

    private static func makeSignature(for sha256Hex: String, key: Curve25519.Signing.PrivateKey = testSigningKey) throws -> String {
        let sig = try key.signature(for: GitHubReleaseUpdateClient.ed25519SignaturePayload(sha256Hex: sha256Hex))
        return sig.base64EncodedString()
    }

    private static func makeRelease(
        tag: String,
        version: String,
        expectedSHA256: String? = String(repeating: "c", count: 64),
        expectedEd25519Signature: String? = nil,
        signWithTestKey: Bool = true
    ) throws -> AppReleaseInfo {
        let semver = try #require(SemanticVersion(version))
        let resolvedSignature: String?
        if let expectedEd25519Signature {
            resolvedSignature = expectedEd25519Signature
        } else if signWithTestKey, let expectedSHA256 {
            resolvedSignature = try Self.makeSignature(for: expectedSHA256)
        } else {
            resolvedSignature = nil
        }

        return AppReleaseInfo(
            tagName: tag,
            version: semver,
            title: "Vela \(tag)",
            notes: "Release notes for \(tag)",
            isPrerelease: true,
            publishedAt: Date(),
            htmlURL: URL(string: "https://github.com/calebruff/native_macos_yt/releases/tag/\(tag)")!,
            assetName: "Vela-\(version).dmg",
            assetDownloadURL: URL(string: "https://github.com/calebruff/native_macos_yt/releases/download/\(tag)/Vela-\(version).dmg")!,
            assetSizeBytes: 3_200_000,
            expectedSHA256: expectedSHA256,
            expectedEd25519Signature: resolvedSignature
        )
    }

    @Test("checkForUpdates reports up-to-date vs available update accurately")
    func checkForUpdatesStates() async throws {
        let sameVersionRelease = try Self.makeRelease(tag: "v0.1.0", version: "0.1.0")
        let upToDateService = MockUpdateService(releaseResult: .success(sameVersionRelease))
        let upToDateManager = AppUpdateManager(
            service: upToDateService,
            installer: MockUpdateInstaller(),
            currentVersion: "0.1.0",
            bundleIdentifier: "app.vela.macos"
        )

        upToDateManager.checkForUpdates(presentSheet: true)
        #expect(upToDateManager.isShowingSheet == true)
        await upToDateManager.waitUntilIdle()
        #expect(upToDateManager.state == .upToDate(currentVersion: "0.1.0"))

        let newerRelease = try Self.makeRelease(tag: "v0.2.0", version: "0.2.0")
        let availableService = MockUpdateService(releaseResult: .success(newerRelease))
        let availableManager = AppUpdateManager(
            service: availableService,
            installer: MockUpdateInstaller(),
            currentVersion: "0.1.0",
            bundleIdentifier: "app.vela.macos"
        )

        availableManager.checkForUpdates(presentSheet: false)
        #expect(availableManager.isShowingSheet == false)
        await availableManager.waitUntilIdle()
        #expect(availableManager.state == .available(newerRelease))
    }

    @Test("downloadAndInstallUpdate rejects non-app-bundle launches before downloading")
    func rejectsNonAppBundleTargetBeforeDownload() async throws {
        let release = try Self.makeRelease(tag: "v0.2.0", version: "0.2.0")
        let service = MockUpdateService(releaseResult: .success(release))
        let installer = MockUpdateInstaller()
        let manager = AppUpdateManager(
            service: service,
            installer: installer,
            currentVersion: "0.1.0",
            bundleIdentifier: "app.vela.macos",
            targetAppURLProvider: { URL(fileURLWithPath: "/tmp/VelaDebugBinary") },
            terminateApp: {}
        )

        manager.checkForUpdates(presentSheet: false)
        await manager.waitUntilIdle()
        #expect(manager.state == .available(release))

        manager.downloadAndInstallUpdate()
        await manager.waitUntilIdle()
        #expect(service.downloadCount == 0)
        #expect(installer.preparedFiles.isEmpty)
        if case .failed(let msg) = manager.state {
            #expect(msg.contains("Vela.app"))
        } else {
            Issue.record("Expected .failed state for non-app target, got \(manager.state)")
        }
    }

    @Test("downloadAndInstallUpdate aborts on SHA-256 mismatch without installing or terminating")
    func abortsOnChecksumMismatch() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-upd-hash-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let appURL = root.appendingPathComponent("Vela.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)

        let expectedHash = String(repeating: "a", count: 64)
        let actualHash = String(repeating: "f", count: 64)
        let release = try Self.makeRelease(tag: "v0.2.0", version: "0.2.0", expectedSHA256: expectedHash)
        let service = MockUpdateService(releaseResult: .success(release), downloadSHA256: actualHash)
        let installer = MockUpdateInstaller()
        var terminateCalls = 0
        var willRestartCalls = 0

        let manager = AppUpdateManager(
            service: service,
            installer: installer,
            currentVersion: "0.1.0",
            bundleIdentifier: "app.vela.macos",
            targetAppURLProvider: { appURL },
            terminateApp: { terminateCalls += 1 }
        )
        manager.onWillRestartForUpdate = { willRestartCalls += 1 }

        manager.checkForUpdates(presentSheet: false)
        await manager.waitUntilIdle()
        manager.downloadAndInstallUpdate()
        await manager.waitUntilIdle()

        #expect(service.downloadCount == 1)
        #expect(installer.preparedFiles.isEmpty)
        #expect(installer.launchedTargets.isEmpty)
        #expect(willRestartCalls == 0)
        #expect(terminateCalls == 0)
        if case .failed(let msg) = manager.state {
            #expect(msg.contains("SHA-256"))
        } else {
            Issue.record("Expected checksum mismatch failure, got \(manager.state)")
        }
    }

    @Test("downloadAndInstallUpdate prepares staged bundle, dismisses sheet, invokes restart hook, launches helper, and terminates")
    func happyPathInstallAndRelaunch() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-upd-ok-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let appURL = root.appendingPathComponent("Vela.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)

        let validHash = String(repeating: "d", count: 64)
        let release = try Self.makeRelease(tag: "v0.2.0", version: "0.2.0", expectedSHA256: validHash)
        let service = MockUpdateService(releaseResult: .success(release), downloadSHA256: validHash)
        let installer = MockUpdateInstaller()
        var terminateCalls = 0
        var willRestartCalls = 0
        var sheetVisibleAtTerminate: Bool?
        var terminatingFlagAtTerminate: Bool?
        var restartCallsAtTerminate = 0
        weak var weakManager: AppUpdateManager?

        let manager = AppUpdateManager(
            service: service,
            installer: installer,
            currentVersion: "0.1.0",
            bundleIdentifier: "app.vela.macos",
            pinnedUpdatePublicKeyBase64: Self.testPublicKeyBase64,
            pinnedTeamIdentifier: nil,
            targetAppURLProvider: { appURL },
            terminateApp: {
                terminateCalls += 1
                sheetVisibleAtTerminate = weakManager?.isShowingSheet
                terminatingFlagAtTerminate = weakManager?.isTerminatingForUpdate
                restartCallsAtTerminate = willRestartCalls
            }
        )
        weakManager = manager
        manager.onWillRestartForUpdate = { willRestartCalls += 1 }

        manager.checkForUpdates(presentSheet: true)
        await manager.waitUntilIdle()
        #expect(manager.isShowingSheet == true)

        manager.downloadAndInstallUpdate()
        await manager.waitUntilIdle()

        #expect(installer.preparedFiles.count == 1)
        let launched = try #require(installer.launchedTargets.first)
        #expect(installer.launchedTargets.count == 1)
        #expect(launched.target == appURL)
        #expect(willRestartCalls == 1)
        #expect(terminateCalls == 1)
        #expect(sheetVisibleAtTerminate == false)
        #expect(terminatingFlagAtTerminate == true)
        #expect(restartCallsAtTerminate == 1)
        #expect(manager.isShowingSheet == false)
        #expect(manager.isTerminatingForUpdate == true)

        // Work directory must remain on disk until the external apply script completes cleanup.
        let handedOffWorkDir = launched.workDir
        #expect(FileManager.default.fileExists(atPath: handedOffWorkDir.path))
        try? FileManager.default.removeItem(at: handedOffWorkDir)
    }

    @Test("apply_update.sh replaces existing app bundle atomically and cleans backup and temp work directory")
    func applyUpdateScriptReplacesBundleAndCleansUp() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-apply-script-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let targetApp = root.appendingPathComponent("Vela.app", isDirectory: true)
        let oldContents = targetApp.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: oldContents, withIntermediateDirectories: true)
        try Data("old-plist".utf8).write(to: targetApp.appendingPathComponent("Contents/Info.plist"))
        try Data("stale".utf8).write(to: oldContents.appendingPathComponent("stale-only.txt"))

        let workDir = root.appendingPathComponent("work", isDirectory: true)
        let stagedApp = workDir.appendingPathComponent("Vela.app", isDirectory: true)
        let newMacOS = stagedApp.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: newMacOS, withIntermediateDirectories: true)
        try Data("new-plist".utf8).write(to: stagedApp.appendingPathComponent("Contents/Info.plist"))
        try Data("#!/bin/sh\necho ok\n".utf8).write(to: newMacOS.appendingPathComponent("Vela"))

        let scriptURL = workDir.appendingPathComponent("apply_update.sh")
        try DefaultAppUpdateInstaller.makeApplyUpdateScriptForTesting(skipOpen: true)
            .write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            scriptURL.path,
            "99999999",
            targetApp.path,
            stagedApp.path,
            workDir.path
        ]
        process.environment = DefaultAppUpdateInstaller.makeMinimalHelperEnvironment()

        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)

        let replacedPlist = try String(contentsOf: targetApp.appendingPathComponent("Contents/Info.plist"), encoding: .utf8)
        #expect(replacedPlist == "new-plist")
        #expect(FileManager.default.fileExists(atPath: targetApp.appendingPathComponent("Contents/MacOS/Vela").path))
        #expect(!FileManager.default.fileExists(atPath: oldContents.appendingPathComponent("stale-only.txt").path))
        #expect(!FileManager.default.fileExists(atPath: workDir.path))

        let rootContents = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(rootContents == ["Vela.app"])
    }

    @Test("apply_update.sh terminates a stuck old process (SIGTERM -> SIGKILL) before replacing bundle")
    func applyUpdateScriptTerminatesStuckOldProcessBeforeReplacing() async throws {
        final class UncheckedProcessBox: @unchecked Sendable {
            let process: Process
            init(_ process: Process) { self.process = process }
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-apply-stuck-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let targetApp = root.appendingPathComponent("Vela.app", isDirectory: true)
        let oldContents = targetApp.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: oldContents, withIntermediateDirectories: true)
        try Data("old-plist".utf8).write(to: oldContents.appendingPathComponent("Info.plist"))

        let workDir = root.appendingPathComponent("work", isDirectory: true)
        let stagedApp = workDir.appendingPathComponent("Vela.app", isDirectory: true)
        let newMacOS = stagedApp.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: newMacOS, withIntermediateDirectories: true)
        try Data("new-plist".utf8).write(to: stagedApp.appendingPathComponent("Contents/Info.plist"))
        try Data("#!/bin/sh\necho ok\n".utf8).write(to: newMacOS.appendingPathComponent("Vela"))

        let scriptURL = workDir.appendingPathComponent("apply_update.sh")
        try DefaultAppUpdateInstaller.makeApplyUpdateScriptForTesting(
            graceTicks: 3,
            termTicks: 3,
            killTicks: 20,
            skipOpen: true
        ).write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

        let readyFile = root.appendingPathComponent("stuck.ready")
        let stuckProcess = Process()
        stuckProcess.executableURL = URL(fileURLWithPath: "/bin/sh")
        stuckProcess.arguments = [
            "-c",
            "trap '' TERM; : > \"$1\"; exec /bin/sleep 60",
            "_",
            readyFile.path
        ]
        stuckProcess.standardInput = FileHandle.nullDevice
        stuckProcess.standardOutput = FileHandle.nullDevice
        stuckProcess.standardError = FileHandle.nullDevice
        try stuckProcess.run()
        defer {
            if stuckProcess.isRunning {
                Darwin.kill(stuckProcess.processIdentifier, SIGKILL)
                stuckProcess.waitUntilExit()
            }
        }

        let deadline = Date().addingTimeInterval(3.0)
        while !FileManager.default.fileExists(atPath: readyFile.path), Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(FileManager.default.fileExists(atPath: readyFile.path))
        #expect(stuckProcess.isRunning)

        // Wait on stuckProcess concurrently so its exit status is reaped as soon as apply_update.sh kills it.
        let stuckBox = UncheckedProcessBox(stuckProcess)
        let reapTask = Task.detached {
            stuckBox.process.waitUntilExit()
        }

        let applyProcess = Process()
        applyProcess.executableURL = URL(fileURLWithPath: "/bin/sh")
        applyProcess.arguments = [
            scriptURL.path,
            String(stuckProcess.processIdentifier),
            targetApp.path,
            stagedApp.path,
            workDir.path
        ]
        applyProcess.environment = DefaultAppUpdateInstaller.makeMinimalHelperEnvironment()

        let applyBox = UncheckedProcessBox(applyProcess)
        let applyExitCode = try await Task.detached {
            try applyBox.process.run()
            applyBox.process.waitUntilExit()
            return applyBox.process.terminationStatus
        }.value

        await reapTask.value

        #expect(applyExitCode == 0)
        #expect(!stuckProcess.isRunning)
        #expect(stuckProcess.terminationReason == .uncaughtSignal)
        #expect(stuckProcess.terminationStatus == SIGKILL)

        let replacedPlist = try String(contentsOf: targetApp.appendingPathComponent("Contents/Info.plist"), encoding: .utf8)
        #expect(replacedPlist == "new-plist")
        #expect(!FileManager.default.fileExists(atPath: workDir.path))
    }

    @Test("downloadAndInstallUpdate rejects unsigned or untrusted Ed25519 releases without installing")
    func rejectsUntrustedPublisherBeforeInstall() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-upd-untrusted-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let appURL = root.appendingPathComponent("Vela.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)

        let validHash = String(repeating: "e", count: 64)

        // 1. Missing Ed25519 signature when only Ed25519 key is pinned -> fail.
        let unsignedRelease = try Self.makeRelease(tag: "v0.2.0", version: "0.2.0", expectedSHA256: validHash, signWithTestKey: false)
        let unsignedInstaller = MockUpdateInstaller()
        let unsignedManager = AppUpdateManager(
            service: MockUpdateService(releaseResult: .success(unsignedRelease), downloadSHA256: validHash),
            installer: unsignedInstaller,
            currentVersion: "0.1.0",
            bundleIdentifier: "app.vela.macos",
            pinnedUpdatePublicKeyBase64: Self.testPublicKeyBase64,
            pinnedTeamIdentifier: nil,
            targetAppURLProvider: { appURL },
            terminateApp: {}
        )
        unsignedManager.checkForUpdates(presentSheet: false)
        await unsignedManager.waitUntilIdle()
        unsignedManager.downloadAndInstallUpdate()
        await unsignedManager.waitUntilIdle()
        #expect(unsignedInstaller.preparedFiles.isEmpty)
        if case .failed(let msg) = unsignedManager.state {
            #expect(msg.contains("Ed25519") || msg.contains("издател"))
        } else {
            Issue.record("Expected untrustedPublisher failure for unsigned release, got \(unsignedManager.state)")
        }

        // 2. Signature created by a wrong private key -> fail.
        let rogueKey = Curve25519.Signing.PrivateKey()
        let rogueSig = try Self.makeSignature(for: validHash, key: rogueKey)
        let rogueRelease = try Self.makeRelease(
            tag: "v0.2.0",
            version: "0.2.0",
            expectedSHA256: validHash,
            expectedEd25519Signature: rogueSig
        )
        let rogueInstaller = MockUpdateInstaller()
        let rogueManager = AppUpdateManager(
            service: MockUpdateService(releaseResult: .success(rogueRelease), downloadSHA256: validHash),
            installer: rogueInstaller,
            currentVersion: "0.1.0",
            bundleIdentifier: "app.vela.macos",
            pinnedUpdatePublicKeyBase64: Self.testPublicKeyBase64,
            pinnedTeamIdentifier: "TEAM123456",
            targetAppURLProvider: { appURL },
            terminateApp: {}
        )
        rogueManager.checkForUpdates(presentSheet: false)
        await rogueManager.waitUntilIdle()
        rogueManager.downloadAndInstallUpdate()
        await rogueManager.waitUntilIdle()
        #expect(rogueInstaller.preparedFiles.isEmpty)
        if case .failed(let msg) = rogueManager.state {
            #expect(msg.contains("Ed25519"))
        } else {
            Issue.record("Expected untrustedPublisher failure for wrong key signature, got \(rogueManager.state)")
        }

        // 3. No pinned public key AND no pinned TeamIdentifier -> fail closed.
        let signedRelease = try Self.makeRelease(tag: "v0.2.0", version: "0.2.0", expectedSHA256: validHash)
        let unpinnedInstaller = MockUpdateInstaller()
        let unpinnedManager = AppUpdateManager(
            service: MockUpdateService(releaseResult: .success(signedRelease), downloadSHA256: validHash),
            installer: unpinnedInstaller,
            currentVersion: "0.1.0",
            bundleIdentifier: "app.vela.macos",
            pinnedUpdatePublicKeyBase64: nil,
            pinnedTeamIdentifier: nil,
            targetAppURLProvider: { appURL },
            terminateApp: {}
        )
        unpinnedManager.checkForUpdates(presentSheet: false)
        await unpinnedManager.waitUntilIdle()
        unpinnedManager.downloadAndInstallUpdate()
        await unpinnedManager.waitUntilIdle()
        #expect(unpinnedInstaller.preparedFiles.isEmpty)
        if case .failed = unpinnedManager.state {
            // expected
        } else {
            Issue.record("Expected unpinned client to fail closed, got \(unpinnedManager.state)")
        }
    }

    @Test("DefaultAppUpdateInstaller parses codesign details and validates bundle version and publisher trust")
    func validateBundleEnforcesVersionAndPublisher() async throws {
        let adHocDetails = DefaultAppUpdateInstaller.parseCodesignDetails(
            """
            Identifier=app.vela.macos
            Signature=adhoc
            TeamIdentifier=not set
            """
        )
        #expect(adHocDetails.isAdHoc == true)
        #expect(adHocDetails.teamIdentifier == nil)

        let devIdDetails = DefaultAppUpdateInstaller.parseCodesignDetails(
            """
            Authority=Developer ID Application: Caleb Ruff (ABCDE12345)
            Signature size=8945
            TeamIdentifier=ABCDE12345
            """
        )
        #expect(devIdDetails.isAdHoc == false)
        #expect(devIdDetails.teamIdentifier == "ABCDE12345")

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-validate-bundle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let appURL = root.appendingPathComponent("Vela.app", isDirectory: true)
        let macOSDir = appURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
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
            <key>CFBundleShortVersionString</key><string>0.1.2</string>
            <key>CFBundleVersion</key><string>3</string>
        </dict></plist>
        """
        try Data(plist.utf8).write(to: appURL.appendingPathComponent("Contents/Info.plist"))

        let codesignProc = Process()
        codesignProc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        codesignProc.arguments = ["--force", "--deep", "--sign", "-", appURL.path]
        try codesignProc.run()
        codesignProc.waitUntilExit()
        try #require(codesignProc.terminationStatus == 0)

        let installer = DefaultAppUpdateInstaller()
        let v012 = try #require(SemanticVersion("0.1.2"))
        let v013 = try #require(SemanticVersion("0.1.3"))

        // Matching version + Ed25519 verified succeeds even on ad-hoc bundle when TeamIdentifier is not pinned.
        try await installer.validateBundle(
            at: appURL,
            expectedBundleIdentifier: "app.vela.macos",
            expectedVersion: v012,
            expectedTeamIdentifier: nil,
            hasVerifiedEd25519Signature: true
        )

        // Mismatched CFBundleShortVersionString vs expectedVersion must fail.
        await #expect(throws: AppUpdateError.self) {
            try await installer.validateBundle(
                at: appURL,
                expectedBundleIdentifier: "app.vela.macos",
                expectedVersion: v013,
                expectedTeamIdentifier: nil,
                hasVerifiedEd25519Signature: true
            )
        }

        // Ad-hoc bundle without Ed25519 verification must fail even if TeamIdentifier is requested.
        await #expect(throws: AppUpdateError.self) {
            try await installer.validateBundle(
                at: appURL,
                expectedBundleIdentifier: "app.vela.macos",
                expectedVersion: v012,
                expectedTeamIdentifier: "ABCDE12345",
                hasVerifiedEd25519Signature: false
            )
        }

        // Real Mach-O architecture checks: an arm64e-only executable rejects x86_64, and an x86_64-only executable rejects arm64.
        let armMachOProc = Process()
        armMachOProc.executableURL = URL(fileURLWithPath: "/usr/bin/lipo")
        armMachOProc.arguments = ["/usr/bin/true", "-thin", "arm64e", "-output", execURL.path]
        try armMachOProc.run()
        armMachOProc.waitUntilExit()
        if armMachOProc.terminationStatus == 0 {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execURL.path)
            let resignArm = Process()
            resignArm.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            resignArm.arguments = ["--force", "--deep", "--sign", "-", appURL.path]
            try resignArm.run()
            resignArm.waitUntilExit()
            try #require(resignArm.terminationStatus == 0)

            try await installer.validateBundle(
                at: appURL,
                expectedBundleIdentifier: "app.vela.macos",
                expectedVersion: v012,
                expectedTeamIdentifier: nil,
                hasVerifiedEd25519Signature: true,
                expectedArchitecture: .arm64
            )
            await #expect(throws: AppUpdateError.self) {
                try await installer.validateBundle(
                    at: appURL,
                    expectedBundleIdentifier: "app.vela.macos",
                    expectedVersion: v012,
                    expectedTeamIdentifier: nil,
                    hasVerifiedEd25519Signature: true,
                    expectedArchitecture: .x86_64
                )
            }
        }

        let x64MachOProc = Process()
        x64MachOProc.executableURL = URL(fileURLWithPath: "/usr/bin/lipo")
        x64MachOProc.arguments = ["/usr/bin/true", "-thin", "x86_64", "-output", execURL.path]
        try x64MachOProc.run()
        x64MachOProc.waitUntilExit()
        if x64MachOProc.terminationStatus == 0 {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execURL.path)
            let resignX64 = Process()
            resignX64.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            resignX64.arguments = ["--force", "--deep", "--sign", "-", appURL.path]
            try resignX64.run()
            resignX64.waitUntilExit()
            try #require(resignX64.terminationStatus == 0)

            try await installer.validateBundle(
                at: appURL,
                expectedBundleIdentifier: "app.vela.macos",
                expectedVersion: v012,
                expectedTeamIdentifier: nil,
                hasVerifiedEd25519Signature: true,
                expectedArchitecture: .x86_64
            )
            await #expect(throws: AppUpdateError.self) {
                try await installer.validateBundle(
                    at: appURL,
                    expectedBundleIdentifier: "app.vela.macos",
                    expectedVersion: v012,
                    expectedTeamIdentifier: nil,
                    hasVerifiedEd25519Signature: true,
                    expectedArchitecture: .arm64
                )
            }
        }
    }

    @Test("Cancelling download and retrying prevents stale cancellation/progress from corrupting the retry")
    func cancelAndRetryIsolatesActiveTaskID() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-upd-retry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let appURL = root.appendingPathComponent("Vela.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)

        final class GateBox: @unchecked Sendable {
            private let lock = NSLock()
            private var cont: CheckedContinuation<Void, Never>?
            private var arrivedCont: CheckedContinuation<Void, Never>?
            private var arrived = false

            func markArrivedAndWait() async {
                await withCheckedContinuation { continuation in
                    var notifyArrived: CheckedContinuation<Void, Never>?
                    lock.withLock {
                        arrived = true
                        cont = continuation
                        notifyArrived = arrivedCont
                        arrivedCont = nil
                    }
                    notifyArrived?.resume()
                }
            }

            func waitForArrival() async {
                await withCheckedContinuation { continuation in
                    let already: Bool = lock.withLock {
                        if arrived { return true }
                        arrivedCont = continuation
                        return false
                    }
                    if already { continuation.resume() }
                }
            }

            func release() {
                let continuation: CheckedContinuation<Void, Never>? = lock.withLock {
                    let c = cont
                    cont = nil
                    return c
                }
                continuation?.resume()
            }
        }

        let firstAttemptGate = GateBox()
        let secondAttemptGate = GateBox()
        let validHash = String(repeating: "7", count: 64)
        let release = try Self.makeRelease(tag: "v0.2.0", version: "0.2.0", expectedSHA256: validHash)

        let service = MockUpdateService(releaseResult: .success(release), downloadSHA256: validHash) { attempt, _, destDir, filename, _, onProgress in
            try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
            let fileURL = destDir.appendingPathComponent(filename)
            try Data("mock-dmg".utf8).write(to: fileURL)

            if attempt == 1 {
                onProgress(0.2)
                await firstAttemptGate.markArrivedAndWait()
                // Simulate late progress callback + cancellation unwind after retry started.
                onProgress(0.99)
                throw CancellationError()
            } else {
                onProgress(0.4)
                await secondAttemptGate.markArrivedAndWait()
                onProgress(1.0)
                return (fileURL, validHash)
            }
        }

        let installer = MockUpdateInstaller()
        var terminateCalls = 0
        let manager = AppUpdateManager(
            service: service,
            installer: installer,
            currentVersion: "0.1.0",
            bundleIdentifier: "app.vela.macos",
            pinnedUpdatePublicKeyBase64: Self.testPublicKeyBase64,
            pinnedTeamIdentifier: nil,
            targetAppURLProvider: { appURL },
            terminateApp: { terminateCalls += 1 }
        )

        manager.checkForUpdates(presentSheet: false)
        await manager.waitUntilIdle()

        // Start attempt #1 and cancel it before unwinding finishes.
        manager.downloadAndInstallUpdate()
        await firstAttemptGate.waitForArrival()
        manager.cancelDownload()
        #expect(manager.state == .available(release))

        // Start retry #2 BEFORE attempt #1 has unwound.
        manager.downloadAndInstallUpdate()
        await secondAttemptGate.waitForArrival()
        if case .downloading(_, let progress) = manager.state {
            #expect(progress == 0.4)
        } else {
            Issue.record("Expected .downloading for attempt #2, got \(manager.state)")
        }

        // Unwind attempt #1 while attempt #2 is still downloading -> retry #2 must NOT revert to .available!
        firstAttemptGate.release()
        try await Task.sleep(for: .milliseconds(30))
        if case .downloading(_, let progress) = manager.state {
            #expect(progress == 0.4)
        } else {
            Issue.record("Stale attempt #1 corrupted attempt #2 state: \(manager.state)")
        }

        // Finish attempt #2 -> installs cleanly.
        secondAttemptGate.release()
        await manager.waitUntilIdle()
        #expect(installer.preparedFiles.count == 1)
        #expect(terminateCalls == 1)
        if let handoffDir = installer.launchedTargets.first?.workDir {
            try? FileManager.default.removeItem(at: handoffDir)
        }
    }

    @Test("checkForUpdates reports an error when newer release lacks compatible assets instead of claiming up-to-date")
    func checkForUpdatesDistinguishesNoCompatibleAsset() async throws {
        let htmlURL = URL(string: "https://github.com/calebruff/native_macos_yt/releases/tag/v0.3.0")!
        let semver = try #require(SemanticVersion("0.3.0"))
        let service = MockUpdateService(
            lookupResult: .success(.noCompatibleAsset(tagName: "v0.3.0", version: semver, htmlURL: htmlURL))
        )
        let manager = AppUpdateManager(
            service: service,
            installer: MockUpdateInstaller(),
            currentVersion: "0.1.0",
            bundleIdentifier: "app.vela.macos"
        )

        manager.checkForUpdates(presentSheet: false)
        await manager.waitUntilIdle()
        if case .failed(let message) = manager.state {
            #expect(message.contains("v0.3.0"))
        } else {
            Issue.record("Expected .failed when newer release has no compatible asset, got \(manager.state)")
        }
    }

    @Test("apply_update.sh rolls back atomically on failed launch and preserves app when confirmed by launch marker")
    func applyUpdateScriptRollbackAndLaunchConfirmation() async throws {
        final class UncheckedProcessBox: @unchecked Sendable {
            let process: Process
            init(_ process: Process) { self.process = process }
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-apply-rollback-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Failed launch (launcher does NOT write launch.ok) -> must roll back to "old-plist" and clean temp dirs.
        let targetApp1 = root.appendingPathComponent("VelaRollback.app", isDirectory: true)
        try FileManager.default.createDirectory(at: targetApp1.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try Data("old-plist".utf8).write(to: targetApp1.appendingPathComponent("Contents/Info.plist"))

        let workDir1 = root.appendingPathComponent("work1", isDirectory: true)
        let stagedApp1 = workDir1.appendingPathComponent("Vela.app", isDirectory: true)
        try FileManager.default.createDirectory(at: stagedApp1.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try Data("broken-new-plist".utf8).write(to: stagedApp1.appendingPathComponent("Contents/Info.plist"))

        let script1 = workDir1.appendingPathComponent("apply_update.sh")
        let scriptSource = DefaultAppUpdateInstaller.makeApplyUpdateScript()
        #expect(scriptSource.contains("renamex_np"))
        #expect(scriptSource.contains("atomic_swap"))
        #expect(!scriptSource.contains("mv \"$TARGET_APP\" \"$BACKUP_APP\""))

        let failLauncher = root.appendingPathComponent("fail_launch.sh")
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: failLauncher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: failLauncher.path)

        try DefaultAppUpdateInstaller.makeApplyUpdateScriptForTesting(
            launchTicks: 2,
            launchCommandPath: failLauncher.path
        ).write(to: script1, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script1.path)

        let proc1 = Process()
        proc1.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc1.arguments = [script1.path, "99999999", targetApp1.path, stagedApp1.path, workDir1.path]
        proc1.environment = DefaultAppUpdateInstaller.makeMinimalHelperEnvironment()

        let box1 = UncheckedProcessBox(proc1)
        let exit1 = try await Task.detached {
            try box1.process.run()
            box1.process.waitUntilExit()
            return box1.process.terminationStatus
        }.value
        #expect(exit1 == 1)
        #expect(try String(contentsOf: targetApp1.appendingPathComponent("Contents/Info.plist"), encoding: .utf8) == "old-plist")
        #expect(!FileManager.default.fileExists(atPath: workDir1.path))
        let staleFiles1 = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.contains("VelaRollback.app.vela-") }
        #expect(staleFiles1.isEmpty)

        // 2. Launch writes marker via AppUpdateManager.writeUpdateLaunchMarkerIfRequested -> keeps "new-plist" and removes backup.
        let markerWorkDir = root.appendingPathComponent("work-marker", isDirectory: true)
        try FileManager.default.createDirectory(at: markerWorkDir, withIntermediateDirectories: true)
        let expectedMarker = markerWorkDir.appendingPathComponent("launch.ok")
        AppUpdateManager.writeUpdateLaunchMarkerIfRequested(
            arguments: ["Vela", "--vela-update-marker", expectedMarker.path],
            allowedTempDirectories: [root]
        )
        #expect(FileManager.default.fileExists(atPath: expectedMarker.path))

        // Path outside allowed temp directory must be ignored safely.
        let disallowedMarker = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("launch.ok")
        AppUpdateManager.writeUpdateLaunchMarkerIfRequested(
            arguments: ["Vela", "--vela-update-marker", disallowedMarker.path],
            allowedTempDirectories: [root]
        )
        #expect(expectedMarker.path != disallowedMarker.path)

        let workDir2 = root.appendingPathComponent("work2", isDirectory: true)
        let stagedApp2 = workDir2.appendingPathComponent("Vela.app", isDirectory: true)
        try FileManager.default.createDirectory(at: stagedApp2.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try Data("new-plist".utf8).write(to: stagedApp2.appendingPathComponent("Contents/Info.plist"))

        let okLauncher = root.appendingPathComponent("ok_launch.sh")
        try Data("#!/bin/sh\nmkdir -p \"$(dirname \"$2\")\"\necho ok > \"$2\"\nexit 0\n".utf8).write(to: okLauncher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: okLauncher.path)

        let script2 = workDir2.appendingPathComponent("apply_update.sh")
        try DefaultAppUpdateInstaller.makeApplyUpdateScriptForTesting(
            launchTicks: 5,
            launchCommandPath: okLauncher.path
        ).write(to: script2, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script2.path)

        let proc2 = Process()
        proc2.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc2.arguments = [script2.path, "99999999", targetApp1.path, stagedApp2.path, workDir2.path]
        proc2.environment = DefaultAppUpdateInstaller.makeMinimalHelperEnvironment()

        let box2 = UncheckedProcessBox(proc2)
        let exit2 = try await Task.detached {
            try box2.process.run()
            box2.process.waitUntilExit()
            return box2.process.terminationStatus
        }.value
        #expect(exit2 == 0)
        #expect(try String(contentsOf: targetApp1.appendingPathComponent("Contents/Info.plist"), encoding: .utf8) == "new-plist")
        #expect(!FileManager.default.fileExists(atPath: workDir2.path))
        let staleFiles2 = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.contains("VelaRollback.app.vela-") }
        #expect(staleFiles2.isEmpty)
    }

    @Test("apply_update.sh restores missing target and preserves backup copy if rollback swap fails")
    func applyUpdateScriptPreservesBackupWhenRollbackFailsOrTargetMoved() async throws {
        final class UncheckedProcessBox: @unchecked Sendable {
            let process: Process
            init(_ process: Process) { self.process = process }
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-rollback-safety-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let targetMoved = root.appendingPathComponent("VelaMoved.app", isDirectory: true)
        let targetLocked = root.appendingPathComponent("VelaLocked.app", isDirectory: true)
        defer {
            let unlock = Process()
            unlock.executableURL = URL(fileURLWithPath: "/usr/bin/chflags")
            unlock.arguments = ["-R", "nouchg", root.path]
            try? unlock.run()
            unlock.waitUntilExit()
            try? FileManager.default.removeItem(at: root)
        }

        // Case A: Target .app is moved away before rollback -> rollback moves backup copy back to TARGET_APP.
        try FileManager.default.createDirectory(at: targetMoved.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try Data("original-moved".utf8).write(to: targetMoved.appendingPathComponent("Contents/Info.plist"))

        let workDirA = root.appendingPathComponent("workA", isDirectory: true)
        let stagedA = workDirA.appendingPathComponent("Vela.app", isDirectory: true)
        try FileManager.default.createDirectory(at: stagedA.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try Data("new-failed".utf8).write(to: stagedA.appendingPathComponent("Contents/Info.plist"))

        let moveLauncher = root.appendingPathComponent("move_launcher.sh")
        let movedAsidePath = root.appendingPathComponent("MovedAside.app").path
        try Data("#!/bin/sh\n/bin/mv \"$1\" \"\(movedAsidePath)\"\nexit 1\n".utf8).write(to: moveLauncher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: moveLauncher.path)

        let scriptA = workDirA.appendingPathComponent("apply_update.sh")
        try DefaultAppUpdateInstaller.makeApplyUpdateScriptForTesting(
            launchTicks: 2,
            launchCommandPath: moveLauncher.path
        ).write(to: scriptA, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptA.path)

        let procA = Process()
        procA.executableURL = URL(fileURLWithPath: "/bin/sh")
        procA.arguments = [scriptA.path, "99999999", targetMoved.path, stagedA.path, workDirA.path]
        procA.environment = DefaultAppUpdateInstaller.makeMinimalHelperEnvironment()

        let boxA = UncheckedProcessBox(procA)
        let exitA = try await Task.detached {
            try boxA.process.run()
            boxA.process.waitUntilExit()
            return boxA.process.terminationStatus
        }.value
        #expect(exitA == 1)
        #expect(try String(contentsOf: targetMoved.appendingPathComponent("Contents/Info.plist"), encoding: .utf8) == "original-moved")
        #expect(!FileManager.default.fileExists(atPath: workDirA.path))

        // Case B: Target .app becomes immutable so atomic_swap fails on rollback -> last working backup copy MUST NOT be deleted.
        try FileManager.default.createDirectory(at: targetLocked.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try Data("original-locked".utf8).write(to: targetLocked.appendingPathComponent("Contents/Info.plist"))

        let workDirB = root.appendingPathComponent("workB", isDirectory: true)
        let stagedB = workDirB.appendingPathComponent("Vela.app", isDirectory: true)
        try FileManager.default.createDirectory(at: stagedB.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try Data("new-locked".utf8).write(to: stagedB.appendingPathComponent("Contents/Info.plist"))

        let lockLauncher = root.appendingPathComponent("lock_launcher.sh")
        try Data("#!/bin/sh\n/usr/bin/chflags uchg \"$1\"\nexit 1\n".utf8).write(to: lockLauncher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: lockLauncher.path)

        let scriptB = workDirB.appendingPathComponent("apply_update.sh")
        try DefaultAppUpdateInstaller.makeApplyUpdateScriptForTesting(
            launchTicks: 2,
            launchCommandPath: lockLauncher.path
        ).write(to: scriptB, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptB.path)

        let procB = Process()
        procB.executableURL = URL(fileURLWithPath: "/bin/sh")
        procB.arguments = [scriptB.path, "99999999", targetLocked.path, stagedB.path, workDirB.path]
        procB.environment = DefaultAppUpdateInstaller.makeMinimalHelperEnvironment()

        let boxB = UncheckedProcessBox(procB)
        let exitB = try await Task.detached {
            try boxB.process.run()
            boxB.process.waitUntilExit()
            return boxB.process.terminationStatus
        }.value
        #expect(exitB == 1)

        let backupNames = try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { $0.hasPrefix("VelaLocked.app.vela-new.") }
        #expect(backupNames.count == 1)
        if let backupName = backupNames.first {
            let preservedPlist = root.appendingPathComponent(backupName).appendingPathComponent("Contents/Info.plist")
            #expect(try String(contentsOf: preservedPlist, encoding: .utf8) == "original-locked")
        }
    }
}
