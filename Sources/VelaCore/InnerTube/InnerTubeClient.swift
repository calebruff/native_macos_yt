import Foundation

public enum InnerTubeError: Error, LocalizedError, Sendable {
    case notAuthenticated
    case httpError(Int)
    case invalidResponse
    case networkError(String)

    public var errorDescription: String? {
        switch self {
        case .notAuthenticated:
            return "Требуется вход в аккаунт Google"
        case .httpError(let code):
            return "Ошибка сервера YouTube (HTTP \(code))"
        case .invalidResponse:
            return "Не удалось распознать ответ YouTube"
        case .networkError(let message):
            return "Ошибка сети: \(message)"
        }
    }
}

public actor InnerTubeClient: InnerTubeService {
    public typealias SessionRecoveryHandler = @Sendable () async -> AuthCredentials?
    public typealias SessionExpiredHandler = @Sendable (String?) async -> Void

    private final class InnerTubeRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let onRedirectResponse: @Sendable (HTTPURLResponse) -> Void

        init(onRedirectResponse: @escaping @Sendable (HTTPURLResponse) -> Void) {
            self.onRedirectResponse = onRedirectResponse
            super.init()
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            onRedirectResponse(response)
            let allowed = InnerTubeClient.allowedRedirectRequest(
                from: task.originalRequest,
                response: response,
                newRequest: request
            )
            completionHandler(allowed)
        }
    }

    private final class OwnedSessionHolder: @unchecked Sendable {
        let session: URLSession
        let generation: UInt64
        init(session: URLSession, generation: UInt64) {
            self.session = session
            self.generation = generation
        }
        deinit { session.finishTasksAndInvalidate() }
    }

    private let injectedSession: URLSession?
    private var ownedSessionHolder: OwnedSessionHolder?
    private var ownsSession: Bool { injectedSession == nil }
    private var credentials: AuthCredentials
    private var lastExternalCredentials: AuthCredentials?
    private var sessionNamespace: String?
    private var credentialGeneration: UInt64 = 0
    private var cookieRevision: UInt64 = 0
    private var sessionResetRevision: UInt64 = 0
    private var clientVersion: String
    private var visitorData: String?
    private var cachedTopbarPremium: Bool?
    private var cachedTopbarAvatarURL: URL?
    private var sessionRecoveryHandler: SessionRecoveryHandler?
    private var onSessionExpired: SessionExpiredHandler?
    private var lastContextBootstrapAt: Date?
    private var inFlightRecovery: (id: UUID, task: Task<(recovered: Bool, credentialsChanged: Bool), Never>)?
    private enum MutationTarget: Hashable, Sendable {
        case watchLater(String)
        case like(String)
        case subscription(String)
    }

    private struct MutationKey: Hashable {
        let namespace: String?
        let target: MutationTarget
    }

    private var mutationTails: [MutationKey: (id: UUID, task: Task<Void, Error>)] = [:]
    private let languageCode: String
    private let regionCode: String

    private static let baseEndpoint = URL(string: "https://www.youtube.com/youtubei/v1/")!
    private static let userAgent = BrowserUserAgent.safariUserAgent()

    internal static func isValidInnerTubeResponseURL(_ url: URL?) -> Bool {
        guard let url,
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "www.youtube.com" else {
            return false
        }
        return true
    }

    internal static func allowedRedirectRequest(
        from originalRequest: URLRequest?,
        response: HTTPURLResponse,
        newRequest: URLRequest
    ) -> URLRequest? {
        guard isValidInnerTubeResponseURL(newRequest.url) else {
            return nil
        }
        let originalMethod = originalRequest?.httpMethod?.uppercased() ?? "GET"
        if originalMethod == "POST" {
            guard let path = newRequest.url?.path, path.hasPrefix("/youtubei/v1/") else {
                return nil
            }
        }
        _ = response
        return newRequest
    }

    private static func makeDefaultSession(
        onRedirectResponse: @escaping @Sendable (HTTPURLResponse) -> Void = { _ in }
    ) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 6
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = false
        let delegate = InnerTubeRedirectDelegate(onRedirectResponse: onRedirectResponse)
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    private func makeOwnedSession() -> URLSession {
        let generation = credentialGeneration
        return Self.makeDefaultSession { [weak self] response in
            Task { [weak self] in
                await self?.applyResponseCookies(from: response, requestGeneration: generation)
            }
        }
    }

    private func activeSession() -> URLSession {
        if let injectedSession {
            return injectedSession
        }
        if let holder = ownedSessionHolder, holder.generation == credentialGeneration {
            return holder.session
        }
        let created = makeOwnedSession()
        ownedSessionHolder = OwnedSessionHolder(session: created, generation: credentialGeneration)
        return created
    }

    internal func activeOwnedSessionForTesting() -> (session: URLSession, generation: UInt64)? {
        guard ownsSession else { return nil }
        let s = activeSession()
        return (s, ownedSessionHolder?.generation ?? credentialGeneration)
    }

    internal var currentOwnedSessionGenerationForTesting: UInt64? {
        ownedSessionHolder?.generation
    }

    internal func currentCookieHeaderForTesting(for url: URL) -> String {
        credentials.cookieHeader(for: url)
    }

    public init(
        credentials: AuthCredentials = AuthCredentials(cookieHeader: ""),
        session: URLSession? = nil,
        sessionRecoveryHandler: SessionRecoveryHandler? = nil,
        onSessionExpired: SessionExpiredHandler? = nil
    ) {
        self.injectedSession = session
        self.credentials = credentials
        self.lastExternalCredentials = credentials
        self.sessionNamespace = credentials.cacheNamespace
        self.sessionRecoveryHandler = sessionRecoveryHandler
        self.onSessionExpired = onSessionExpired
        self.clientVersion = "2.20261101.00.00"
        self.visitorData = credentials.visitorData

        let preferredLang = Locale.preferredLanguages.first ?? "ru"
        self.languageCode = preferredLang.hasPrefix("ru") ? "ru" : "en"
        self.regionCode = Locale.current.region?.identifier ?? "US"
    }

    public func setSessionRecoveryHandler(_ handler: SessionRecoveryHandler?) {
        self.sessionRecoveryHandler = handler
    }

    public func setSessionExpiredHandler(_ handler: SessionExpiredHandler?) {
        self.onSessionExpired = handler
    }

    public func updateCredentials(_ newCredentials: AuthCredentials) {
        let targetNamespace = newCredentials.cacheNamespace
        let accountChanged = (self.sessionNamespace != targetNamespace)
        let credentialsChanged = (self.credentials != newCredentials)
        self.credentials = newCredentials
        self.lastExternalCredentials = newCredentials
        if credentialsChanged || accountChanged || !newCredentials.isAuthenticated {
            cookieRevision &+= 1
        }
        if let vData = newCredentials.visitorData, !vData.isEmpty {
            self.visitorData = vData
        } else if accountChanged || !newCredentials.isAuthenticated {
            self.visitorData = nil
        }
        if accountChanged || !newCredentials.isAuthenticated {
            self.sessionNamespace = newCredentials.isAuthenticated ? targetNamespace : nil
            credentialGeneration &+= 1
            self.ownedSessionHolder = nil
            self.cachedTopbarPremium = nil
            self.cachedTopbarAvatarURL = nil
            self.lastContextBootstrapAt = nil
            self.inFlightRecovery?.task.cancel()
            self.inFlightRecovery = nil
        }
    }

    public func resetNetworkSession() async {
        performSessionReset(ifNotResetSince: nil)
    }

    private func performSessionReset(ifNotResetSince expectedRevision: UInt64?) {
        guard ownsSession else { return }
        if let expectedRevision, sessionResetRevision > expectedRevision {
            return
        }
        sessionResetRevision &+= 1
        ownedSessionHolder = OwnedSessionHolder(session: makeOwnedSession(), generation: credentialGeneration)
    }

    public func bootstrapClientContextIfStale(maxAge: TimeInterval = 1800) async {
        if let lastContextBootstrapAt, Date().timeIntervalSince(lastContextBootstrapAt) < maxAge {
            return
        }
        await bootstrapClientContext()
    }

    /// Refreshes clientVersion and visitorData from YouTube's lightweight bootstrap response when online.
    public func bootstrapClientContext() async {
        guard let url = URL(string: "https://www.youtube.com/sw.js_data") else { return }
        let generation = credentialGeneration
        var request = URLRequest(url: url)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        let cookieHeader = credentials.cookieHeader(for: url)
        if !cookieHeader.isEmpty {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }

        do {
            let (data, response) = try await activeSession().data(for: request)
            guard generation == credentialGeneration else { return }
            guard let http = response as? HTTPURLResponse else {
                return
            }

            applyResponseCookies(from: http, requestGeneration: generation)
            guard generation == credentialGeneration else { return }
            guard Self.isValidInnerTubeResponseURL(http.url),
                  (200..<300).contains(http.statusCode),
                  let rawText = String(data: data, encoding: .utf8) else {
                return
            }

            var extractedAnyContext = false
            if let versionMatch = Self.firstRegexCapture(#""INNERTUBE_CLIENT_VERSION"\s*:\s*"([^"]+)""#, in: rawText)
                ?? Self.firstRegexCapture(#"2\.\d{8}\.\d{2}\.\d{2}"#, in: rawText, fullMatch: true) {
                self.clientVersion = versionMatch
                extractedAnyContext = true
            }
            if let visitorMatch = Self.firstRegexCapture(#""VISITOR_DATA"\s*:\s*"([^"]+)""#, in: rawText) {
                if self.visitorData == nil {
                    self.visitorData = visitorMatch
                }
                extractedAnyContext = true
            }
            if extractedAnyContext {
                self.lastContextBootstrapAt = Date()
            }
        } catch {
            // Non-fatal: defaults remain active.
        }
    }

    // MARK: - Feeds

    private nonisolated static func parseJSONOffActor(_ data: Data) async -> Result<JSONNode, Error> {
        do {
            return .success(try JSONNode.parse(data: data))
        } catch {
            return .failure(error)
        }
    }

    public func fetchHome(continuation: String? = nil) async throws -> FeedPage {
        let generation = credentialGeneration
        var extra: [String: any Sendable] = [:]
        if let continuation {
            extra["continuation"] = continuation
        } else {
            extra["browseId"] = "FEwhat_to_watch"
        }
        let (_, root) = try await postParsed(path: "browse", extraBody: extra)
        if generation == credentialGeneration {
            if let topbarPremium = InnerTubeParsers.parseIsPremiumFromTopbar(node: root) {
                cachedTopbarPremium = topbarPremium
            }
            if let topbarAvatar = InnerTubeParsers.parseTopbarAvatarURL(node: root) {
                cachedTopbarAvatarURL = topbarAvatar
            }
        }
        return try InnerTubeParsers.parseFeed(root: root, allowShelfSections: false)
    }

    public func fetchSubscriptionsFeed(continuation: String? = nil) async throws -> FeedPage {
        try requireAuth()
        let generation = credentialGeneration
        var extra: [String: any Sendable] = [:]
        if let continuation {
            extra["continuation"] = continuation
        } else {
            extra["browseId"] = "FEsubscriptions"
        }
        let (_, root) = try await postParsed(path: "browse", extraBody: extra)
        if generation == credentialGeneration {
            if let topbarPremium = InnerTubeParsers.parseIsPremiumFromTopbar(node: root) {
                cachedTopbarPremium = topbarPremium
            }
            if let topbarAvatar = InnerTubeParsers.parseTopbarAvatarURL(node: root) {
                cachedTopbarAvatarURL = topbarAvatar
            }
        }
        return try InnerTubeParsers.parseFeed(root: root, allowShelfSections: true)
    }

    public func fetchSubscribedChannels() async throws -> [ChannelSummary] {
        try await fetchSubscriptionPage().channels
    }

    public func fetchSubscriptionPage() async throws -> SubscriptionPage {
        try requireAuth()

        async let guideResult = postResult(path: "guide")
        async let channelsResult = postResult(path: "browse", extraBody: ["browseId": "FEchannels"])

        let (guideRes, channelsRes) = await (guideResult, channelsResult)
        if case .failure(let error) = channelsRes, error is CancellationError {
            throw error
        }
        if case .failure(let error) = guideRes, error is CancellationError {
            throw error
        }
        try Task.checkCancellation()

        let guideParsed = try? guideRes.get()
        let channelsParsed = try? channelsRes.get()

        if guideParsed == nil && channelsParsed == nil {
            if case .failure(let error) = channelsRes, case InnerTubeError.notAuthenticated = error {
                throw error
            }
            if case .failure(let error) = guideRes, case InnerTubeError.notAuthenticated = error {
                throw error
            }
            if case .failure(let error) = channelsRes {
                throw error
            }
            if case .failure(let error) = guideRes {
                throw error
            }
            throw InnerTubeError.invalidResponse
        }
        return InnerTubeParsers.parseSubscriptionPage(guideRoot: guideParsed?.root, channelsBrowseRoot: channelsParsed?.root)
    }

    public func fetchChannelVideos(channelId: String, continuation: String? = nil) async throws -> FeedPage {
        var extra: [String: any Sendable] = [:]
        if let continuation {
            extra["continuation"] = continuation
        } else {
            extra["browseId"] = channelId
            extra["params"] = "EgZ2aWRlb3PyBgQKAjoA" // Videos tab only (excludes Shorts & Community tabs)
        }
        let (_, root) = try await postParsed(path: "browse", extraBody: extra)
        return try InnerTubeParsers.parseFeed(root: root, allowShelfSections: true)
    }

    public func fetchHistory(continuation: String? = nil) async throws -> FeedPage {
        try requireAuth()
        var extra: [String: any Sendable] = [:]
        if let continuation {
            extra["continuation"] = continuation
        } else {
            extra["browseId"] = "FEhistory"
        }
        let (_, root) = try await postParsed(path: "browse", extraBody: extra)
        return try InnerTubeParsers.parseFeed(root: root, allowShelfSections: true)
    }

    public func fetchPlaylist(playlistId: String, continuation: String? = nil) async throws -> FeedPage {
        let normalizedID = playlistId.hasPrefix("VL") ? String(playlistId.dropFirst(2)) : playlistId
        let isLibraryPlaylist = (normalizedID == "WL" || normalizedID == "LL")
        if isLibraryPlaylist {
            try requireAuth()
        }
        var extra: [String: any Sendable] = [:]
        if let continuation {
            extra["continuation"] = continuation
        } else {
            extra["browseId"] = normalizedID.isEmpty ? playlistId : "VL\(normalizedID)"
        }
        let (_, root) = try await postParsed(path: "browse", extraBody: extra)
        let libraryID = isLibraryPlaylist ? normalizedID : nil
        return try InnerTubeParsers.parseFeed(root: root, allowShelfSections: true, libraryPlaylistID: libraryID)
    }

    public func fetchUserPlaylists() async throws -> [PlaylistSummary] {
        try requireAuth()

        async let browseResult = postResult(path: "browse", extraBody: ["browseId": "FEplaylist_aggregation"])
        async let guideResult = postResult(path: "guide")

        let (browseRes, guideRes) = await (browseResult, guideResult)
        if case .failure(let error) = browseRes, error is CancellationError {
            throw error
        }
        if case .failure(let error) = guideRes, error is CancellationError {
            throw error
        }
        try Task.checkCancellation()

        let browseParsed = try? browseRes.get()
        let guideParsed = try? guideRes.get()

        if browseParsed == nil && guideParsed == nil {
            if case .failure(let error) = browseRes {
                throw error
            }
            if case .failure(let error) = guideRes {
                throw error
            }
            throw InnerTubeError.invalidResponse
        }

        return InnerTubeParsers.parseUserPlaylists(browseRoot: browseParsed?.root, guideRoot: guideParsed?.root)
    }

    public func fetchPlaylistLatestThumbnail(playlistId: String) async throws -> URL? {
        let browseId = playlistId.hasPrefix("VL") ? playlistId : "VL\(playlistId)"
        let (_, root) = try await postParsed(path: "browse", extraBody: ["browseId": browseId])
        return try InnerTubeParsers.parsePlaylistLatestThumbnail(root: root)
    }

    public func fetchAccountInfo() async throws -> AccountInfo {
        try requireAuth()
        let generation = credentialGeneration
        async let menuResult = postResult(path: "account/account_menu")

        var topbarRoot: JSONNode?
        var topbarError: Error?
        if cachedTopbarPremium == nil || cachedTopbarAvatarURL == nil {
            switch await postResult(path: "browse", extraBody: ["browseId": "FEwhat_to_watch"]) {
            case .success(let parsed):
                topbarRoot = parsed.root
                if generation == credentialGeneration {
                    if let topbarPremium = InnerTubeParsers.parseIsPremiumFromTopbar(node: parsed.root) {
                        cachedTopbarPremium = topbarPremium
                    }
                    if let topbarAvatar = InnerTubeParsers.parseTopbarAvatarURL(node: parsed.root) {
                        cachedTopbarAvatarURL = topbarAvatar
                    }
                }
            case .failure(let error):
                topbarError = error
            }
        }

        let menuRes = await menuResult
        if case .failure(let error) = menuRes, error is CancellationError {
            throw error
        }
        if let topbarError, topbarError is CancellationError {
            throw topbarError
        }
        try Task.checkCancellation()

        let menuRoot = try? menuRes.get().root
        if menuRoot == nil && topbarRoot == nil {
            if case .failure(let error) = menuRes {
                throw error
            }
            if let topbarError {
                throw topbarError
            }
            throw InnerTubeError.invalidResponse
        }

        let fallbackAvatar = (generation == credentialGeneration) ? cachedTopbarAvatarURL : nil
        let fallbackPremium = (generation == credentialGeneration) && (cachedTopbarPremium == true)
        let parsed = InnerTubeParsers.parseAccountInfo(accountMenuRoot: menuRoot, topbarRoot: topbarRoot)
        return AccountInfo(
            displayName: parsed.displayName,
            handle: parsed.handle,
            avatarURL: parsed.avatarURL ?? fallbackAvatar,
            isPremium: parsed.isPremium || fallbackPremium
        )
    }

    public func searchVideos(query: String, continuation: String? = nil) async throws -> FeedPage {
        var extra: [String: any Sendable] = [:]
        if let continuation {
            extra["continuation"] = continuation
        } else {
            extra["query"] = query
            extra["params"] = "EgIQAQ==" // Filter: Videos only
        }
        let (_, root) = try await postParsed(path: "search", extraBody: extra)
        return try InnerTubeParsers.parseFeed(root: root, allowShelfSections: true)
    }

    // MARK: - Watch Page & Comments

    public func fetchWatchDetails(videoId: String) async throws -> WatchDetails {
        let (_, root) = try await postParsed(path: "next", extraBody: ["videoId": videoId])
        return try InnerTubeParsers.parseWatchDetails(videoId: videoId, root: root)
    }

    public func fetchComments(continuation: String) async throws -> CommentsPage {
        let (_, root) = try await postParsed(path: "next", extraBody: ["continuation": continuation])
        return try InnerTubeParsers.parseComments(root: root)
    }

    // MARK: - Account Actions

    public func setLikeStatus(videoId: String, liked: Bool) async throws {
        try await setLikeStatus(videoId: videoId, liked: liked, expectedSessionNamespace: nil)
    }

    public func setLikeStatus(videoId: String, liked: Bool, expectedSessionNamespace: String?) async throws {
        try await enqueueMutation(.like(videoId), enabled: liked, expectedSessionNamespace: expectedSessionNamespace)
    }

    public func editWatchLater(videoId: String, add: Bool) async throws {
        try await editWatchLater(videoId: videoId, add: add, expectedSessionNamespace: nil)
    }

    public func editWatchLater(videoId: String, add: Bool, expectedSessionNamespace: String?) async throws {
        try await enqueueMutation(.watchLater(videoId), enabled: add, expectedSessionNamespace: expectedSessionNamespace)
    }

    public func setSubscription(channelId: String, subscribe: Bool) async throws {
        try await setSubscription(channelId: channelId, subscribe: subscribe, expectedSessionNamespace: nil)
    }

    public func setSubscription(channelId: String, subscribe: Bool, expectedSessionNamespace: String?) async throws {
        try await enqueueMutation(.subscription(channelId), enabled: subscribe, expectedSessionNamespace: expectedSessionNamespace)
    }

    private func enqueueMutation(_ target: MutationTarget, enabled: Bool, expectedSessionNamespace: String?) async throws {
        try Task.checkCancellation()
        try requireAuth(expectedSessionNamespace: expectedSessionNamespace)
        let anchorNamespace = sessionNamespace
        let generation = credentialGeneration
        let key = MutationKey(namespace: anchorNamespace, target: target)
        let previous = mutationTails[key]?.task
        let id = UUID()
        // Await the previous write even when it failed. Other accounts, objects
        // and action types can proceed independently.
        let task = Task<Void, Error> { [weak self] in
            if let previous { _ = try? await previous.value }
            try Task.checkCancellation()
            guard let self else { throw CancellationError() }
            try await self.performMutation(key, enabled: enabled, generation: generation)
        }
        mutationTails[key] = (id, task)
        defer {
            if mutationTails[key]?.id == id {
                mutationTails.removeValue(forKey: key)
            }
        }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func performMutation(_ key: MutationKey, enabled: Bool, generation: UInt64) async throws {
        guard credentialGeneration == generation, sessionNamespace == key.namespace else {
            throw InnerTubeError.notAuthenticated
        }
        try requireAuth(expectedSessionNamespace: key.namespace)

        let path: String
        let body: [String: any Sendable]
        switch key.target {
        case .watchLater(let videoId):
            path = "browse/edit_playlist"
            let action = enabled
                ? ["action": "ACTION_ADD_VIDEO", "addedVideoId": videoId]
                : ["action": "ACTION_REMOVE_VIDEO_BY_VIDEO_ID", "removedVideoId": videoId]
            body = ["playlistId": "WL", "actions": [action]]
        case .like(let videoId):
            path = enabled ? "like/like" : "like/removelike"
            body = ["target": ["videoId": videoId]]
        case .subscription(let channelId):
            path = enabled ? "subscription/subscribe" : "subscription/unsubscribe"
            body = ["channelIds": [channelId]]
        }

        let (_, parseResult) = try await postMaybeParsed(
            path: path,
            extraBody: body,
            allowTransportRetry: false,
            allowLoggedOutRetry: false,
            allowAuthRetry: false,
            expectedSessionNamespace: key.namespace
        )
        guard let root = try? parseResult.get() else {
            throw InnerTubeError.invalidResponse
        }
        let valid = root.keys != nil && root["error"] == nil && !InnerTubeParsers.containsErrorAlert(root)
        // Playlist edits have an explicit result. Preserve its precedence over tracking metadata.
        if case .watchLater = key.target, valid, root["status"]?.string == "STATUS_SUCCEEDED" { return }
        if Self.responseIndicatesLoggedOut(root: root) { throw InnerTubeError.notAuthenticated }
        if case .watchLater = key.target { throw InnerTubeError.invalidResponse }
        // Likes and subscriptions can succeed without a status, but a
        // declared failure must never confirm an optimistic edit.
        guard valid, root["status"]?.string != "STATUS_FAILED" else {
            throw InnerTubeError.invalidResponse
        }
    }

    // MARK: - Request Mechanics

    private func requireAuth(expectedSessionNamespace: String? = nil) throws {
        guard credentials.isAuthenticated else {
            throw InnerTubeError.notAuthenticated
        }
        if let expectedSessionNamespace, sessionNamespace != expectedSessionNamespace {
            throw InnerTubeError.notAuthenticated
        }
    }

    private func makeContext() -> [String: Any] {
        var client: [String: Any] = [
            "clientName": "WEB",
            "clientVersion": clientVersion,
            "hl": languageCode,
            "gl": regionCode,
            "utcOffsetMinutes": TimeZone.current.secondsFromGMT() / 60,
            "platform": "DESKTOP"
        ]
        if let visitorData, !visitorData.isEmpty {
            client["visitorData"] = visitorData
        }
        return [
            "client": client,
            "user": ["lockedSafetyMode": false],
            "request": ["useSsl": true]
        ]
    }

    private func serializeBody(_ extra: [String: any Sendable] = [:]) throws -> Data {
        var payload: [String: Any] = extra
        payload["context"] = makeContext()
        return try JSONSerialization.data(withJSONObject: payload, options: [])
    }

    private func postResult(
        path: String,
        extraBody: [String: any Sendable] = [:],
        allowTransportRetry: Bool = true,
        allowLoggedOutRetry: Bool = true
    ) async -> Result<(data: Data, root: JSONNode), Error> {
        do {
            return .success(
                try await postParsed(
                    path: path,
                    extraBody: extraBody,
                    allowTransportRetry: allowTransportRetry,
                    allowLoggedOutRetry: allowLoggedOutRetry
                )
            )
        } catch {
            return .failure(error)
        }
    }

    private func postParsed(
        path: String,
        extraBody: [String: any Sendable] = [:],
        allowTransportRetry: Bool = true,
        allowLoggedOutRetry: Bool = true,
        allowAuthRetry: Bool = true,
        expectedSessionNamespace: String? = nil
    ) async throws -> (data: Data, root: JSONNode) {
        let (data, parseResult) = try await postMaybeParsed(
            path: path,
            extraBody: extraBody,
            allowTransportRetry: allowTransportRetry,
            allowLoggedOutRetry: allowLoggedOutRetry,
            allowAuthRetry: allowAuthRetry,
            expectedSessionNamespace: expectedSessionNamespace
        )
        let root = try parseResult.get()
        return (data, root)
    }

    private func postMaybeParsed(
        path: String,
        extraBody: [String: any Sendable] = [:],
        allowTransportRetry: Bool = true,
        allowLoggedOutRetry: Bool = true,
        allowAuthRetry: Bool = true,
        expectedSessionNamespace: String? = nil
    ) async throws -> (data: Data, parseResult: Result<JSONNode, Error>) {
        guard var components = URLComponents(
            url: Self.baseEndpoint.appendingPathComponent(path),
            resolvingAgainstBaseURL: false
        ) else {
            throw InnerTubeError.invalidResponse
        }
        components.queryItems = [URLQueryItem(name: "prettyPrint", value: "false")]
        guard let url = components.url else {
            throw InnerTubeError.invalidResponse
        }

        if let expectedSessionNamespace, sessionNamespace != expectedSessionNamespace {
            throw InnerTubeError.notAuthenticated
        }

        let initialGeneration = credentialGeneration
        let initialNamespace = sessionNamespace
        let initialWasAuthenticated = credentials.isAuthenticated

        for attempt in 0...1 {
            try Task.checkCancellation()
            if let expectedSessionNamespace, sessionNamespace != expectedSessionNamespace {
                throw InnerTubeError.notAuthenticated
            }
            if attempt > 0 {
                guard credentialGeneration == initialGeneration,
                      sessionNamespace == initialNamespace,
                      credentials.isAuthenticated == initialWasAuthenticated else {
                    throw initialWasAuthenticated ? InnerTubeError.notAuthenticated : InnerTubeError.invalidResponse
                }
            }
            let requestCookieRevision = cookieRevision
            let requestResetRevision = sessionResetRevision
            let bodyData = try serializeBody(extraBody)

            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.httpBody = bodyData

            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("https://www.youtube.com", forHTTPHeaderField: "Origin")
            request.setValue("https://www.youtube.com/", forHTTPHeaderField: "Referer")
            request.setValue("1", forHTTPHeaderField: "X-YouTube-Client-Name")
            request.setValue(clientVersion, forHTTPHeaderField: "X-YouTube-Client-Version")
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")

            let cookieHeader = credentials.cookieHeader(for: url)
            if !cookieHeader.isEmpty {
                request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
            }
            if let authHeader = SAPISIDHasher.authorizationHeader(credentials: credentials) {
                request.setValue(authHeader, forHTTPHeaderField: "Authorization")
                request.setValue("https://www.youtube.com", forHTTPHeaderField: "X-Origin")
            }
            if let visitorData, !visitorData.isEmpty {
                request.setValue(visitorData, forHTTPHeaderField: "X-Goog-Visitor-Id")
            }

            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await activeSession().data(for: request)
            } catch {
                if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                    throw CancellationError()
                }
                if attempt == 0
                    && allowTransportRetry
                    && Self.isRecoverableTransportError(error)
                    && credentialGeneration == initialGeneration
                    && sessionNamespace == initialNamespace
                    && credentials.isAuthenticated == initialWasAuthenticated {
                    performSessionReset(ifNotResetSince: requestResetRevision)
                    continue
                }
                throw InnerTubeError.networkError(error.localizedDescription)
            }

            guard let httpResponse = response as? HTTPURLResponse else {
                throw InnerTubeError.invalidResponse
            }

            applyResponseCookies(from: httpResponse, requestGeneration: initialGeneration)

            guard Self.isValidInnerTubeResponseURL(httpResponse.url) else {
                throw InnerTubeError.invalidResponse
            }

            if (200..<300).contains(httpResponse.statusCode) {
                let parseResult = await Self.parseJSONOffActor(data)
                let parsedRoot = try? parseResult.get()
                if allowLoggedOutRetry,
                   initialWasAuthenticated,
                   let parsedRoot,
                   Self.responseIndicatesLoggedOut(root: parsedRoot) {
                    if attempt == 0 {
                        if cookieRevision > requestCookieRevision,
                           credentialGeneration == initialGeneration,
                           credentials.isAuthenticated {
                            continue
                        }
                        if await recoverSession(
                            forGeneration: initialGeneration,
                            requestCookieRevision: requestCookieRevision,
                            requestResetRevision: requestResetRevision,
                            requireCredentialChange: false
                        ) {
                            continue
                        }
                    } else if attempt == 1,
                              credentialGeneration == initialGeneration,
                              let handler = onSessionExpired {
                        let expiredNamespace = sessionNamespace ?? credentials.cacheNamespace
                        Task { await handler(expiredNamespace) }
                    }
                    throw InnerTubeError.notAuthenticated
                }
                return (data, parseResult)
            }

            if (httpResponse.statusCode == 401 || httpResponse.statusCode == 403)
                && allowAuthRetry
                && initialWasAuthenticated
                && attempt == 0 {
                if cookieRevision > requestCookieRevision,
                   credentialGeneration == initialGeneration,
                   credentials.isAuthenticated {
                    continue
                }
                let requireChange = (httpResponse.statusCode == 403)
                if await recoverSession(
                    forGeneration: initialGeneration,
                    requestCookieRevision: requestCookieRevision,
                    requestResetRevision: requestResetRevision,
                    requireCredentialChange: requireChange
                ) {
                    continue
                }
            }

            throw InnerTubeError.httpError(httpResponse.statusCode)
        }

        throw InnerTubeError.invalidResponse
    }

    private func applyResponseCookies(from response: HTTPURLResponse, requestGeneration: UInt64) {
        guard requestGeneration == credentialGeneration,
              let responseURL = response.url else {
            return
        }
        var headers: [String: String] = [:]
        headers.reserveCapacity(response.allHeaderFields.count)
        for (key, value) in response.allHeaderFields {
            if let keyString = key as? String, let valueString = value as? String {
                headers[keyString] = valueString
            }
        }
        guard !headers.isEmpty else { return }
        let parsed = HTTPCookie.cookies(withResponseHeaderFields: headers, for: responseURL)
        guard !parsed.isEmpty else { return }

        let expiredNamespace = self.sessionNamespace ?? self.credentials.cacheNamespace
        let updated = self.credentials.mergingResponseCookies(parsed, for: responseURL)
        let becameUnauthenticated = self.credentials.isAuthenticated && !updated.isAuthenticated
        if becameUnauthenticated {
            self.credentials = AuthCredentials(cookieHeader: "")
            self.lastExternalCredentials = nil
            self.visitorData = nil
            self.sessionNamespace = nil
            credentialGeneration &+= 1
            cookieRevision &+= 1
            self.ownedSessionHolder = nil
            self.cachedTopbarPremium = nil
            self.cachedTopbarAvatarURL = nil
            self.lastContextBootstrapAt = nil
            self.inFlightRecovery?.task.cancel()
            self.inFlightRecovery = nil
            if let handler = onSessionExpired {
                Task { await handler(expiredNamespace) }
            }
        } else if updated != self.credentials {
            self.credentials = updated
            cookieRevision &+= 1
            if self.sessionNamespace == nil, updated.isAuthenticated {
                self.sessionNamespace = updated.cacheNamespace
            }
        }
    }

    private func recoverSession(
        forGeneration generation: UInt64,
        requestCookieRevision: UInt64,
        requestResetRevision: UInt64,
        requireCredentialChange: Bool
    ) async -> Bool {
        guard generation == credentialGeneration, credentials.isAuthenticated else {
            return false
        }
        if cookieRevision > requestCookieRevision {
            return true
        }
        if let existing = inFlightRecovery {
            let outcome = await existing.task.value
            let changed = outcome.credentialsChanged || cookieRevision > requestCookieRevision
            return outcome.recovered
                && generation == credentialGeneration
                && (!requireCredentialChange || changed)
        }

        let handler = sessionRecoveryHandler
        let hadHandler = (handler != nil)
        let expectedSessionNamespace = sessionNamespace
        let expectedCredentialNamespace = credentials.cacheNamespace
        let recoveryID = UUID()

        let task = Task<(recovered: Bool, credentialsChanged: Bool), Never> { [weak self] in
            guard let self else { return (false, false) }
            let refreshed = await handler?()
            guard !Task.isCancelled else { return (false, false) }
            let applied = await self.applyRecoveredCredentials(
                refreshed,
                hadHandler: hadHandler,
                expectedSessionNamespace: expectedSessionNamespace,
                expectedCredentialNamespace: expectedCredentialNamespace,
                generation: generation
            )
            guard applied.allowed, !Task.isCancelled else { return (false, false) }
            await self.finishSessionRecoveryReset(
                generation: generation,
                requestResetRevision: requestResetRevision
            )
            let valid = await self.isRecoveryStillValid(
                expectedSessionNamespace: expectedSessionNamespace,
                generation: generation
            )
            return (valid, applied.credentialsChanged)
        }

        inFlightRecovery = (recoveryID, task)
        let outcome = await task.value
        if inFlightRecovery?.id == recoveryID {
            inFlightRecovery = nil
        }
        let changed = outcome.credentialsChanged || cookieRevision > requestCookieRevision
        return outcome.recovered
            && generation == credentialGeneration
            && (!requireCredentialChange || changed)
    }

    private func applyRecoveredCredentials(
        _ refreshed: AuthCredentials?,
        hadHandler: Bool,
        expectedSessionNamespace: String?,
        expectedCredentialNamespace: String?,
        generation: UInt64
    ) -> (allowed: Bool, credentialsChanged: Bool) {
        guard generation == credentialGeneration,
              credentials.isAuthenticated,
              sessionNamespace == expectedSessionNamespace else {
            return (false, false)
        }
        if let refreshed {
            let matchesExpectedAccount = refreshed.cacheNamespace == expectedSessionNamespace
                || (expectedCredentialNamespace != nil && refreshed.cacheNamespace == expectedCredentialNamespace)
            guard refreshed.isAuthenticated, matchesExpectedAccount else {
                return (false, false)
            }
            // Do not overwrite freshly rotated cookies when the external cookie store reports unchanged credentials.
            if refreshed == self.credentials || refreshed == self.lastExternalCredentials {
                return (true, false)
            }
            self.credentials = refreshed
            self.lastExternalCredentials = refreshed
            cookieRevision &+= 1
            if let vData = refreshed.visitorData, !vData.isEmpty {
                self.visitorData = vData
            }
            return (true, true)
        }
        return (!hadHandler, false)
    }

    private func finishSessionRecoveryReset(generation: UInt64, requestResetRevision: UInt64) async {
        guard generation == credentialGeneration else { return }
        performSessionReset(ifNotResetSince: requestResetRevision)
        await bootstrapClientContext()
    }

    private func isRecoveryStillValid(expectedSessionNamespace: String?, generation: UInt64) -> Bool {
        generation == credentialGeneration
            && credentials.isAuthenticated
            && sessionNamespace == expectedSessionNamespace
    }

    private static func isRecoverableTransportError(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .networkConnectionLost,
             .timedOut,
             .cannotConnectToHost,
             .cannotFindHost,
             .dnsLookupFailed,
             .cannotLoadFromNetwork:
            return true
        default:
            return false
        }
    }

    internal static func responseIndicatesLoggedOut(data: Data) -> Bool {
        guard data.range(of: Data("logged_in".utf8)) != nil,
              let root = try? JSONNode.parse(data: data) else {
            return false
        }
        return responseIndicatesLoggedOut(root: root)
    }

    internal static func responseIndicatesLoggedOut(root: JSONNode) -> Bool {
        guard let services = root["responseContext"]?["serviceTrackingParams"]?.array else {
            return false
        }
        var sawZero = false
        var sawOne = false
        for service in services {
            for param in service["params"]?.array ?? [] {
                guard param["key"]?.string == "logged_in",
                      let value = param["value"]?.string else {
                    continue
                }
                if value == "0" {
                    sawZero = true
                } else if value == "1" {
                    sawOne = true
                }
            }
        }
        return sawZero && !sawOne
    }

    private static func firstRegexCapture(_ pattern: String, in text: String, fullMatch: Bool = false) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range) else { return nil }
        let groupIndex = fullMatch ? 0 : 1
        guard match.numberOfRanges > groupIndex,
              let swiftRange = Range(match.range(at: groupIndex), in: text) else {
            return nil
        }
        return String(text[swiftRange])
    }
}
