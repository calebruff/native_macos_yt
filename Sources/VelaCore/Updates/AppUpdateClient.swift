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
            let segments = suffix.split(separator: ".", omittingEmptySubsequences: false)
            guard !suffix.isEmpty, segments.allSatisfy({ !$0.isEmpty }) else { return nil }
            prereleasePart = suffix
        } else {
            coreString = trimmed
            prereleasePart = nil
        }

        let parts = coreString.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        guard let majorVal = Self.parseNonNegativeASCIIDecimal(parts[0]),
              let minorVal = Self.parseNonNegativeASCIIDecimal(parts[1]) else {
            return nil
        }
        let patchVal: Int
        if parts.count == 3 {
            guard let parsedPatch = Self.parseNonNegativeASCIIDecimal(parts[2]) else { return nil }
            patchVal = parsedPatch
        } else {
            patchVal = 0
        }

        self.major = majorVal
        self.minor = minorVal
        self.patch = patchVal
        self.prerelease = prereleasePart
    }

    private static func parseNonNegativeASCIIDecimal<S: StringProtocol>(_ raw: S) -> Int? {
        guard !raw.isEmpty, raw.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return nil
        }
        return Int(raw)
    }

    private static func isASCIIDigits<S: StringProtocol>(_ raw: S) -> Bool {
        !raw.isEmpty && raw.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func canonicalASCIIDigits(_ raw: Substring) -> Substring {
        let stripped = raw.drop(while: { $0 == "0" })
        if stripped.isEmpty {
            return raw.suffix(1)
        }
        return stripped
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
            let lIsNum = isASCIIDigits(lSeg)
            let rIsNum = isASCIIDigits(rSeg)
            switch (lIsNum, rIsNum) {
            case (true, true):
                let lCanonical = canonicalASCIIDigits(lSeg)
                let rCanonical = canonicalASCIIDigits(rSeg)
                if lCanonical.count != rCanonical.count {
                    return lCanonical.count < rCanonical.count
                }
                if lCanonical != rCanonical {
                    return lCanonical < rCanonical
                }
            case (true, false):
                return true
            case (false, true):
                return false
            case (false, false):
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
        case .httpError(let code) where code == 403 || code == 429:
            return "GitHub временно ограничил число запросов (HTTP \(code)). Попробуйте позже."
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

private final class CachedAPIResponseStore: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: (etag: String?, data: Data)] = [:]

    func snapshot(for url: URL) -> (etag: String?, data: Data?) {
        lock.withLock {
            let entry = entries[url.absoluteString]
            return (entry?.etag, entry?.data)
        }
    }

    func store(etag: String?, data: Data, for url: URL) {
        let trimmed = etag?.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.withLock {
            entries[url.absoluteString] = (
                etag: (trimmed?.isEmpty == false) ? trimmed : nil,
                data: data
            )
        }
    }
}

private final class TrustedGitHubRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var blockedUntrustedRedirect = false

    var didBlockUntrustedRedirect: Bool {
        lock.withLock { blockedUntrustedRedirect }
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
            lock.withLock { blockedUntrustedRedirect = true }
            completionHandler(nil)
            task.cancel()
        }
    }
}

public final class GitHubReleaseUpdateClient: AppUpdateService, Sendable {
    public static let maxAssetDownloadBytes: Int64 = 512 * 1024 * 1024

    public let owner: String
    public let repo: String
    public let releasesPageURL: URL

