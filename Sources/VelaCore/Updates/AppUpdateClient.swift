import CryptoKit
import Foundation

public struct SemanticVersion: Comparable, Hashable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prerelease: String?

    public init(major: Int, minor: Int, patch: Int = 0, prerelease: String? = nil) {
        self.major = max(0, major)
        self.minor = max(0, minor)
        self.patch = max(0, patch)
        let cleaned = prerelease?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.prerelease = (cleaned?.isEmpty == false) ? cleaned : nil
    }

    public init?(_ raw: String) {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        guard !trimmed.isEmpty else { return nil }

        if let plusIdx = trimmed.firstIndex(of: "+") {
            trimmed = String(trimmed[..<plusIdx])
        }

        let coreString: String
        let prereleasePart: String?
        if let dashIdx = trimmed.firstIndex(of: "-") {
            coreString = String(trimmed[..<dashIdx])
            let suffix = String(trimmed[trimmed.index(after: dashIdx)...])
            guard !suffix.isEmpty else { return nil }
            prereleasePart = suffix
        } else {
            coreString = trimmed
            prereleasePart = nil
        }

        let parts = coreString.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        guard let majorVal = Int(parts[0]), majorVal >= 0,
              let minorVal = Int(parts[1]), minorVal >= 0 else {
            return nil
        }
        let patchVal: Int
        if parts.count == 3 {
            guard let parsedPatch = Int(parts[2]), parsedPatch >= 0 else { return nil }
            patchVal = parsedPatch
        } else {
            patchVal = 0
        }

        self.major = majorVal
        self.minor = minorVal
        self.patch = patchVal
        self.prerelease = prereleasePart
    }

    public var description: String {
        if let prerelease {
            return "\(major).\(minor).\(patch)-\(prerelease)"
        }
        return "\(major).\(minor).\(patch)"
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil):
            return false
        case (nil, .some):
            return false
        case (.some, nil):
            return true
        case let (.some(lp), .some(rp)):
            return comparePrerelease(lp, rp)
        }
    }

    private static func comparePrerelease(_ lhs: String, _ rhs: String) -> Bool {
        let lParts = lhs.split(separator: ".", omittingEmptySubsequences: false)
        let rParts = rhs.split(separator: ".", omittingEmptySubsequences: false)
        for (lSeg, rSeg) in zip(lParts, rParts) {
            if lSeg == rSeg { continue }
            let lInt = Int(lSeg)
            let rInt = Int(rSeg)
            switch (lInt, rInt) {
            case let (.some(li), .some(ri)):
                return li < ri
            case (.some, nil):
                return true
            case (nil, .some):
                return false
            case (nil, nil):
                return lSeg < rSeg
            }
        }
        return lParts.count < rParts.count
    }
}

public enum UpdateArchitecture: String, Equatable, Sendable {
    case arm64
    case x86_64

    public static var current: UpdateArchitecture {
        #if arch(arm64)
        return .arm64
        #else
        return .x86_64
        #endif
    }
}

public enum AppReleaseLookup: Equatable, Sendable {
    case release(AppReleaseInfo)
    case noCompatibleAsset(tagName: String, version: SemanticVersion, htmlURL: URL)
    case none
}

public struct AppReleaseInfo: Equatable, Sendable {
    public let tagName: String
    public let version: SemanticVersion
    public let title: String
    public let notes: String
    public let isPrerelease: Bool
    public let publishedAt: Date?
    public let htmlURL: URL
    public let assetName: String
    public let assetDownloadURL: URL
    public let assetSizeBytes: Int64
    public let expectedSHA256: String?
    public let expectedEd25519Signature: String?

    public init(
        tagName: String,
        version: SemanticVersion,
        title: String,
        notes: String,
        isPrerelease: Bool,
        publishedAt: Date?,
        htmlURL: URL,
        assetName: String,
        assetDownloadURL: URL,
        assetSizeBytes: Int64,
        expectedSHA256: String?,
        expectedEd25519Signature: String? = nil
    ) {
        self.tagName = tagName
        self.version = version
        self.title = title
        self.notes = notes
        self.isPrerelease = isPrerelease
        self.publishedAt = publishedAt
        self.htmlURL = htmlURL
        self.assetName = assetName
        self.assetDownloadURL = assetDownloadURL
        self.assetSizeBytes = assetSizeBytes
        self.expectedSHA256 = expectedSHA256
        self.expectedEd25519Signature = expectedEd25519Signature
    }
}

