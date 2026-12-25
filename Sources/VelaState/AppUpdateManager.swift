import AppKit
import Darwin
import Foundation
import Observation
import VelaCore

public enum AppUpdateState: Equatable, Sendable {
    case idle
    case checking
    case upToDate(currentVersion: String)
    case available(AppReleaseInfo)
    case downloading(AppReleaseInfo, progress: Double?)
    case installing(AppReleaseInfo, stage: String)
    case failed(String)
}

public struct CodesignDetails: Equatable, Sendable {
    public let signature: String?
    public let teamIdentifier: String?

    public var isAdHoc: Bool {
        signature?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "adhoc"
    }

    public init(signature: String?, teamIdentifier: String?) {
        self.signature = signature
        self.teamIdentifier = teamIdentifier
    }
}

public protocol AppUpdateInstaller: Sendable {
    func prepareReplacementBundle(
        downloadedFileURL: URL,
        workDirectoryURL: URL,
        expectedBundleIdentifier: String,
        expectedVersion: SemanticVersion,
        expectedTeamIdentifier: String?,
        hasVerifiedEd25519Signature: Bool
    ) async throws -> URL

    func launchReplaceAndRelaunch(
        stagedAppURL: URL,
        targetAppURL: URL,
        workDirectoryURL: URL,
        currentPID: Int32
    ) throws
}

public struct DefaultAppUpdateInstaller: AppUpdateInstaller {
    public init() {}

    public func prepareReplacementBundle(
        downloadedFileURL: URL,
        workDirectoryURL: URL,
        expectedBundleIdentifier: String,
        expectedVersion: SemanticVersion,
        expectedTeamIdentifier: String?,
        hasVerifiedEd25519Signature: Bool
    ) async throws -> URL {
        let ext = downloadedFileURL.pathExtension.lowercased()
        let stagedAppURL = workDirectoryURL.appendingPathComponent("Vela.app", isDirectory: true)
        try? FileManager.default.removeItem(at: stagedAppURL)

        switch ext {
        case "dmg":
            try await extractFromDMG(downloadedFileURL, into: stagedAppURL, workDirectoryURL: workDirectoryURL, expectedBundleIdentifier: expectedBundleIdentifier)
        case "zip":
            try await extractFromZIP(downloadedFileURL, into: stagedAppURL, workDirectoryURL: workDirectoryURL, expectedBundleIdentifier: expectedBundleIdentifier)
        default:
            throw AppUpdateError.extractionFailed("Неподдерживаемый формат файла: .\(ext)")
        }

        try await validateBundle(
            at: stagedAppURL,
            expectedBundleIdentifier: expectedBundleIdentifier,
            expectedVersion: expectedVersion,
            expectedTeamIdentifier: expectedTeamIdentifier,
            hasVerifiedEd25519Signature: hasVerifiedEd25519Signature
        )
        return stagedAppURL
    }

    public func launchReplaceAndRelaunch(
        stagedAppURL: URL,
        targetAppURL: URL,
        workDirectoryURL: URL,
        currentPID: Int32
    ) throws {
        let scriptURL = workDirectoryURL.appendingPathComponent("apply_update.sh")
        let scriptText = Self.makeApplyUpdateScript()
        do {
            try scriptText.write(to: scriptURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
        } catch {
            throw AppUpdateError.launchHelperFailed(error.localizedDescription)
        }

        let env = Self.makeMinimalHelperEnvironment()
        _ = try Self.spawnDetachedHelper(
            executablePath: "/bin/sh",
            arguments: [
                scriptURL.path,
                String(currentPID),
                targetAppURL.path,
                stagedAppURL.path,
                workDirectoryURL.path
            ],
            environment: env
        )
    }

    @discardableResult
    internal static func spawnDetachedHelper(
        executablePath: String,
        arguments: [String],
        environment: [String: String]
    ) throws -> pid_t {
        var fileActions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&fileActions) == 0 else {
            throw AppUpdateError.launchHelperFailed("posix_spawn_file_actions_init failed")
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        _ = posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        _ = posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        _ = posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else {
            throw AppUpdateError.launchHelperFailed("posix_spawnattr_init failed")
        }
        defer { posix_spawnattr_destroy(&attr) }

        let spawnFlags = Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)
        guard posix_spawnattr_setflags(&attr, spawnFlags) == 0 else {
            throw AppUpdateError.launchHelperFailed("posix_spawnattr_setflags failed")
        }

        let argvStrings = [executablePath] + arguments
        let envStrings = environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }

        var argvPtrs: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
        argvPtrs.append(nil)
        defer {
            for ptr in argvPtrs {
                if let ptr { free(ptr) }
            }
        }