    private let session: URLSession
    private let ownsSession: Bool
    private let cachedAPIResponse = CachedAPIResponseStore()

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
            self.ownsSession = false
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 20
            config.timeoutIntervalForResource = 300
            self.session = URLSession(configuration: config, delegate: TrustedGitHubRedirectDelegate(), delegateQueue: nil)
            self.ownsSession = true
        }
    }

    deinit {
        if ownsSession {
            session.finishTasksAndInvalidate()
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
        try await fetchLatestReleaseLookup(
            includePrereleases: includePrereleases,
            preferredArchitecture: .current
        )
    }

    func fetchLatestReleaseLookup(
        includePrereleases: Bool,
        preferredArchitecture: UpdateArchitecture
    ) async throws -> AppReleaseLookup {
        let primaryURLString = includePrereleases
            ? "https://api.github.com/repos/\(owner)/\(repo)/releases?per_page=30"
            : "https://api.github.com/repos/\(owner)/\(repo)/releases/latest"
        guard let apiURL = URL(string: primaryURLString) else {
            throw AppUpdateError.invalidResponse
        }

        do {
            return try await fetchAPIReleaseLookup(
                from: apiURL,
                includePrereleases: includePrereleases,
                preferredArchitecture: preferredArchitecture
            )
        } catch AppUpdateError.httpError(404) where !includePrereleases {
            guard let fallbackListURL = URL(string: "https://api.github.com/repos/\(owner)/\(repo)/releases?per_page=30") else {
                throw AppUpdateError.httpError(404)
            }
            return try await fetchAPIReleaseLookup(
                from: fallbackListURL,
                includePrereleases: false,
                preferredArchitecture: preferredArchitecture
            )
        }
    }

    private func fetchAPIReleaseLookup(
        from apiURL: URL,
        includePrereleases: Bool,
        preferredArchitecture: UpdateArchitecture
    ) async throws -> AppReleaseLookup {
        let cached = cachedAPIResponse.snapshot(for: apiURL)
        var request = URLRequest(url: apiURL)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Vela-macOS", forHTTPHeaderField: "User-Agent")
        if let etag = cached.etag, !etag.isEmpty, cached.data != nil {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }

        let redirectDelegate = TrustedGitHubRedirectDelegate()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: redirectDelegate)
        } catch {
            if redirectDelegate.didBlockUntrustedRedirect {
                throw AppUpdateError.untrustedDownloadURL
            }
            if error is CancellationError { throw error }
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain, nsErr.code == NSURLErrorCancelled, Task.isCancelled {
                throw CancellationError()
            }
            throw AppUpdateError.networkError(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw AppUpdateError.invalidResponse
        }
        if let finalURL = http.url, !Self.isAllowedReleaseURL(finalURL) {
            throw AppUpdateError.untrustedDownloadURL
        }

        if http.statusCode == 304, let cachedData = cached.data {
            return try Self.inspectLatestRelease(
                from: cachedData,
                includePrereleases: includePrereleases,
                preferredArchitecture: preferredArchitecture
            )
        }

        if (200...299).contains(http.statusCode) {
            cachedAPIResponse.store(etag: http.value(forHTTPHeaderField: "ETag"), data: data, for: apiURL)
            return try Self.inspectLatestRelease(
                from: data,
                includePrereleases: includePrereleases,
                preferredArchitecture: preferredArchitecture
            )
        }

        if http.statusCode == 403 || http.statusCode == 429 {
            do {
                return try await fetchLatestReleaseViaWebFallback(
                    includePrereleases: includePrereleases,
                    preferredArchitecture: preferredArchitecture
                )
            } catch let error as CancellationError {
                throw error
            } catch {
                throw AppUpdateError.httpError(http.statusCode)
            }
        }

        throw AppUpdateError.httpError(http.statusCode)
    }

    public func downloadAsset(
        from url: URL,
        destinationDirectory: URL,
        filename: String,
        expectedBytes: Int64,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) async throws -> (fileURL: URL, sha256Hex: String) {
        try await downloadAsset(
            from: url,
            destinationDirectory: destinationDirectory,
            filename: filename,
            expectedBytes: expectedBytes,
            maxBytes: Self.maxAssetDownloadBytes,
            sessionConfiguration: nil,
            onProgress: onProgress
        )
    }

    func downloadAsset(
        from url: URL,
        destinationDirectory: URL,
        filename: String,
        expectedBytes: Int64,
        maxBytes: Int64,
        sessionConfiguration: URLSessionConfiguration? = nil,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) async throws -> (fileURL: URL, sha256Hex: String) {
        guard Self.isAllowedReleaseURL(url) else {
            throw AppUpdateError.untrustedDownloadURL
        }
        guard expectedBytes <= maxBytes else {
            throw AppUpdateError.networkError("Размер файла обновления превышает допустимый лимит.")
        }

        try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        let trimmedInput = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeName = URL(fileURLWithPath: trimmedInput).lastPathComponent
        let isUnsafeName = safeName.isEmpty || safeName == "." || safeName == ".." || safeName == "/" || safeName.contains("/")
        let finalName = isUnsafeName ? "Vela-update.dmg" : safeName
        let destinationURL = destinationDirectory.appendingPathComponent(finalName)
        guard destinationURL.standardizedFileURL.deletingLastPathComponent() == destinationDirectory.standardizedFileURL,
              destinationURL.standardizedFileURL != destinationDirectory.standardizedFileURL else {
            throw AppUpdateError.invalidResponse
        }
        try? FileManager.default.removeItem(at: destinationURL)

        let coordinator = DownloadTaskCoordinator(
            destinationURL: destinationURL,
            expectedBytes: expectedBytes,
            maxBytes: maxBytes,
            onProgress: onProgress
        )

        let config: URLSessionConfiguration
        if let sessionConfiguration {
            config = sessionConfiguration
        } else {
            let ephemeral = URLSessionConfiguration.ephemeral
            ephemeral.timeoutIntervalForRequest = 30
            ephemeral.timeoutIntervalForResource = 600
            config = ephemeral
        }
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
        let publishedAtOverride: Date?

        init(raw: RawRelease, version: SemanticVersion, htmlURL: URL, publishedAtOverride: Date? = nil) {
            self.raw = raw
            self.version = version
            self.htmlURL = htmlURL
            self.publishedAtOverride = publishedAtOverride
        }
    }

    struct AtomReleaseEntry: Equatable, Sendable {
        let tagName: String
        let version: SemanticVersion
        let title: String
        let notes: String
        let publishedAt: Date?
        let htmlURL: URL
    }

    private static func decodeValidReleases(from data: Data, includePrereleases: Bool) throws -> [CandidateRelease] {
        let rawReleases: [RawRelease]
        do {
            rawReleases = try JSONDecoder().decode([RawRelease].self, from: data)
        } catch {
            do {
                let single = try JSONDecoder().decode(RawRelease.self, from: data)
                rawReleases = [single]
            } catch {
                throw AppUpdateError.invalidResponse
            }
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

        let publishedDate: Date? = candidate.publishedAtOverride ?? candidate.raw.publishedAt.flatMap {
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

    // MARK: - Web Fallback (GitHub API rate limit bypass)

    private func fetchLatestReleaseViaWebFallback(
        includePrereleases: Bool,
        preferredArchitecture: UpdateArchitecture
    ) async throws -> AppReleaseLookup {
        guard let atomURL = URL(string: "https://github.com/\(owner)/\(repo)/releases.atom") else {
            throw AppUpdateError.invalidResponse
        }
        let (atomData, _) = try await fetchTrustedWebData(from: atomURL)
        let entries = try Self.parseAtomReleases(from: atomData, owner: owner, repo: repo)

        let selected: AtomReleaseEntry
        let isPrerelease: Bool

        if includePrereleases {
            guard let top = entries.first else {
                return .none
            }
            selected = top
            isPrerelease = (top.version.prerelease != nil)
        } else {
            guard let latestURL = URL(string: "https://github.com/\(owner)/\(repo)/releases/latest") else {
                throw AppUpdateError.invalidResponse
            }
            let (latestData, latestHTTP) = try await fetchTrustedWebData(from: latestURL)
            guard let finalURL = latestHTTP.url,
                  let latestTag = Self.extractReleaseTag(from: finalURL, owner: owner, repo: repo),
                  let latestVersion = SemanticVersion(latestTag) else {
                return .none
            }
            if let matchingEntry = entries.first(where: { $0.tagName == latestTag }) {
                selected = matchingEntry
            } else {
                let rawHTML = String(decoding: latestData, as: UTF8.self)
                let releaseBodyHTML = Self.extractReleaseBodyHTML(from: rawHTML)
                let notes = releaseBodyHTML.map { Self.htmlToPlainText($0) } ?? ""
                selected = AtomReleaseEntry(
                    tagName: latestTag,
                    version: latestVersion,
                    title: latestTag,
                    notes: notes,
                    publishedAt: nil,
                    htmlURL: finalURL
                )
            }
            isPrerelease = false
        }

        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        let encodedTag = selected.tagName.addingPercentEncoding(withAllowedCharacters: allowed) ?? selected.tagName
        guard let assetsURL = URL(string: "https://github.com/\(owner)/\(repo)/releases/expanded_assets/\(encodedTag)") else {
            throw AppUpdateError.invalidResponse
        }

        let (assetsData, _) = try await fetchTrustedWebData(from: assetsURL)
        let assetsHTML = String(decoding: assetsData, as: UTF8.self)
        let rawAssets = Self.parseExpandedAssetsHTML(
            assetsHTML,
            owner: owner,
            repo: repo,
            tagName: selected.tagName
        )

        let rawRelease = RawRelease(
            tagName: selected.tagName,
            name: selected.title,
            body: selected.notes,
            draft: false,
            prerelease: isPrerelease,
            publishedAt: nil,
            htmlURL: selected.htmlURL.absoluteString,
            assets: rawAssets
        )
        let candidate = CandidateRelease(
            raw: rawRelease,
            version: selected.version,
            htmlURL: selected.htmlURL,
            publishedAtOverride: selected.publishedAt
        )
        if let info = Self.makeReleaseInfo(from: candidate, preferredArchitecture: preferredArchitecture) {
            return .release(info)
        }
        return .noCompatibleAsset(
            tagName: selected.tagName,
            version: selected.version,
            htmlURL: selected.htmlURL
        )
    }

    private func fetchTrustedWebData(from url: URL) async throws -> (Data, HTTPURLResponse) {
        guard Self.isAllowedReleaseURL(url) else {
            throw AppUpdateError.untrustedDownloadURL
        }

        var request = URLRequest(url: url)
        request.setValue("Vela-macOS", forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml,application/atom+xml,application/xml", forHTTPHeaderField: "Accept")

        let redirectDelegate = TrustedGitHubRedirectDelegate()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: redirectDelegate)
        } catch {
            if redirectDelegate.didBlockUntrustedRedirect {
                throw AppUpdateError.untrustedDownloadURL
            }
            if error is CancellationError { throw error }
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain, nsErr.code == NSURLErrorCancelled, Task.isCancelled {
                throw CancellationError()
            }
            throw AppUpdateError.networkError(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw AppUpdateError.invalidResponse
        }
        if let finalURL = http.url, !Self.isAllowedReleaseURL(finalURL) {
            throw AppUpdateError.untrustedDownloadURL
        }
        guard (200...299).contains(http.statusCode) else {
            throw AppUpdateError.httpError(http.statusCode)
        }
        return (data, http)
    }

    static func extractReleaseTag(from url: URL, owner: String, repo: String) -> String? {
        guard url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "github.com" else {
            return nil
        }
        let parts = url.pathComponents
        guard parts.count == 6,
              parts[1].caseInsensitiveCompare(owner) == .orderedSame,
              parts[2].caseInsensitiveCompare(repo) == .orderedSame,
              parts[3] == "releases",
              parts[4] == "tag" else {
            return nil
        }
        let tag = parts[5]
        guard !tag.isEmpty, tag != ".", tag != ".." else {
            return nil
        }
        return tag
    }

    static func parseAtomReleases(
        from data: Data,
        owner: String,
        repo: String
    ) throws -> [AtomReleaseEntry] {
        let delegate = AtomFeedXMLDelegate(owner: owner, repo: repo)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        guard parser.parse() else {
            throw AppUpdateError.invalidResponse
        }
        return delegate.entries.sorted { $0.version > $1.version }
    }

    static func parseExpandedAssetsHTML(
        _ html: String,
        owner: String,
        repo: String,
        tagName: String
    ) -> [RawAsset] {
        var results: [RawAsset] = []
        var seenURLs: Set<String> = []

        if let liRegex = try? NSRegularExpression(
            pattern: "<li\\b[^>]*>[\\s\\S]*?</li>",
            options: [.caseInsensitive]
        ) {
            let fullRange = NSRange(html.startIndex..<html.endIndex, in: html)
            for match in liRegex.matches(in: html, range: fullRange) {
                guard let blockRange = Range(match.range, in: html) else { continue }
                let block = String(html[blockRange])
                let anchors = extractReleaseAssetLinks(from: block, owner: owner, repo: repo, tagName: tagName)
                guard !anchors.isEmpty else { continue }

                let digest = anchors.count == 1 ? extractUniqueSHA256Digest(from: block) : nil
                let sizeBytes = anchors.count == 1 ? parseApproximateAssetSize(from: block) : 0

                for anchor in anchors where seenURLs.insert(anchor.urlString).inserted {
                    results.append(
                        RawAsset(
                            name: anchor.filename,
                            size: sizeBytes,
                            browserDownloadURL: anchor.urlString,
                            digest: digest
                        )
                    )
                }
            }
        }

        if results.isEmpty {
            let anchors = extractReleaseAssetLinks(from: html, owner: owner, repo: repo, tagName: tagName)
            for anchor in anchors where seenURLs.insert(anchor.urlString).inserted {
                results.append(
                    RawAsset(
                        name: anchor.filename,
                        size: 0,
                        browserDownloadURL: anchor.urlString,
                        digest: nil
                    )
                )
            }
        }

        return results
    }

    private static func extractReleaseAssetLinks(
        from html: String,
        owner: String,
        repo: String,
        tagName: String
    ) -> [(filename: String, urlString: String)] {
        guard let hrefRegex = try? NSRegularExpression(
            pattern: "<a\\b[^>]*href=(?:\"([^\"]+)\"|'([^']+)')",
            options: [.caseInsensitive]
        ),
        let baseURL = URL(string: "https://github.com") else {
            return []
        }

        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        var links: [(filename: String, urlString: String)] = []
        var seenInBlock: Set<String> = []

        for match in hrefRegex.matches(in: html, range: range) {
            let hrefRange: NSRange
            if match.range(at: 1).location != NSNotFound {
                hrefRange = match.range(at: 1)
            } else if match.range(at: 2).location != NSNotFound {
                hrefRange = match.range(at: 2)
            } else {
                continue
            }
            guard let swiftRange = Range(hrefRange, in: html) else { continue }
            let rawHref = decodeHTMLEntities(String(html[swiftRange])).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawHref.isEmpty,
                  let resolvedURL = URL(string: rawHref, relativeTo: baseURL)?.absoluteURL,
                  resolvedURL.scheme?.lowercased() == "https",
                  resolvedURL.host?.lowercased() == "github.com" else {
                continue
            }

            let parts = resolvedURL.pathComponents
            guard parts.count == 7,
                  parts[1].caseInsensitiveCompare(owner) == .orderedSame,
                  parts[2].caseInsensitiveCompare(repo) == .orderedSame,
                  parts[3] == "releases",
                  parts[4] == "download",
                  parts[5] == tagName else {
                continue
            }

            let filename = parts[6]
            guard !filename.isEmpty, filename != ".", filename != "..", filename != "/", !filename.contains("/") else {
                continue
            }

            let urlString = resolvedURL.absoluteString
            if seenInBlock.insert(urlString).inserted {
                links.append((filename: filename, urlString: urlString))
            }
        }

        return links
    }

    private static func extractUniqueSHA256Digest(from htmlBlock: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: "sha256:([0-9a-fA-F]{64})",
            options: [.caseInsensitive]
        ) else {
            return nil
        }
        let range = NSRange(htmlBlock.startIndex..<htmlBlock.endIndex, in: htmlBlock)
        var uniqueHashes: Set<String> = []
        for match in regex.matches(in: htmlBlock, range: range) {
            if match.numberOfRanges > 1,
               let capture = Range(match.range(at: 1), in: htmlBlock) {
                uniqueHashes.insert(String(htmlBlock[capture]).lowercased())
            }
        }
        guard uniqueHashes.count == 1, let hash = uniqueHashes.first else {
            return nil
        }
        return "sha256:\(hash)"
    }

    private static func parseApproximateAssetSize(from htmlBlock: String) -> Int64 {
        guard let regex = try? NSRegularExpression(
            pattern: ">\\s*(\\d+(?:\\.\\d+)?)\\s*(Bytes|B|KiB|KB|MiB|MB|GiB|GB)\\s*<",
            options: [.caseInsensitive]
        ) else {
            return 0
        }
        let range = NSRange(htmlBlock.startIndex..<htmlBlock.endIndex, in: htmlBlock)
        guard let match = regex.firstMatch(in: htmlBlock, range: range),
              match.numberOfRanges >= 3,
              let numRange = Range(match.range(at: 1), in: htmlBlock),
              let unitRange = Range(match.range(at: 2), in: htmlBlock),
              let value = Double(htmlBlock[numRange]),
              value.isFinite, value > 0 else {
            return 0
        }

        let unit = htmlBlock[unitRange].lowercased()
        let multiplier: Double
        switch unit {
        case "bytes", "b":
            multiplier = 1
        case "kb", "kib":
            multiplier = 1024
        case "mb", "mib":
            multiplier = 1024 * 1024
        case "gb", "gib":
            multiplier = 1024 * 1024 * 1024
        default:
            return 0
        }
        let total = (value * multiplier).rounded()
        guard total > 0, total < Double(Int64.max) else { return 0 }
        return Int64(total)
    }

    static func extractReleaseBodyHTML(from html: String) -> String? {
        let containerPatterns = [
            "<div\\b[^>]*data-test-selector=(?:\"body-content\"|'body-content')[^>]*>",
            "<div\\b[^>]*class=(?:\"[^\"]*\\bmarkdown-body\\b[^\"]*\"|'[^']*\\bmarkdown-body\\b[^']*')[^>]*>"
        ]
        guard let divTagRegex = try? NSRegularExpression(
            pattern: "<(/?)div\\b[^>]*>",
            options: [.caseInsensitive]
        ) else {
            return nil
        }

        for pattern in containerPatterns {
            guard let openRegex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                continue
            }
            let fullRange = NSRange(html.startIndex..<html.endIndex, in: html)
            guard let openMatch = openRegex.firstMatch(in: html, range: fullRange) else {
                continue
            }

            let contentStartNS = openMatch.range.location + openMatch.range.length
            let nsHTML = html as NSString
            var depth = 1
            let searchRange = NSRange(location: contentStartNS, length: nsHTML.length - contentStartNS)
            for tagMatch in divTagRegex.matches(in: html, range: searchRange) {
                let isClose = tagMatch.range(at: 1).location != NSNotFound && tagMatch.range(at: 1).length > 0
                if isClose {
                    depth -= 1
                    if depth == 0 {
                        let innerLength = tagMatch.range.location - contentStartNS
                        guard innerLength >= 0 else { break }
                        return nsHTML.substring(with: NSRange(location: contentStartNS, length: innerLength))
                    }
                } else {
                    let tagText = nsHTML.substring(with: tagMatch.range)
                    if !tagText.hasSuffix("/>") {
                        depth += 1
                    }
                }
            }
        }
        return nil
    }

    static func htmlToPlainText(_ html: String) -> String {
        var text = html
        if let stripped = try? NSRegularExpression(
            pattern: "<(?:script|style)\\b[^>]*>[\\s\\S]*?</(?:script|style)>",
            options: [.caseInsensitive]
        ) {
            text = stripped.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text), withTemplate: "")
        }
        if let brRegex = try? NSRegularExpression(pattern: "<br\\s*/?>", options: [.caseInsensitive]) {
            text = brRegex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text), withTemplate: "\n")
        }
        if let liOpenRegex = try? NSRegularExpression(pattern: "<li\\b[^>]*>", options: [.caseInsensitive]) {
            text = liOpenRegex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text), withTemplate: "\n• ")
        }
        if let cellCloseRegex = try? NSRegularExpression(pattern: "</(?:td|th)\\s*>", options: [.caseInsensitive]) {
            text = cellCloseRegex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text), withTemplate: " ")
        }
        if let blockCloseRegex = try? NSRegularExpression(
            pattern: "</(?:p|div|li|ul|ol|h[1-6]|tr|blockquote|pre)>",
            options: [.caseInsensitive]
        ) {
            text = blockCloseRegex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text), withTemplate: "\n")
        }
        if let tagRegex = try? NSRegularExpression(pattern: "<[^>]+>") {
            text = tagRegex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text), withTemplate: "")
        }

        text = decodeHTMLEntities(text)

        let rawLines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        let normalizedLines = rawLines.map { line -> String in
            let collapsed = line.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
            return collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let joined = normalizedLines.joined(separator: "\n")
        let collapsedNewlines = joined.replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
        return collapsedNewlines.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decodeHTMLEntities(_ text: String) -> String {
        guard text.contains("&"),
              let regex = try? NSRegularExpression(pattern: "&(?:#([0-9]+)|#x([0-9a-fA-F]+)|([a-zA-Z]+));") else {
            return text
        }
        let nsString = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsString.length))
        guard !matches.isEmpty else { return text }

        let result = NSMutableString()
        var cursor = 0
        for match in matches {
            if match.range.location > cursor {
                result.append(nsString.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            }
            var replacement: String?
            if match.range(at: 1).location != NSNotFound {
                let digits = nsString.substring(with: match.range(at: 1))
                if let code = UInt32(digits), let scalar = UnicodeScalar(code) {
                    replacement = String(scalar)
                }
            } else if match.range(at: 2).location != NSNotFound {
                let hex = nsString.substring(with: match.range(at: 2))
                if let code = UInt32(hex, radix: 16), let scalar = UnicodeScalar(code) {
                    replacement = String(scalar)
                }
            } else if match.range(at: 3).location != NSNotFound {
                switch nsString.substring(with: match.range(at: 3)).lowercased() {
                case "amp": replacement = "&"
                case "lt": replacement = "<"
                case "gt": replacement = ">"
                case "quot": replacement = "\""
                case "apos": replacement = "'"
                case "nbsp": replacement = " "
                default: replacement = nil
                }
            }
            result.append(replacement ?? nsString.substring(with: match.range))
            cursor = match.range.location + match.range.length
        }
        if cursor < nsString.length {
            result.append(nsString.substring(from: cursor))
        }
        return result as String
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
        guard let regex = try? NSRegularExpression(
            pattern: "ed25519:([A-Za-z0-9+/=]{80,100})",
            options: [.caseInsensitive]
        ) else {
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
            guard !isExcludedAsset(filename: asset.name) else {
                continue
            }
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

    private static func isExcludedAsset(filename: String) -> Bool {
        let lower = filename.lowercased()
        let tokens = Set(lower.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
        if tokens.contains("dsym") || tokens.contains("dsyms") || lower.contains(".dsym") {
            return true
        }
        if tokens.contains("symbol") || tokens.contains("symbols") {
            return true
        }
        if tokens.contains("source") || tokens.contains("sources") || tokens.contains("src") {
            return true
        }
        return false
    }

    private static func classifyAssetArchitecture(filename: String) -> AssetArchClassification {
        let lower = filename.lowercased()
        let tokens = Set(lower.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })

        let hasArm64 = tokens.contains("arm64")
            || tokens.contains("arm64e")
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

        var activeSectionAssets: Set<String> = []
        var unlabeledCandidates: [String] = []

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            let lineMentions = mentionedAssetFilenames(in: line)

            if !lineMentions.isEmpty {
                activeSectionAssets = lineMentions
            } else if isSectionBoundaryLine(trimmed) {
                activeSectionAssets = []
            }

            guard let value = extract(line) else {
                continue
            }

            if lineMentions.contains(targetLower) {
                return value
            }
            if lineMentions.isEmpty && activeSectionAssets == [targetLower] {
                return value
            }
            if lineMentions.isEmpty && activeSectionAssets.isEmpty {
                unlabeledCandidates.append(value)
            }
        }

        let uniqueUnlabeled = Set(unlabeledCandidates)
        if uniqueUnlabeled.count == 1 {
            return unlabeledCandidates.first
        }
        return nil
    }

    private static func isSectionBoundaryLine(_ trimmed: String) -> Bool {
        if trimmed.hasPrefix("#") {
            return true
        }
        guard trimmed.count >= 3 else { return false }
        let chars = Set(trimmed)
        return chars == ["-"] || chars == ["*"] || chars == ["_"] || chars == ["="]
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

    struct RawAsset: Decodable {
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

private final class AtomFeedXMLDelegate: NSObject, XMLParserDelegate {
    private let owner: String
    private let repo: String

    private(set) var entries: [GitHubReleaseUpdateClient.AtomReleaseEntry] = []

    private var insideEntry = false
    private var elementDepthInsideEntry = 0
    private var activeField = ""
    private var titleBuffer = ""
    private var updatedBuffer = ""
    private var contentBuffer = ""
    private var alternateLinkURL: URL?

    private let isoWithFraction: ISO8601DateFormatter = {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fmt
    }()

    private let isoPlain: ISO8601DateFormatter = {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        return fmt
    }()

    init(owner: String, repo: String) {
        self.owner = owner
        self.repo = repo
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        if elementName == "entry" {
            insideEntry = true
            elementDepthInsideEntry = 0
            activeField = ""
            titleBuffer = ""
            updatedBuffer = ""
            contentBuffer = ""
            alternateLinkURL = nil
            return
        }

        guard insideEntry else { return }
        elementDepthInsideEntry += 1

        if elementDepthInsideEntry == 1 {
            if elementName == "link",
               let href = attributeDict["href"],
               (attributeDict["rel"] == nil || attributeDict["rel"] == "alternate"),
               let baseURL = URL(string: "https://github.com"),
               let resolved = URL(string: href, relativeTo: baseURL)?.absoluteURL {
                alternateLinkURL = resolved
            } else if elementName == "title" || elementName == "updated" || elementName == "content" {
                activeField = elementName
            } else {
                activeField = ""
            }
        } else {
            activeField = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        appendActiveFieldText(string)
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let string = String(data: CDATABlock, encoding: .utf8) {
            appendActiveFieldText(string)
        }
    }

    private func appendActiveFieldText(_ string: String) {
        guard insideEntry else { return }
        switch activeField {
        case "title":
            titleBuffer += string
        case "updated":
            updatedBuffer += string
        case "content":
            contentBuffer += string
        default:
            break
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        guard insideEntry else { return }

        if elementName == "entry" && elementDepthInsideEntry == 0 {
            if let htmlURL = alternateLinkURL,
               let tagName = GitHubReleaseUpdateClient.extractReleaseTag(from: htmlURL, owner: owner, repo: repo),
               let version = SemanticVersion(tagName) {
                let rawTitle = titleBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                let title = rawTitle.isEmpty ? tagName : rawTitle
                let updatedString = updatedBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                let publishedAt = isoWithFraction.date(from: updatedString) ?? isoPlain.date(from: updatedString)
                let plainNotes = GitHubReleaseUpdateClient.htmlToPlainText(contentBuffer)
                entries.append(
                    GitHubReleaseUpdateClient.AtomReleaseEntry(
                        tagName: tagName,
                        version: version,
                        title: title,
                        notes: plainNotes,
                        publishedAt: publishedAt,
                        htmlURL: htmlURL
                    )
                )
            }
            insideEntry = false
            activeField = ""
            return
        }

        if elementDepthInsideEntry == 1 {
            activeField = ""
        }
        elementDepthInsideEntry = max(0, elementDepthInsideEntry - 1)
    }
}

final class DownloadTaskCoordinator: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private enum State {
        case idle
        case cancelledBeforeStart
        case running(CheckedContinuation<URL, Error>)
        case completedPendingDelivery(Result<URL, Error>)
        case completed
    }

    private let lock = NSLock()
    private let destinationURL: URL
    private let expectedBytes: Int64
    private let maxBytes: Int64
    private let onProgress: @Sendable (Double?) -> Void

    private weak var task: URLSessionDownloadTask?
    private var session: URLSession?
    private var state: State = .idle
    private var moveError: Error?
    private var terminalError: Error?

    init(
        destinationURL: URL,
        expectedBytes: Int64,
        maxBytes: Int64 = GitHubReleaseUpdateClient.maxAssetDownloadBytes,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) {
        self.destinationURL = destinationURL
        self.expectedBytes = expectedBytes
        self.maxBytes = maxBytes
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
        switch state {
        case .idle:
            state = .running(continuation)
            let taskToResume = self.task
            lock.unlock()
            taskToResume?.resume()
        case .cancelledBeforeStart:
            state = .completed
            let taskToCancel = self.task
            let activeSession = self.session
            self.task = nil
            self.session = nil
            lock.unlock()
            taskToCancel?.cancel()
            activeSession?.invalidateAndCancel()
            continuation.resume(throwing: CancellationError())
        case .completedPendingDelivery(let result):
            state = .completed
            let activeSession = self.session
            self.task = nil
            self.session = nil
            lock.unlock()
            activeSession?.finishTasksAndInvalidate()
            continuation.resume(with: result)
        case .running, .completed:
            lock.unlock()
            continuation.resume(throwing: AppUpdateError.invalidResponse)
        }
    }

    func cancel() {
        lock.lock()
        if terminalError != nil {
            lock.unlock()
            return
        }
        switch state {
        case .idle:
            state = .cancelledBeforeStart
            let taskToCancel = self.task
            lock.unlock()
            taskToCancel?.cancel()
        case .running(let continuation):
            if let taskToCancel = self.task {
                lock.unlock()
                taskToCancel.cancel()
            } else {
                state = .completed
                let activeSession = self.session
                self.session = nil
                lock.unlock()
                activeSession?.invalidateAndCancel()
                continuation.resume(throwing: CancellationError())
            }
        case .cancelledBeforeStart, .completedPendingDelivery, .completed:
            lock.unlock()
        }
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
            failAndCancel(task: task, error: AppUpdateError.untrustedDownloadURL)
            completionHandler(nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        if totalBytesWritten > maxBytes || (totalBytesExpectedToWrite > 0 && totalBytesExpectedToWrite > maxBytes) {
            failAndCancel(
                task: downloadTask,
                error: AppUpdateError.networkError("Размер файла обновления превышает допустимый лимит.")
            )
            return
        }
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
        if let attrs = try? FileManager.default.attributesOfItem(atPath: location.path),
           let fileSize = (attrs[.size] as? NSNumber)?.int64Value,
           fileSize > maxBytes {
            storeMoveError(AppUpdateError.networkError("Размер файла обновления превышает допустимый лимит."))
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
            lock.lock()
            let recordedTerminalError = terminalError
            lock.unlock()
            if let recordedTerminalError {
                finish(with: .failure(recordedTerminalError))
                return
            }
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

    private func failAndCancel(task: URLSessionTask?, error: Error) {
        lock.lock()
        if terminalError == nil {
            terminalError = error
        }
        let failure = terminalError ?? error
        lock.unlock()
        task?.cancel()
        finish(with: .failure(failure))
    }

    private func storeMoveError(_ error: Error) {
        lock.lock()
        moveError = error
        lock.unlock()
    }

    func finish(with result: Result<URL, Error>) {
        lock.lock()
        switch state {
        case .idle, .cancelledBeforeStart:
            state = .completedPendingDelivery(result)
            let activeSession = self.session
            self.session = nil
            lock.unlock()
            activeSession?.finishTasksAndInvalidate()
        case .running(let continuation):
            state = .completed
            let activeSession = self.session
            self.task = nil
            self.session = nil
            lock.unlock()
            activeSession?.finishTasksAndInvalidate()
            continuation.resume(with: result)
        case .completedPendingDelivery, .completed:
            lock.unlock()
        }
    }
}