public enum AppUpdateError: LocalizedError, Equatable, Sendable {
    case invalidResponse
    case httpError(Int)
    case noCompatibleAsset
    case untrustedDownloadURL
    case untrustedPublisher(String)
    case checksumMismatch(expected: String, actual: String)
    case notRunningFromAppBundle
    case destinationNotWritable(String)
    case extractionFailed(String)
    case invalidAppBundle(String)
    case signatureVerificationFailed(String)
    case launchHelperFailed(String)
    case networkError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "Не удалось распознать ответ GitHub Releases."
        case .httpError(403):
            return "GitHub временно ограничил число запросов (HTTP 403). Попробуйте позже."
        case .httpError(404):
            return "Релизы на GitHub не найдены (HTTP 404). Проверьте, что репозиторий публичный."
        case .httpError(let code):
            return "Ошибка GitHub (HTTP \(code))."
        case .noCompatibleAsset:
            return "В релизе на GitHub не найден подходящий файл (.dmg или .zip)."
        case .untrustedDownloadURL:
            return "Ссылка на загрузку обновления не принадлежит доверенному домену GitHub."
        case .untrustedPublisher(let detail):
            return detail
        case .checksumMismatch(let expected, let actual):
            return "Контрольная сумма SHA-256 не совпала (ожидалось \(expected.prefix(12))…, получено \(actual.prefix(12))…)."
        case .notRunningFromAppBundle:
            return "Автообновление работает только при запуске из Vela.app. Пересоберите или установите бандл."
        case .destinationNotWritable(let message):
            return message
        case .extractionFailed(let detail):
            return "Не удалось распаковать обновление: \(detail)"
        case .invalidAppBundle(let detail):
            return "Некорректный бандл обновления: \(detail)"
        case .signatureVerificationFailed(let detail):
            return "Не удалось проверить подпись обновления: \(detail)"
        case .launchHelperFailed(let detail):
            return "Не удалось запустить установку обновления: \(detail)"
        case .networkError(let detail):
            return "Сетевая ошибка при проверке обновлений: \(detail)"
        }
    }
}

public protocol AppUpdateService: Sendable {
    var releasesPageURL: URL { get }
    func fetchLatestRelease(includePrereleases: Bool) async throws -> AppReleaseInfo?
    func fetchLatestReleaseLookup(includePrereleases: Bool) async throws -> AppReleaseLookup
    func downloadAsset(
        from url: URL,
        destinationDirectory: URL,
        filename: String,
        expectedBytes: Int64,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) async throws -> (fileURL: URL, sha256Hex: String)
}

public extension AppUpdateService {
    func fetchLatestReleaseLookup(includePrereleases: Bool) async throws -> AppReleaseLookup {
        if let release = try await fetchLatestRelease(includePrereleases: includePrereleases) {
            return .release(release)
        }
        return .none
    }
}

public final class GitHubReleaseUpdateClient: AppUpdateService, Sendable {
    public let owner: String
    public let repo: String
    public let releasesPageURL: URL

    private let session: URLSession