        var envPtrs: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) }
        envPtrs.append(nil)
        defer {
            for ptr in envPtrs {
                if let ptr { free(ptr) }
            }
        }

        var childPID: pid_t = 0
        let rc = posix_spawn(&childPID, executablePath, &fileActions, &attr, &argvPtrs, &envPtrs)
        guard rc == 0 else {
            let reason = String(cString: strerror(rc))
            throw AppUpdateError.launchHelperFailed("posix_spawn failed (\(rc)): \(reason)")
        }
        return childPID
    }

    public static func makeMinimalHelperEnvironment(
        sourceEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectoryPath: String = FileManager.default.homeDirectoryForCurrentUser.path,
        temporaryDirectoryPath: String = NSTemporaryDirectory()
    ) -> [String: String] {
        let resolvedHome = sourceEnvironment["HOME"]
            .flatMap { $0.isEmpty ? nil : $0 } ?? homeDirectoryPath
        let resolvedTmpDir = sourceEnvironment["TMPDIR"]
            .flatMap { $0.isEmpty ? nil : $0 } ?? temporaryDirectoryPath
        return [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": resolvedHome,
            "TMPDIR": resolvedTmpDir
        ]
    }

    public static func makeApplyUpdateScript() -> String {
        renderApplyUpdateScript(
            graceTicks: 50,
            termTicks: 30,
            killTicks: 20,
            launchTicks: 250,
            skipOpen: false,
            customLaunchCommandPath: nil,
            rollbackLaunchCommandPath: nil
        )
    }

    #if DEBUG
    internal static func makeApplyUpdateScriptForTesting(
        graceTicks: Int = 50,
        termTicks: Int = 30,
        killTicks: Int = 20,
        launchTicks: Int = 250,
        skipOpen: Bool = false,
        launchCommandPath: String? = nil,
        rollbackLaunchCommandPath: String? = nil
    ) -> String {
        renderApplyUpdateScript(
            graceTicks: max(1, graceTicks),
            termTicks: max(1, termTicks),
            killTicks: max(1, killTicks),
            launchTicks: max(1, launchTicks),
            skipOpen: skipOpen,
            customLaunchCommandPath: launchCommandPath,
            rollbackLaunchCommandPath: rollbackLaunchCommandPath
        )
    }
    #endif

    private static func posixSingleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func renderApplyUpdateScript(
        graceTicks: Int,
        termTicks: Int,
        killTicks: Int,
        launchTicks: Int,
        skipOpen: Bool,
        customLaunchCommandPath: String?,
        rollbackLaunchCommandPath: String?
    ) -> String {
        let relaunchFallbackBody: String
        if skipOpen {
            relaunchFallbackBody = "    return 0"
        } else if let rollbackLaunchCommandPath, !rollbackLaunchCommandPath.isEmpty {
            let quoted = posixSingleQuoted(rollbackLaunchCommandPath)
            relaunchFallbackBody = """
                if [ -e "$TARGET_APP" ]; then
                    \(quoted) "$TARGET_APP" >/dev/null 2>&1 || true
                fi
            """
        } else if customLaunchCommandPath != nil {
            relaunchFallbackBody = "    return 0"
        } else {
            relaunchFallbackBody = """
                if [ -e "$TARGET_APP" ]; then
                    /usr/bin/open -n "$TARGET_APP" >/dev/null 2>&1 || true
                fi
            """
        }

        let terminateTargetBody: String
        if skipOpen || (customLaunchCommandPath != nil && rollbackLaunchCommandPath == nil) {
            terminateTargetBody = "    return 0"
        } else {
            terminateTargetBody = """
                if [ -n "$TARGET_APP" ]; then
                    /usr/bin/pkill -TERM -f "$TARGET_APP/Contents/MacOS/" 2>/dev/null || true
                    /bin/sleep 0.2
                    /usr/bin/pkill -KILL -f "$TARGET_APP/Contents/MacOS/" 2>/dev/null || true
                fi
            """
        }

        let launchSection: String
        if skipOpen {
            launchSection = ""
        } else {
            let launchCommandLine: String
            if let customLaunchCommandPath, !customLaunchCommandPath.isEmpty {
                let quoted = posixSingleQuoted(customLaunchCommandPath)
                launchCommandLine = "if ! \(quoted) \"$TARGET_APP\" \"$LAUNCH_MARKER\"; then"
            } else {
                launchCommandLine = "if ! /usr/bin/open -n \"$TARGET_APP\" --args --vela-update-marker \"$LAUNCH_MARKER\"; then"
            }
            launchSection = """

            /bin/sleep 0.2
            \(launchCommandLine)
                terminate_unverified_target
                rollback_to_backup
                relaunch_existing_target
                IN_SWAP=0
                exit 1
            fi

            launched=0
            j=0
            while [ "$j" -lt "$LAUNCH_TICKS" ]; do
                if [ -f "$LAUNCH_MARKER" ]; then
                    launched=1
                    break
                fi
                j=$((j + 1))
                /bin/sleep 0.1
            done

            if [ "$launched" -ne 1 ]; then
                terminate_unverified_target
                rollback_to_backup
                relaunch_existing_target
                IN_SWAP=0
                exit 1
            fi
            """
        }

        return """
        #!/bin/sh
        set -eu
        DEFERRED_TERM=0
        IN_SWAP=0
        handle_term() {
            DEFERRED_TERM=1
            if [ "$IN_SWAP" -eq 0 ]; then
                return 0
            fi
        }
        trap '' HUP
        trap 'handle_term' TERM

        OLD_PID="$1"
        TARGET_APP="$2"
        STAGED_APP="$3"
        WORK_DIR="$4"

        GRACE_TICKS=\(graceTicks)
        TERM_TICKS=\(termTicks)
        KILL_TICKS=\(killTicks)
        LAUNCH_TICKS=\(launchTicks)

        wait_for_exit() {
            max_ticks="$1"
            i=0
            while kill -0 "$OLD_PID" 2>/dev/null; do
                i=$((i + 1))
                if [ "$i" -ge "$max_ticks" ]; then
                    return 1
                fi
                /bin/sleep 0.1
            done
            return 0
        }

        relaunch_existing_target() {
        \(relaunchFallbackBody)
        }

        terminate_unverified_target() {
        \(terminateTargetBody)
        }

        if [ "$OLD_PID" -gt 1 ] 2>/dev/null; then
            if ! wait_for_exit "$GRACE_TICKS"; then
                /bin/kill -TERM "$OLD_PID" 2>/dev/null || true
                if ! wait_for_exit "$TERM_TICKS"; then
                    /bin/kill -KILL "$OLD_PID" 2>/dev/null || true
                    wait_for_exit "$KILL_TICKS" || true
                fi
            fi
        fi

        NEW_APP="${TARGET_APP}.vela-new.$$"
        LAUNCH_MARKER="$WORK_DIR/launch.ok"

        atomic_swap() {
            /usr/bin/osascript -l JavaScript -e 'ObjC.import("stdio"); ObjC.import("stdlib"); function run(argv) { var rc = $.renamex_np(argv[0], argv[1], 2); if (rc !== 0) { $.exit(1); } }' "$1" "$2" >/dev/null 2>&1
        }

        IN_SWAP=1
        /bin/rm -rf "$NEW_APP" "$LAUNCH_MARKER"

        if ! /usr/bin/ditto "$STAGED_APP" "$NEW_APP"; then
            /bin/rm -rf "$NEW_APP" "$WORK_DIR"
            relaunch_existing_target
            IN_SWAP=0
            exit 1
        fi
        /usr/bin/xattr -dr com.apple.quarantine "$NEW_APP" 2>/dev/null || true

        HAD_ORIGINAL=0
        if [ -e "$TARGET_APP" ]; then
            HAD_ORIGINAL=1
            if ! atomic_swap "$NEW_APP" "$TARGET_APP"; then
                /bin/rm -rf "$NEW_APP" "$WORK_DIR"
                relaunch_existing_target
                IN_SWAP=0
                exit 1
            fi
        else
            if ! /bin/mv "$NEW_APP" "$TARGET_APP"; then
                /bin/rm -rf "$NEW_APP" "$WORK_DIR"
                IN_SWAP=0
                exit 1
            fi
        fi

        rollback_to_backup() {
            if [ "$HAD_ORIGINAL" -eq 1 ]; then
                if [ -e "$NEW_APP" ]; then
                    if [ -e "$TARGET_APP" ]; then
                        if atomic_swap "$NEW_APP" "$TARGET_APP"; then
                            /bin/rm -rf "$NEW_APP" "$WORK_DIR"
                        else
                            /bin/rm -rf "$WORK_DIR"
                        fi
                    else
                        if /bin/mv "$NEW_APP" "$TARGET_APP"; then
                            /bin/rm -rf "$WORK_DIR"
                        else
                            /bin/rm -rf "$WORK_DIR"
                        fi
                    fi
                else
                    /bin/rm -rf "$WORK_DIR"
                fi
            else
                /bin/rm -rf "$TARGET_APP" "$NEW_APP" "$WORK_DIR"
            fi
        }\(launchSection)

        /bin/rm -rf "$NEW_APP" "$WORK_DIR"
        IN_SWAP=0
        exit 0
        """
    }

    private static func isMountedVolume(at mountPoint: URL, parentDirectory: URL) -> Bool {
        var mountStat = stat()
        var parentStat = stat()
        guard stat(mountPoint.path, &mountStat) == 0,
              stat(parentDirectory.path, &parentStat) == 0 else {
            return false
        }
        return mountStat.st_dev != parentStat.st_dev
    }

    private func extractFromDMG(
        _ dmgURL: URL,
        into stagedAppURL: URL,
        workDirectoryURL: URL,
        expectedBundleIdentifier: String
    ) async throws {
        let mountPoint = workDirectoryURL.appendingPathComponent("mnt", isDirectory: true)
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)

        defer {
            if Self.isMountedVolume(at: mountPoint, parentDirectory: workDirectoryURL) {
                let detach = Process()
                detach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                detach.arguments = ["detach", mountPoint.path, "-quiet"]
                try? detach.run()
                detach.waitUntilExit()
                if detach.terminationStatus != 0 {
                    let forceDetach = Process()
                    forceDetach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                    forceDetach.arguments = ["detach", mountPoint.path, "-force", "-quiet"]
                    try? forceDetach.run()
                    forceDetach.waitUntilExit()
                }
            }
        }

        let attachResult = try await Self.runProcess(
            executablePath: "/usr/bin/hdiutil",
            arguments: [
                "attach", dmgURL.path,
                "-readonly", "-noverify", "-noautoopen", "-nobrowse",
                "-mountpoint", mountPoint.path
            ]
        )
        guard attachResult.exitCode == 0 else {
            throw AppUpdateError.extractionFailed(attachResult.stderr.isEmpty ? "Не удалось смонтировать образ .dmg" : attachResult.stderr)
        }

        guard let sourceApp = findAppBundle(in: mountPoint, expectedBundleIdentifier: expectedBundleIdentifier) else {
            throw AppUpdateError.invalidAppBundle("В образе .dmg не найдено приложение Vela.app.")
        }

        let copyResult = try await Self.runProcess(
            executablePath: "/usr/bin/ditto",
            arguments: [sourceApp.path, stagedAppURL.path]
        )
        guard copyResult.exitCode == 0 else {
            throw AppUpdateError.extractionFailed(copyResult.stderr.isEmpty ? "Не удалось скопировать Vela.app из образа" : copyResult.stderr)
        }
    }

    private func extractFromZIP(
        _ zipURL: URL,
        into stagedAppURL: URL,
        workDirectoryURL: URL,
        expectedBundleIdentifier: String
    ) async throws {
        let unzipDir = workDirectoryURL.appendingPathComponent("unzip", isDirectory: true)
        try FileManager.default.createDirectory(at: unzipDir, withIntermediateDirectories: true)

        let unzipResult = try await Self.runProcess(
            executablePath: "/usr/bin/ditto",
            arguments: ["-xk", zipURL.path, unzipDir.path]
        )
        guard unzipResult.exitCode == 0 else {
            throw AppUpdateError.extractionFailed(unzipResult.stderr.isEmpty ? "Не удалось распаковать архив .zip" : unzipResult.stderr)
        }

        guard let sourceApp = findAppBundle(in: unzipDir, expectedBundleIdentifier: expectedBundleIdentifier) else {
            throw AppUpdateError.invalidAppBundle("В архиве не найдено приложение Vela.app.")
        }

        let copyResult = try await Self.runProcess(
            executablePath: "/usr/bin/ditto",
            arguments: [sourceApp.path, stagedAppURL.path]
        )
        guard copyResult.exitCode == 0 else {
            throw AppUpdateError.extractionFailed(copyResult.stderr.isEmpty ? "Не удалось подготовить Vela.app из архива" : copyResult.stderr)
        }
    }

    private func findAppBundle(in directory: URL, expectedBundleIdentifier: String) -> URL? {
        let preferred = directory.appendingPathComponent("Vela.app", isDirectory: true)
        if let preferredValues = try? preferred.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
           preferredValues.isDirectory == true,
           preferredValues.isSymbolicLink != true {
            return preferred
        }

        guard let items = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        for item in items where item.pathExtension.lowercased() == "app" {
            guard let itemValues = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  itemValues.isDirectory == true,
                  itemValues.isSymbolicLink != true else {
                continue
            }
            let plistURL = item.appendingPathComponent("Contents/Info.plist")
            if let plistValues = try? plistURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
               plistValues.isRegularFile == true,
               plistValues.isSymbolicLink != true,
               let dict = NSDictionary(contentsOf: plistURL),
               let bundleID = dict["CFBundleIdentifier"] as? String,
               bundleID == expectedBundleIdentifier {
                return item
            }
        }
        return nil
    }

    public static func isValidBundleIdentifier(_ bundleIdentifier: String) -> Bool {
        guard !bundleIdentifier.isEmpty, bundleIdentifier.utf8.count <= 255 else {
            return false
        }
        guard !bundleIdentifier.hasPrefix("."),
              !bundleIdentifier.hasSuffix("."),
              !bundleIdentifier.contains("..") else {
            return false
        }
        for byte in bundleIdentifier.utf8 {
            let isUpper = byte >= 65 && byte <= 90
            let isLower = byte >= 97 && byte <= 122
            let isDigit = byte >= 48 && byte <= 57
            let isAllowedPunct = byte == 46 || byte == 45 || byte == 95
            if !(isUpper || isLower || isDigit || isAllowedPunct) {
                return false
            }
        }
        return true
    }

    public static func isValidTeamIdentifier(_ teamIdentifier: String) -> Bool {
        guard teamIdentifier.utf8.count == 10 else { return false }
        for byte in teamIdentifier.utf8 {
            let isUpper = byte >= 65 && byte <= 90
            let isDigit = byte >= 48 && byte <= 57
            if !(isUpper || isDigit) {
                return false
            }
        }
        return true
    }

    public static func makeAppleDeveloperIDRequirement(
        bundleIdentifier: String,
        teamIdentifier: String
    ) -> String? {
        guard isValidBundleIdentifier(bundleIdentifier),
              isValidTeamIdentifier(teamIdentifier) else {
            return nil
        }
        return #"anchor apple generic and identifier "\#(bundleIdentifier)" and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.13] and certificate leaf[subject.OU] = "\#(teamIdentifier)""#
    }

    internal static func codesignVerifyArguments(
        for appURL: URL,
        expectedBundleIdentifier: String,
        expectedTeamIdentifier: String?,
        hasVerifiedEd25519Signature: Bool
    ) throws -> [String] {
        guard isValidBundleIdentifier(expectedBundleIdentifier) else {
            throw AppUpdateError.invalidAppBundle("Некорректный CFBundleIdentifier: \(expectedBundleIdentifier).")
        }

        let cleanedTeam = expectedTeamIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasPinnedTeam = (cleanedTeam?.isEmpty == false)

        if hasPinnedTeam {
            guard let teamID = cleanedTeam,
                  let requirement = makeAppleDeveloperIDRequirement(
                    bundleIdentifier: expectedBundleIdentifier,
                    teamIdentifier: teamID
                  ) else {
                throw AppUpdateError.untrustedPublisher(
                    "Некорректный TeamIdentifier или CFBundleIdentifier для проверки подписи Apple Developer ID."
                )
            }
            return ["--verify", "--deep", "--strict", "-R", "=\(requirement)", appURL.path]
        }

        guard hasVerifiedEd25519Signature else {
            throw AppUpdateError.untrustedPublisher(
                "Не удалось подтвердить издателя обновления: отсутствует закреплённый TeamIdentifier и подпись Ed25519."
            )
        }

        return ["--verify", "--deep", "--strict", appURL.path]
    }

    public static func parseCodesignDetails(_ output: String) -> CodesignDetails {
        var signature: String?
        var teamIdentifier: String?

        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("Signature=") {
                let value = String(line.dropFirst("Signature=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty {
                    signature = value
                }
            } else if line.hasPrefix("TeamIdentifier=") {
                let value = String(line.dropFirst("TeamIdentifier=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty && value.lowercased() != "not set" {
                    teamIdentifier = value
                }
            }
        }
        return CodesignDetails(signature: signature, teamIdentifier: teamIdentifier)
    }

    public static func isMachOBinary(at url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true,
              values.isSymbolicLink != true else {
            return false
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 4), header.count == 4 else { return false }
        let magic = header.withUnsafeBytes { raw -> UInt32 in
            raw.loadUnaligned(as: UInt32.self)
        }
        let magics: Set<UInt32> = [
            0xfeedface, 0xcefaedfe,
            0xfeedfacf, 0xcffaedfe,
            0xcafebabe, 0xbebafeca,
            0xcafebabf, 0xbfbafeca
        ]
        return magics.contains(magic)
    }

    private static func supportsArchitecture(
        executableURL: URL,
        expectedArchitecture: UpdateArchitecture
    ) async throws -> Bool {
        let candidates: [String]
        switch expectedArchitecture {
        case .arm64:
            candidates = ["arm64", "arm64e"]
        case .x86_64:
            candidates = ["x86_64"]
        }
        for arch in candidates {
            let res = try await runProcess(
                executablePath: "/usr/bin/lipo",
                arguments: [executableURL.path, "-verify_arch", arch]
            )
            if res.exitCode == 0 {
                return true
            }
        }
        return false
    }

    public func validateBundle(
        at appURL: URL,
        expectedBundleIdentifier: String,
        expectedVersion: SemanticVersion,
        expectedTeamIdentifier: String?,
        hasVerifiedEd25519Signature: Bool,
        expectedArchitecture: UpdateArchitecture = .current
    ) async throws {
        guard Self.isValidBundleIdentifier(expectedBundleIdentifier) else {
            throw AppUpdateError.invalidAppBundle("Некорректный CFBundleIdentifier: \(expectedBundleIdentifier).")
        }

        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let plistValues = try? plistURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              plistValues.isRegularFile == true,
              plistValues.isSymbolicLink != true,
              let dict = NSDictionary(contentsOf: plistURL) else {
            throw AppUpdateError.invalidAppBundle("Отсутствует Contents/Info.plist.")
        }
        guard let bundleID = dict["CFBundleIdentifier"] as? String,
              bundleID == expectedBundleIdentifier else {
            throw AppUpdateError.invalidAppBundle("CFBundleIdentifier не совпадает с \(expectedBundleIdentifier).")
        }
        guard let rawVersion = dict["CFBundleShortVersionString"] as? String,
              let bundleVersion = SemanticVersion(rawVersion),
              bundleVersion == expectedVersion else {
            let actual = (dict["CFBundleShortVersionString"] as? String) ?? "не указана"
            throw AppUpdateError.invalidAppBundle("Версия пакета (\(actual)) не совпадает с версией релиза (\(expectedVersion)).")
        }
        guard let executableName = dict["CFBundleExecutable"] as? String,
              !executableName.isEmpty,
              !executableName.contains("/"),
              !executableName.contains("\\"),
              executableName != ".",
              executableName != ".." else {
            throw AppUpdateError.invalidAppBundle("Не указан корректный CFBundleExecutable.")
        }
        let macOSDirURL = appURL.appendingPathComponent("Contents/MacOS", isDirectory: true).standardizedFileURL
        let executableURL = macOSDirURL.appendingPathComponent(executableName, isDirectory: false).standardizedFileURL
        let macOSPrefix = macOSDirURL.path.hasSuffix("/") ? macOSDirURL.path : macOSDirURL.path + "/"
        guard executableURL.path.hasPrefix(macOSPrefix),
              let execValues = try? executableURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              execValues.isRegularFile == true,
              execValues.isSymbolicLink != true,
              FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            throw AppUpdateError.invalidAppBundle("Отсутствует исполняемый файл \(executableName).")
        }

        if Self.isMachOBinary(at: executableURL) {
            let supported = try await Self.supportsArchitecture(executableURL: executableURL, expectedArchitecture: expectedArchitecture)
            guard supported else {
                throw AppUpdateError.invalidAppBundle(
                    "Исполняемый файл не поддерживает архитектуру \(expectedArchitecture.rawValue)."
                )
            }
        }

        let cleanedTeam = expectedTeamIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasPinnedTeam = (cleanedTeam?.isEmpty == false)
        let verifyArguments = try Self.codesignVerifyArguments(
            for: appURL,
            expectedBundleIdentifier: expectedBundleIdentifier,
            expectedTeamIdentifier: cleanedTeam,
            hasVerifiedEd25519Signature: hasVerifiedEd25519Signature
        )

        let verifyResult = try await Self.runProcess(
            executablePath: "/usr/bin/codesign",
            arguments: verifyArguments
        )
        guard verifyResult.exitCode == 0 else {
            if hasPinnedTeam {
                throw AppUpdateError.untrustedPublisher(
                    verifyResult.stderr.isEmpty
                        ? "Подпись пакета не прошла проверку Apple Developer ID (код \(verifyResult.exitCode))."
                        : verifyResult.stderr
                )
            }
            throw AppUpdateError.signatureVerificationFailed(
                verifyResult.stderr.isEmpty ? "codesign вернул код \(verifyResult.exitCode)" : verifyResult.stderr
            )
        }
    }

    internal static func runProcess(executablePath: String, arguments: [String]) async throws -> (exitCode: Int32, stderr: String) {
        final class ProcessBox: @unchecked Sendable {
            private let lock = NSLock()
            private var process: Process?
            private var cancelled = false

            var isCancelled: Bool {
                lock.withLock { cancelled }
            }

            func set(_ process: Process) -> Bool {
                lock.withLock {
                    if cancelled { return false }
                    self.process = process
                    return true
                }
            }

            func cancel() {
                let target: Process? = lock.withLock {
                    cancelled = true
                    return process
                }
                if let target, target.isRunning {
                    target.terminate()
                }
            }
        }

        try Task.checkCancellation()
        let box = ProcessBox()
        let result = try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executablePath)
                process.arguments = arguments

                let errPipe = Pipe()
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = FileHandle.nullDevice
                process.standardError = errPipe

                guard box.set(process) else {
                    throw CancellationError()
                }
                try process.run()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                let errText = String(data: errData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return (process.terminationStatus, errText)
            }.value
        } onCancel: {
            box.cancel()
        }
        if box.isCancelled || Task.isCancelled {
            throw CancellationError()
        }
        return result
    }
}

