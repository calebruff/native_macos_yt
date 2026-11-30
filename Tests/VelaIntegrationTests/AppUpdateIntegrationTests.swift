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
        private var releaseResult: Result<AppReleaseInfo?, Error>
        private var downloadSHA256: String
        private var _downloadCount = 0

        var downloadCount: Int {
            lock.withLock { _downloadCount }
        }

        init(releaseResult: Result<AppReleaseInfo?, Error>, downloadSHA256: String = String(repeating: "c", count: 64)) {
            self.releaseResult = releaseResult
            self.downloadSHA256 = downloadSHA256
        }

        func fetchLatestRelease(includePrereleases: Bool) async throws -> AppReleaseInfo? {
            let res = lock.withLock { releaseResult }
            return try res.get()
        }

        func downloadAsset(
            from url: URL,
            destinationDirectory: URL,
            filename: String,
            expectedBytes: Int64,
            onProgress: @escaping @Sendable (Double?) -> Void
        ) async throws -> (fileURL: URL, sha256Hex: String) {
            let hash = lock.withLock {
                _downloadCount += 1
                return downloadSHA256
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
        private var _preparedFiles: [URL] = []
        private var _launchedTargets: [(staged: URL, target: URL, workDir: URL, pid: Int32)] = []

        var preparedFiles: [URL] {
            lock.withLock { _preparedFiles }
        }

        var launchedTargets: [(staged: URL, target: URL, workDir: URL, pid: Int32)] {
            lock.withLock { _launchedTargets }
        }

        func prepareReplacementBundle(
            downloadedFileURL: URL,
            workDirectoryURL: URL,
            expectedBundleIdentifier: String
        ) async throws -> URL {
            lock.withLock {
                _preparedFiles.append(downloadedFileURL)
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

    private static func makeRelease(
        tag: String,
        version: String,
        expectedSHA256: String? = String(repeating: "c", count: 64)
    ) throws -> AppReleaseInfo {
        let semver = try #require(SemanticVersion(version))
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
            expectedSHA256: expectedSHA256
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
        try DefaultAppUpdateInstaller.makeApplyUpdateScript().write(to: scriptURL, atomically: true, encoding: .utf8)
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
        var env = ProcessInfo.processInfo.environment
        env["VELA_UPDATE_SKIP_OPEN"] = "1"
        process.environment = env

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
        try DefaultAppUpdateInstaller.makeApplyUpdateScript().write(to: scriptURL, atomically: true, encoding: .utf8)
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
        var env = ProcessInfo.processInfo.environment
        env["VELA_UPDATE_GRACE_TICKS"] = "3"
        env["VELA_UPDATE_TERM_TICKS"] = "3"
        env["VELA_UPDATE_KILL_TICKS"] = "20"
        env["VELA_UPDATE_SKIP_OPEN"] = "1"
        applyProcess.environment = env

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
}