    public init(
        owner: String = "calebruff",
        repo: String = "native_macos_yt",
        session: URLSession? = nil
    ) {
        self.owner = owner
        self.repo = repo
        self.releasesPageURL = URL(string: "https://github.com/\(owner)/\(repo)/releases")!
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 20
            config.timeoutIntervalForResource = 300
            self.session = URLSession(configuration: config)
        }
    }

    public func fetchLatestRelease(includePrereleases: Bool) async throws -> AppReleaseInfo? {
        switch try await fetchLatestReleaseLookup(includePrereleases: includePrereleases) {
        case .release(let release):
            return release
        case .noCompatibleAsset, .none:
            return nil
        }
    }

    public func fetchLatestReleaseLookup(includePrereleases: Bool) async throws -> AppReleaseLookup {
        guard let apiURL = URL(string: "https://api.github.com/repos/\(owner)/\(repo)/releases?per_page=10") else {
            throw AppUpdateError.invalidResponse
        }

        var request = URLRequest(url: apiURL)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Vela-macOS", forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            if error is CancellationError { throw error }
            throw AppUpdateError.networkError(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw AppUpdateError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            throw AppUpdateError.httpError(http.statusCode)
        }

        return try Self.inspectLatestRelease(
            from: data,
            includePrereleases: includePrereleases,
            preferredArchitecture: .current
        )
    }

    public func downloadAsset(
        from url: URL,
        destinationDirectory: URL,
        filename: String,
        expectedBytes: Int64,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) async throws -> (fileURL: URL, sha256Hex: String) {
        guard Self.isAllowedReleaseURL(url) else {
            throw AppUpdateError.untrustedDownloadURL
        }

        try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        let safeName = URL(fileURLWithPath: filename).lastPathComponent
        let finalName = safeName.isEmpty || safeName == "." || safeName == ".." ? "Vela-update.dmg" : safeName
        let destinationURL = destinationDirectory.appendingPathComponent(finalName)
        try? FileManager.default.removeItem(at: destinationURL)

        let coordinator = DownloadTaskCoordinator(
            destinationURL: destinationURL,
            expectedBytes: expectedBytes,
            onProgress: onProgress
        )

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        let downloadSession = URLSession(configuration: config, delegate: coordinator, delegateQueue: nil)

        var request = URLRequest(url: url)
        request.setValue("Vela-macOS", forHTTPHeaderField: "User-Agent")
        let task = downloadSession.downloadTask(with: request)
        coordinator.attach(task: task, session: downloadSession)

        let savedURL = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                coordinator.start(with: continuation)
            }
        } onCancel: {
            coordinator.cancel()
        }

        let hash = try Self.sha256Hex(ofFileAt: savedURL)
        return (savedURL, hash)
    }

    public static func inspectLatestRelease(
        from data: Data,
        includePrereleases: Bool = true,
        preferredArchitecture: UpdateArchitecture = .current
    ) throws -> AppReleaseLookup {
        let candidates = try decodeValidReleases(from: data, includePrereleases: includePrereleases)
        guard let top = candidates.first else {
            return .none
        }
        if let info = makeReleaseInfo(from: top, preferredArchitecture: preferredArchitecture) {
            return .release(info)
        }
        return .noCompatibleAsset(tagName: top.raw.tagName, version: top.version, htmlURL: top.htmlURL)
    }

    public static func parseReleases(
        from data: Data,
        includePrereleases: Bool = true,
        preferredArchitecture: UpdateArchitecture = .current
    ) throws -> [AppReleaseInfo] {
        let candidates = try decodeValidReleases(from: data, includePrereleases: includePrereleases)
        return candidates.compactMap { makeReleaseInfo(from: $0, preferredArchitecture: preferredArchitecture) }
    }

    private struct CandidateRelease {
        let raw: RawRelease
        let version: SemanticVersion
        let htmlURL: URL
    }

    private static func decodeValidReleases(from data: Data, includePrereleases: Bool) throws -> [CandidateRelease] {
        let rawReleases: [RawRelease]
        do {
            rawReleases = try JSONDecoder().decode([RawRelease].self, from: data)
        } catch {
            throw AppUpdateError.invalidResponse
        }

        var candidates: [CandidateRelease] = []
        for raw in rawReleases {
            if raw.draft { continue }
            if raw.prerelease && !includePrereleases { continue }
            guard let version = SemanticVersion(raw.tagName) else { continue }
            guard let htmlURL = URL(string: raw.htmlURL), isAllowedReleaseURL(htmlURL) else { continue }
            candidates.append(CandidateRelease(raw: raw, version: version, htmlURL: htmlURL))
        }
        return candidates.sorted { $0.version > $1.version }
    }

    private static func makeReleaseInfo(
        from candidate: CandidateRelease,
        preferredArchitecture: UpdateArchitecture
    ) -> AppReleaseInfo? {
        let trustedAssets = candidate.raw.assets.filter { asset in
            guard let url = URL(string: asset.browserDownloadURL) else { return false }
            return isAllowedReleaseURL(url)
        }
        guard let asset = pickBestAsset(from: trustedAssets, preferredArchitecture: preferredArchitecture),
              let downloadURL = URL(string: asset.browserDownloadURL) else {
            return nil
        }

        let isoWithFraction = ISO8601DateFormatter()
        isoWithFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoPlain = ISO8601DateFormatter()
        isoPlain.formatOptions = [.withInternetDateTime]

        let publishedDate: Date? = candidate.raw.publishedAt.flatMap {
            isoWithFraction.date(from: $0) ?? isoPlain.date(from: $0)
        }
        let rawTitle = (candidate.raw.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let title = rawTitle.isEmpty ? candidate.raw.tagName : rawTitle
        let notes = (candidate.raw.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let expectedHash = extractSHA256(
            fromDigest: asset.digest,
            releaseBody: candidate.raw.body,
            assetName: asset.name
        )
        let expectedSig = extractEd25519Signature(
            fromReleaseBody: candidate.raw.body,
            assetName: asset.name
        )

        return AppReleaseInfo(
            tagName: candidate.raw.tagName,
            version: candidate.version,
            title: title,
            notes: notes,
            isPrerelease: candidate.raw.prerelease,
            publishedAt: publishedDate,
            htmlURL: candidate.htmlURL,
            assetName: asset.name,
            assetDownloadURL: downloadURL,
            assetSizeBytes: asset.size,
            expectedSHA256: expectedHash,
            expectedEd25519Signature: expectedSig
        )
    }

    public static func isAllowedReleaseURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return false
        }
        return host == "github.com"
            || host == "api.github.com"
            || host == "githubusercontent.com"
            || host.hasSuffix(".githubusercontent.com")
    }

    public static func extractSHA256(
        fromDigest digest: String?,
        releaseBody: String?,
        assetName: String
    ) -> String? {
        if let digest {
            let trimmed = digest.trimmingCharacters(in: .whitespacesAndNewlines)
            let candidate: String
            if trimmed.lowercased().hasPrefix("sha256:") {
                candidate = String(trimmed.dropFirst("sha256:".count))
            } else {
                candidate = trimmed
            }
            if isHex64(candidate) {
                return candidate.lowercased()
            }
        }

        guard let releaseBody, !releaseBody.isEmpty else { return nil }
        guard let regex = try? NSRegularExpression(pattern: "(?:^|[^0-9a-fA-F])([0-9a-fA-F]{64})(?:$|[^0-9a-fA-F])") else {
            return nil
        }

        return findAssetBoundValue(in: releaseBody, assetName: assetName) { line in
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            guard let match = regex.firstMatch(in: line, range: range),
                  match.numberOfRanges > 1,
                  let captureRange = Range(match.range(at: 1), in: line) else {
                return nil
            }
            return String(line[captureRange]).lowercased()
        }
    }

    public static func extractEd25519Signature(
        fromReleaseBody releaseBody: String?,
        assetName: String
    ) -> String? {
        guard let releaseBody, !releaseBody.isEmpty else { return nil }
        guard let regex = try? NSRegularExpression(pattern: "ed25519:([A-Za-z0-9+/=]{80,100})") else {
            return nil
        }

        return findAssetBoundValue(in: releaseBody, assetName: assetName) { line in
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            guard let match = regex.firstMatch(in: line, range: range),
                  match.numberOfRanges > 1,
                  let captureRange = Range(match.range(at: 1), in: line) else {
                return nil
            }
            let base64 = String(line[captureRange])
            guard let decoded = Data(base64Encoded: base64), decoded.count == 64 else {
                return nil
            }
            return base64
        }
    }

    public static func ed25519SignaturePayload(sha256Hex: String) -> Data {
        Data("vela-update-v1:\(sha256Hex.lowercased())".utf8)
    }

    public static func verifyEd25519Signature(
        _ signatureBase64: String,
        publicKeyBase64: String,
        sha256Hex: String
    ) -> Bool {
        var cleanedSig = signatureBase64.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanedSig.lowercased().hasPrefix("ed25519:") {
            cleanedSig = String(cleanedSig.dropFirst("ed25519:".count))
        }
        let cleanedKey = publicKeyBase64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isHex64(sha256Hex),
              let sigData = Data(base64Encoded: cleanedSig),
              sigData.count == 64,
              let keyData = Data(base64Encoded: cleanedKey),
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData) else {
            return false
        }
        return publicKey.isValidSignature(sigData, for: ed25519SignaturePayload(sha256Hex: sha256Hex))
    }

    public static func sha256Hex(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 64 * 1024)
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private enum AssetArchClassification {
        case arm64
        case x86_64
        case universal
    }

    private static func pickBestAsset(
        from assets: [RawAsset],
        preferredArchitecture: UpdateArchitecture
    ) -> RawAsset? {
        var bestAsset: RawAsset?
        var bestScore = (-1, -1)

        for asset in assets {
            let lower = asset.name.lowercased()
            let formatScore: Int
            if lower.hasSuffix(".dmg") {
                formatScore = 2
            } else if lower.hasSuffix(".zip") {
                formatScore = 1
            } else {
                continue
            }

            let assetArch = classifyAssetArchitecture(filename: asset.name)
            let archScore: Int
            switch (assetArch, preferredArchitecture) {
            case (.arm64, .arm64), (.x86_64, .x86_64):
                archScore = 2
            case (.universal, _):
                archScore = 1
            default:
                continue
            }

            let score = (formatScore, archScore)
            if score.0 > bestScore.0 || (score.0 == bestScore.0 && score.1 > bestScore.1) {
                bestScore = score
                bestAsset = asset
            }
        }
        return bestAsset
    }

    private static func classifyAssetArchitecture(filename: String) -> AssetArchClassification {
        let lower = filename.lowercased()
        let tokens = Set(lower.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })

        let hasArm64 = tokens.contains("arm64")
            || tokens.contains("aarch64")
            || tokens.contains("applesilicon")
            || tokens.contains("silicon")
            || lower.contains("apple-silicon")
            || lower.contains("apple_silicon")

        let hasX64 = lower.contains("x86_64")
            || lower.contains("x86-64")
            || tokens.contains("x64")
            || tokens.contains("amd64")
            || tokens.contains("intel")

        let hasUniversal = tokens.contains("universal")

        if (hasArm64 && hasX64) || hasUniversal {
            return .universal
        }
        if hasArm64 {
            return .arm64
        }
        if hasX64 {
            return .x86_64
        }
        return .universal
    }

    private static func findAssetBoundValue(
        in releaseBody: String,
        assetName: String,
        extract: (String) -> String?
    ) -> String? {
        let targetLower = assetName.lowercased()
        let lines = releaseBody.components(separatedBy: .newlines)

        var previousNonEmptyLine = ""
        var unlabeledCandidates: [String] = []

        for line in lines {
            let header = previousNonEmptyLine
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            defer {
                if !trimmed.isEmpty {
                    previousNonEmptyLine = line
                }
            }

            guard let value = extract(line) else {
                continue
            }

            let lineMentions = mentionedAssetFilenames(in: line)
            let headerMentions = mentionedAssetFilenames(in: header)

            if lineMentions.contains(targetLower) {
                return value
            }
            if lineMentions.isEmpty && headerMentions.contains(targetLower) {
                return value
            }
            if lineMentions.isEmpty && headerMentions.isEmpty {
                unlabeledCandidates.append(value)
            }
        }

        let uniqueUnlabeled = Set(unlabeledCandidates)
        if uniqueUnlabeled.count == 1 {
            return unlabeledCandidates.first
        }
        return nil
    }

    private static func mentionedAssetFilenames(in text: String) -> Set<String> {
        guard !text.isEmpty,
              let regex = try? NSRegularExpression(
                  pattern: "(?:[A-Za-z0-9._+-]+)\\.(?:dmg|zip|pkg|tar\\.gz|tgz|tar\\.xz|sig)(?![A-Za-z0-9_])",
                  options: [.caseInsensitive]
              ) else {
            return []
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        var results: Set<String> = []
        for match in regex.matches(in: text, range: range) {
            if let swiftRange = Range(match.range, in: text) {
                results.insert(String(text[swiftRange]).lowercased())
            }
        }
        return results
    }

    private static func isHex64(_ value: String) -> Bool {
        guard value.count == 64 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57)
                || (scalar.value >= 65 && scalar.value <= 70)
                || (scalar.value >= 97 && scalar.value <= 102)
        }
    }

    private struct RawRelease: Decodable {
        let tagName: String
        let name: String?
        let body: String?
        let draft: Bool
        let prerelease: Bool
        let publishedAt: String?
        let htmlURL: String
        let assets: [RawAsset]

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case name
            case body
            case draft
            case prerelease
            case publishedAt = "published_at"
            case htmlURL = "html_url"
            case assets
        }
    }

    private struct RawAsset: Decodable {
        let name: String
        let size: Int64
        let browserDownloadURL: String
        let digest: String?

        enum CodingKeys: String, CodingKey {
            case name
            case size
            case browserDownloadURL = "browser_download_url"
            case digest
        }
    }
}