@MainActor
@Observable
public final class AppUpdateManager {
    public var isShowingSheet = false
    public private(set) var isTerminatingForUpdate = false
    public private(set) var state: AppUpdateState = .idle
    public var includePrereleases: Bool

    public let currentVersion: String
    public let bundleIdentifier: String
    public let pinnedUpdatePublicKeyBase64: String?
    public let pinnedTeamIdentifier: String?

    @ObservationIgnored public var onWillRestartForUpdate: (@MainActor () -> Void)?

    @ObservationIgnored private let service: any AppUpdateService
    @ObservationIgnored private let installer: any AppUpdateInstaller
    @ObservationIgnored private let targetAppURLProvider: @Sendable () -> URL
    @ObservationIgnored private let terminateApp: @MainActor () -> Void

    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var activeTaskID: UUID?
    @ObservationIgnored private var activeWorkDirectoryURL: URL?

    public var isBusy: Bool {
        switch state {
        case .downloading, .installing:
            return true
        default:
            return false
        }
    }

    public var releasesPageURL: URL {
        service.releasesPageURL
    }

    public init(
        service: any AppUpdateService = GitHubReleaseUpdateClient(),
        installer: any AppUpdateInstaller = DefaultAppUpdateInstaller(),
        currentVersion: String = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.1.0",
        bundleIdentifier: String = Bundle.main.bundleIdentifier ?? "app.vela.macos",
        includePrereleases: Bool = true,
        pinnedUpdatePublicKeyBase64: String? = Bundle.main.infoDictionary?["VelaUpdatePublicKey"] as? String,
        pinnedTeamIdentifier: String? = Bundle.main.infoDictionary?["VelaUpdateTeamIdentifier"] as? String,
        targetAppURLProvider: @escaping @Sendable () -> URL = { Bundle.main.bundleURL },
        terminateApp: @escaping @MainActor () -> Void = { AppUpdateManager.defaultTerminateForUpdate() }
    ) {
        self.service = service
        self.installer = installer
        self.currentVersion = currentVersion
        self.bundleIdentifier = bundleIdentifier
        self.includePrereleases = includePrereleases
        self.pinnedUpdatePublicKeyBase64 = pinnedUpdatePublicKeyBase64
        self.pinnedTeamIdentifier = pinnedTeamIdentifier
        self.targetAppURLProvider = targetAppURLProvider
        self.terminateApp = terminateApp
    }

    public func checkForUpdates(presentSheet: Bool = true) {
        if presentSheet {
            isShowingSheet = true
        }
        guard !isBusy else { return }

        activeTask?.cancel()
        isTerminatingForUpdate = false
        state = .checking

        let includePre = includePrereleases
        let currentVerString = currentVersion
        let currentSemVer = SemanticVersion(currentVerString) ?? SemanticVersion(major: 0, minor: 0, patch: 0)
        let taskID = UUID()
        activeTaskID = taskID

        activeTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.activeTaskID == taskID {
                    self.activeTask = nil
                }
            }
            do {
                let lookup = try await service.fetchLatestReleaseLookup(includePrereleases: includePre)
                guard !Task.isCancelled, self.activeTaskID == taskID else { return }

                switch lookup {
                case .release(let latest):
                    if latest.version > currentSemVer {
                        self.state = .available(latest)
                    } else {
                        self.state = .upToDate(currentVersion: currentVerString)
                    }
                case .noCompatibleAsset(let tagName, let version, _):
                    if version > currentSemVer {
                        self.state = .failed(
                            "Доступен релиз \(tagName), но в нём нет совместимого установщика (.dmg или .zip) для вашей архитектуры Mac."
                        )
                    } else {
                        self.state = .upToDate(currentVersion: currentVerString)
                    }
                case .none:
                    self.state = .upToDate(currentVersion: currentVerString)
                }
            } catch is CancellationError {
                return
            } catch {
                guard self.activeTaskID == taskID else { return }
                self.state = .failed(error.localizedDescription)
            }
        }
    }

    public func downloadAndInstallUpdate() {
        guard case .available(let release) = state, !isBusy else { return }

        let targetAppURL = targetAppURLProvider().standardizedFileURL
        if let preflightError = Self.validateInstallDestination(targetAppURL) {
            state = .failed(preflightError.localizedDescription)
            return
        }

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-update-\(UUID().uuidString)", isDirectory: true)
        activeWorkDirectoryURL = workDir
        state = .downloading(release, progress: nil)

        let taskID = UUID()
        activeTaskID = taskID
        activeTask = Task { [weak self] in
            guard let self else { return }
            var handoffToHelper = false
            defer {
                if !handoffToHelper {
                    try? FileManager.default.removeItem(at: workDir)
                    if self.activeTaskID == taskID {
                        self.activeWorkDirectoryURL = nil
                    }
                }
                if self.activeTaskID == taskID {
                    self.activeTask = nil
                }
            }

            do {
                let (downloadedURL, actualSHA256) = try await service.downloadAsset(
                    from: release.assetDownloadURL,
                    destinationDirectory: workDir,
                    filename: release.assetName,
                    expectedBytes: release.assetSizeBytes
                ) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.activeTaskID == taskID,
                              case .downloading(let currentRelease, _) = self.state,
                              currentRelease.tagName == release.tagName else {
                            return
                        }
                        self.state = .downloading(release, progress: progress)
                    }
                }
                guard !Task.isCancelled, self.activeTaskID == taskID else {
                    if self.activeTaskID == taskID {
                        self.state = .available(release)
                    }
                    return
                }

                if let expected = release.expectedSHA256?.lowercased(), !expected.isEmpty {
                    self.state = .installing(release, stage: "Проверка контрольной суммы…")
                    guard actualSHA256.lowercased() == expected else {
                        throw AppUpdateError.checksumMismatch(expected: expected, actual: actualSHA256)
                    }
                }

                let cleanedKey = pinnedUpdatePublicKeyBase64?.trimmingCharacters(in: .whitespacesAndNewlines)
                let cleanedTeam = pinnedTeamIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
                let hasPinnedKey = (cleanedKey?.isEmpty == false)
                let hasPinnedTeam = (cleanedTeam?.isEmpty == false)

                guard hasPinnedKey || hasPinnedTeam else {
                    throw AppUpdateError.untrustedPublisher(
                        "Клиент не содержит закреплённого ключа издателя (VelaUpdatePublicKey / VelaUpdateTeamIdentifier)."
                    )
                }

                if let pinnedTeam = cleanedTeam, !pinnedTeam.isEmpty {
                    guard DefaultAppUpdateInstaller.isValidTeamIdentifier(pinnedTeam) else {
                        throw AppUpdateError.untrustedPublisher(
                            "Некорректный формат VelaUpdateTeamIdentifier."
                        )
                    }
                }

                var hasVerifiedEd25519 = false
                if let pinnedKey = cleanedKey, !pinnedKey.isEmpty {
                    self.state = .installing(release, stage: "Проверка подписи издателя…")
                    guard let signature = release.expectedEd25519Signature else {
                        throw AppUpdateError.untrustedPublisher(
                            "Релиз не содержит криптографической подписи Ed25519 для \(release.assetName)."
                        )
                    }
                    guard GitHubReleaseUpdateClient.verifyEd25519Signature(
                        signature,
                        publicKeyBase64: pinnedKey,
                        sha256Hex: actualSHA256
                    ) else {
                        throw AppUpdateError.untrustedPublisher(
                            "Цифровая подпись издателя (Ed25519) для \(release.assetName) недействительна."
                        )
                    }
                    hasVerifiedEd25519 = true
                }

                self.state = .installing(release, stage: "Подготовка Vela.app…")
                let stagedAppURL = try await installer.prepareReplacementBundle(
                    downloadedFileURL: downloadedURL,
                    workDirectoryURL: workDir,
                    expectedBundleIdentifier: bundleIdentifier,
                    expectedVersion: release.version,
                    expectedTeamIdentifier: hasPinnedTeam ? cleanedTeam : nil,
                    hasVerifiedEd25519Signature: hasVerifiedEd25519
                )
                guard !Task.isCancelled, self.activeTaskID == taskID else {
                    if self.activeTaskID == taskID {
                        self.state = .available(release)
                    }
                    return
                }

                self.state = .installing(release, stage: "Перезапуск Vela…")
                self.onWillRestartForUpdate?()

                try installer.launchReplaceAndRelaunch(
                    stagedAppURL: stagedAppURL,
                    targetAppURL: targetAppURL,
                    workDirectoryURL: workDir,
                    currentPID: ProcessInfo.processInfo.processIdentifier
                )
                handoffToHelper = true
                self.isTerminatingForUpdate = true
                self.isShowingSheet = false
                self.terminateApp()
            } catch is CancellationError {
                guard self.activeTaskID == taskID else { return }
                self.state = .available(release)
            } catch {
                guard self.activeTaskID == taskID else { return }
                self.state = .failed(error.localizedDescription)
            }
        }
    }

    public func cancelCheck() {
        guard case .checking = state else { return }
        activeTask?.cancel()
        activeTask = nil
        activeTaskID = nil
        state = .idle
    }

    public func cancelDownload() {
        activeTask?.cancel()
        activeTask = nil
        activeTaskID = nil
        activeWorkDirectoryURL = nil
        switch state {
        case .downloading(let release, _), .installing(let release, _):
            state = .available(release)
        case .checking:
            state = .idle
        default:
            break
        }
    }

    public func waitUntilIdle() async {
        while let task = activeTask {
            await task.value
        }
    }

    public static func validateInstallDestination(_ targetAppURL: URL) -> AppUpdateError? {
        if let linkValues = try? targetAppURL.resourceValues(forKeys: [.isSymbolicLinkKey]),
           linkValues.isSymbolicLink == true {
            return .destinationNotWritable("Путь к Vela.app является символической ссылкой и не может быть безопасно обновлён.")
        }
        let resolvedTarget = targetAppURL.resolvingSymlinksInPath().standardizedFileURL
        guard resolvedTarget.pathExtension.lowercased() == "app" else {
            return .notRunningFromAppBundle
        }
        if let values = try? resolvedTarget.resourceValues(forKeys: [.volumeIsReadOnlyKey]),
           values.volumeIsReadOnly == true {
            return .destinationNotWritable("Переместите Vela.app в папку «Программы» (Applications), чтобы обновлять приложение автоматически.")
        }
        let parentURL = resolvedTarget.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: parentURL.path) else {
            return .destinationNotWritable("Нет прав на запись в \(parentURL.path). Переместите Vela.app в папку «Программы».")
        }
        if FileManager.default.fileExists(atPath: resolvedTarget.path),
           !FileManager.default.isWritableFile(atPath: resolvedTarget.path) {
            return .destinationNotWritable("Нет прав на запись в \(resolvedTarget.path). Переместите Vela.app в папку «Программы».")
        }
        return nil
    }

    public static func writeUpdateLaunchMarkerIfRequested(
        arguments: [String] = CommandLine.arguments,
        allowedTempDirectories: [URL]? = nil
    ) {
        guard let flagIndex = arguments.firstIndex(of: "--vela-update-marker"),
              arguments.indices.contains(flagIndex + 1) else {
            return
        }
        let rawPath = arguments[flagIndex + 1]
        let markerURL = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().standardizedFileURL
        guard markerURL.lastPathComponent == "launch.ok" else { return }

        let tempRoots = (allowedTempDirectories ?? [
            FileManager.default.temporaryDirectory,
            URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        ]).map { url -> String in
            let path = url.resolvingSymlinksInPath().standardizedFileURL.path
            return path.hasSuffix("/") ? path : path + "/"
        }

        let markerPath = markerURL.path
        guard tempRoots.contains(where: { markerPath.hasPrefix($0) }) else {
            return
        }
        let parentDir = markerURL.deletingLastPathComponent()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: parentDir.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return
        }
        try? Data("ok\n".utf8).write(to: markerURL, options: .atomic)
    }

    @MainActor
    public static func defaultTerminateForUpdate() {
        guard let app = NSApp else {
            Darwin.exit(0)
        }

        if app.modalWindow != nil {
            app.abortModal()
        }

        for window in app.windows {
            let attachedSheets = window.sheets
            for sheet in attachedSheets {
                window.endSheet(sheet, returnCode: .cancel)
                sheet.orderOut(nil)
            }
            if let attached = window.attachedSheet, !attachedSheets.contains(attached) {
                window.endSheet(attached, returnCode: .cancel)
                attached.orderOut(nil)
            }
        }

        for window in app.windows {
            window.orderOut(nil)
        }

        DispatchQueue.main.async { @MainActor in
            NSApp?.terminate(nil)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { @MainActor in
            NSApp?.terminate(nil)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            Darwin.exit(0)
        }
    }
}