private final class DownloadTaskCoordinator: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let destinationURL: URL
    private let expectedBytes: Int64
    private let onProgress: @Sendable (Double?) -> Void

    private weak var task: URLSessionDownloadTask?
    private var session: URLSession?
    private var continuation: CheckedContinuation<URL, Error>?
    private var moveError: Error?
    private var isCompleted = false

    init(
        destinationURL: URL,
        expectedBytes: Int64,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) {
        self.destinationURL = destinationURL
        self.expectedBytes = expectedBytes
        self.onProgress = onProgress
    }

    func attach(task: URLSessionDownloadTask, session: URLSession) {
        lock.lock()
        self.task = task
        self.session = session
        lock.unlock()
    }

    func start(with continuation: CheckedContinuation<URL, Error>) {
        lock.lock()
        self.continuation = continuation
        let taskToResume = self.task
        lock.unlock()
        taskToResume?.resume()
    }

    func cancel() {
        lock.lock()
        let taskToCancel = self.task
        lock.unlock()
        taskToCancel?.cancel()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        if let targetURL = request.url, GitHubReleaseUpdateClient.isAllowedReleaseURL(targetURL) {
            completionHandler(request)
        } else {
            completionHandler(nil)
            finish(with: .failure(AppUpdateError.untrustedDownloadURL))
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedBytes
        if total > 0 {
            let fraction = min(max(Double(totalBytesWritten) / Double(total), 0.0), 1.0)
            onProgress(fraction)
        } else {
            onProgress(nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let http = downloadTask.response as? HTTPURLResponse else {
            storeMoveError(AppUpdateError.invalidResponse)
            return
        }
        guard (200...299).contains(http.statusCode) else {
            storeMoveError(AppUpdateError.httpError(http.statusCode))
            return
        }
        if let finalURL = http.url, !GitHubReleaseUpdateClient.isAllowedReleaseURL(finalURL) {
            storeMoveError(AppUpdateError.untrustedDownloadURL)
            return
        }

        do {
            try? FileManager.default.removeItem(at: destinationURL)
            try FileManager.default.moveItem(at: location, to: destinationURL)
        } catch {
            storeMoveError(error)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        if let error {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                finish(with: .failure(CancellationError()))
            } else {
                finish(with: .failure(AppUpdateError.networkError(error.localizedDescription)))
            }
            return
        }

        lock.lock()
        let recordedMoveError = moveError
        lock.unlock()
        if let recordedMoveError {
            finish(with: .failure(recordedMoveError))
        } else if FileManager.default.fileExists(atPath: destinationURL.path) {
            finish(with: .success(destinationURL))
        } else {
            finish(with: .failure(AppUpdateError.invalidResponse))
        }
    }

    private func storeMoveError(_ error: Error) {
        lock.lock()
        moveError = error
        lock.unlock()
    }

    private func finish(with result: Result<URL, Error>) {
        lock.lock()
        guard !isCompleted else {
            lock.unlock()
            return
        }
        isCompleted = true
        let cont = continuation
        continuation = nil
        let activeSession = session
        session = nil
        lock.unlock()

        activeSession?.finishTasksAndInvalidate()
        cont?.resume(with: result)
    }
}
