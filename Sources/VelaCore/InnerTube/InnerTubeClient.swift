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

    private var session: URLSession
    private let ownsSession: Bool
    private var credentials: AuthCredentials
    private var sessionNamespace: String?
    private var credentialGeneration: UInt64 = 0
    private var clientVersion: String
    private var visitorData: String?
    private var cachedTopbarPremium: Bool?
    private var cachedTopbarAvatarURL: URL?
    private var sessionRecoveryHandler: SessionRecoveryHandler?
    private var onSessionExpired: SessionExpiredHandler?
    private var lastContextBootstrapAt: Date?
    private var inFlightRecovery: (id: UUID, task: Task<Bool, Never>)?
    private struct WatchLaterMutationKey: Hashable {
        let namespace: String?
        let videoId: String
    }
    private var watchLaterMutationTails: [WatchLaterMutationKey: (id: UUID, task: Task<Void, Error>)] = [:]
    private let languageCode: String
    private let regionCode: String

    private static let baseEndpoint = URL(string: "https://www.youtube.com/youtubei/v1/")!
    private static let userAgent = BrowserUserAgent.safariUserAgent()

    private static func makeDefaultSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 6
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }

    public init(
        credentials: AuthCredentials = AuthCredentials(cookieHeader: ""),
        session: URLSession? = nil,
        sessionRecoveryHandler: SessionRecoveryHandler? = nil,
        onSessionExpired: SessionExpiredHandler? = nil
    ) {
        if let session {
            self.session = session
            self.ownsSession = false
        } else {
            self.session = Self.makeDefaultSession()
            self.ownsSession = true
        }

        self.credentials = credentials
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
        self.credentials = newCredentials
        if let vData = newCredentials.visitorData, !vData.isEmpty {
            self.visitorData = vData
        } else if accountChanged || !newCredentials.isAuthenticated {
            self.visitorData = nil
        }
        if accountChanged || !newCredentials.isAuthenticated {
            self.sessionNamespace = newCredentials.isAuthenticated ? targetNamespace : nil
            credentialGeneration &+= 1
            self.cachedTopbarPremium = nil
            self.cachedTopbarAvatarURL = nil
            self.lastContextBootstrapAt = nil
            self.inFlightRecovery?.task.cancel()
            self.inFlightRecovery = nil
        }
    }

    public func resetNetworkSession() async {
        performSessionReset()
    }

    private func performSessionReset() {
        guard ownsSession else { return }
        let oldSession = session
        session = Self.makeDefaultSession()
        oldSession.finishTasksAndInvalidate()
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
            let (data, response) = try await session.data(for: request)
            guard generation == credentialGeneration else { return }
            guard let http = response as? HTTPURLResponse else {
                return
            }

            applyResponseCookies(from: http, requestGeneration: generation)
            guard (200..<300).contains(http.statusCode),
                  let rawText = String(data: data, encoding: .utf8) else {
                return
            }

            self.lastContextBootstrapAt = Date()

            if let versionMatch = Self.firstRegexCapture(#""INNERTUBE_CLIENT_VERSION"\s*:\s*"([^"]+)""#, in: rawText)
                ?? Self.firstRegexCapture(#"2\.\d{8}\.\d{2}\.\d{2}"#, in: rawText, fullMatch: true) {
                self.clientVersion = versionMatch
            }
            if self.visitorData == nil,
               let visitorMatch = Self.firstRegexCapture(#""VISITOR_DATA"\s*:\s*"([^"]+)""#, in: rawText) {
                self.visitorData = visitorMatch
            }
        } catch {
            // Non-fatal: defaults remain active.
        }
    }

    // MARK: - Feeds

    public func fetchHome(continuation: String? = nil) async throws -> FeedPage {
        let generation = credentialGeneration
        var extra: [String: any Sendable] = [:]
        if let continuation {
            extra["continuation"] = continuation
        } else {
            extra["browseId"] = "FEwhat_to_watch"
        }
        let data = try await post(path: "browse", extraBody: extra)
        if generation == credentialGeneration {
            if let topbarPremium = InnerTubeParsers.parseIsPremiumFromTopbar(data: data) {
                cachedTopbarPremium = topbarPremium
            }
            if let topbarAvatar = InnerTubeParsers.parseTopbarAvatarURL(data: data) {
                cachedTopbarAvatarURL = topbarAvatar
            }
        }
        return try InnerTubeParsers.parseFeed(data: data, allowShelfSections: false)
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
        let data = try await post(path: "browse", extraBody: extra)
        if generation == credentialGeneration {
            if let topbarPremium = InnerTubeParsers.parseIsPremiumFromTopbar(data: data) {
                cachedTopbarPremium = topbarPremium
            }
            if let topbarAvatar = InnerTubeParsers.parseTopbarAvatarURL(data: data) {
                cachedTopbarAvatarURL = topbarAvatar
            }
        }
        return try InnerTubeParsers.parseFeed(data: data, allowShelfSections: true)
    }

    public func fetchSubscribedChannels() async throws -> [ChannelSummary] {
        try requireAuth()

        async let guideTask = try? post(path: "guide")
        async let channelsTask = try? post(path: "browse", extraBody: ["browseId": "FEchannels"])

        let (guideData, channelsData) = await (guideTask, channelsTask)
        if guideData == nil && channelsData == nil {
            throw InnerTubeError.invalidResponse
        }
        return InnerTubeParsers.parseSubscribedChannels(guideData: guideData, channelsBrowseData: channelsData)
    }

    public func fetchChannelVideos(channelId: String, continuation: String? = nil) async throws -> FeedPage {
        var extra: [String: any Sendable] = [:]
        if let continuation {
            extra["continuation"] = continuation
        } else {
            extra["browseId"] = channelId
            extra["params"] = "EgZ2aWRlb3PyBgQKAjoA" // Videos tab only (excludes Shorts & Community tabs)
        }
        let data = try await post(path: "browse", extraBody: extra)
        return try InnerTubeParsers.parseFeed(data: data, allowShelfSections: true)
    }

    public func fetchHistory(continuation: String? = nil) async throws -> FeedPage {
        try requireAuth()
        var extra: [String: any Sendable] = [:]
        if let continuation {
            extra["continuation"] = continuation
        } else {
            extra["browseId"] = "FEhistory"
        }
        let data = try await post(path: "browse", extraBody: extra)
        return try InnerTubeParsers.parseFeed(data: data, allowShelfSections: true)
    }

    public func fetchPlaylist(playlistId: String, continuation: String? = nil) async throws -> FeedPage {
        if playlistId == "WL" || playlistId == "LL" {
            try requireAuth()
        }
        var extra: [String: any Sendable] = [:]
        if let continuation {
            extra["continuation"] = continuation
        } else {
            extra["browseId"] = playlistId.hasPrefix("VL") ? playlistId : "VL\(playlistId)"
        }
        let data = try await post(path: "browse", extraBody: extra)
        return try InnerTubeParsers.parseFeed(data: data, allowShelfSections: true)
    }

    public func fetchUserPlaylists() async throws -> [PlaylistSummary] {
        try requireAuth()

        async let browseResult = postResult(path: "browse", extraBody: ["browseId": "FEplaylist_aggregation"])
        async let guideResult = postResult(path: "guide")

        let (browseRes, guideRes) = await (browseResult, guideResult)
        let browseData = try? browseRes.get()
        let guideData = try? guideRes.get()

        if browseData == nil && guideData == nil {
            if case .failure(let error) = browseRes {
                throw error
            }
            if case .failure(let error) = guideRes {
                throw error
            }
            throw InnerTubeError.invalidResponse
        }

        return InnerTubeParsers.parseUserPlaylists(browseData: browseData, guideData: guideData)
    }

    public func fetchPlaylistLatestThumbnail(playlistId: String) async throws -> URL? {
        let browseId = playlistId.hasPrefix("VL") ? playlistId : "VL\(playlistId)"
        let data = try await post(path: "browse", extraBody: ["browseId": browseId])
        return try InnerTubeParsers.parsePlaylistLatestThumbnail(data: data)
    }

    public func fetchAccountInfo() async throws -> AccountInfo {
        try requireAuth()
        let generation = credentialGeneration
        async let menuResult = postResult(path: "account/account_menu")

        var topbarData: Data?
        var topbarError: Error?
        if cachedTopbarPremium == nil || cachedTopbarAvatarURL == nil {
            switch await postResult(path: "browse", extraBody: ["browseId": "FEwhat_to_watch"]) {
            case .success(let data):
                topbarData = data
                if generation == credentialGeneration {
                    if let topbarPremium = InnerTubeParsers.parseIsPremiumFromTopbar(data: data) {
                        cachedTopbarPremium = topbarPremium
                    }
                    if let topbarAvatar = InnerTubeParsers.parseTopbarAvatarURL(data: data) {
                        cachedTopbarAvatarURL = topbarAvatar
                    }
                }
            case .failure(let error):
                topbarError = error
            }
        }

        let menuRes = await menuResult
        let menuData = try? menuRes.get()
        let fallbackAvatar = (generation == credentialGeneration) ? cachedTopbarAvatarURL : nil
        let fallbackPremium = (generation == credentialGeneration) && (cachedTopbarPremium == true)

        if menuData == nil && topbarData == nil && fallbackPremium == false && fallbackAvatar == nil {
            if case .failure(let error) = menuRes {
                throw error
            }
            if let topbarError {
                throw topbarError
            }
            throw InnerTubeError.invalidResponse
        }

        let parsed = InnerTubeParsers.parseAccountInfo(accountMenuData: menuData, topbarData: topbarData)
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
        let data = try await post(path: "search", extraBody: extra)
        return try InnerTubeParsers.parseFeed(data: data, allowShelfSections: true)
    }

    // MARK: - Watch Page & Comments

    public func fetchWatchDetails(videoId: String) async throws -> WatchDetails {
        let data = try await post(path: "next", extraBody: ["videoId": videoId])
        return try InnerTubeParsers.parseWatchDetails(videoId: videoId, data: data)
    }

    public func fetchComments(continuation: String) async throws -> CommentsPage {
        let data = try await post(path: "next", extraBody: ["continuation": continuation])
        return try InnerTubeParsers.parseComments(data: data)
    }

    // MARK: - Account Actions

    public func setLikeStatus(videoId: String, liked: Bool) async throws {
        try await setLikeStatus(videoId: videoId, liked: liked, expectedSessionNamespace: nil)
    }

    public func setLikeStatus(videoId: String, liked: Bool, expectedSessionNamespace: String?) async throws {
        try requireAuth(expectedSessionNamespace: expectedSessionNamespace)
        let path = liked ? "like/like" : "like/removelike"
        let data = try await post(
            path: path,
            extraBody: ["target": ["videoId": videoId]],
            allowTransportRetry: false,
            allowLoggedOutRetry: false,
            expectedSessionNamespace: expectedSessionNamespace
        )
        if Self.responseIndicatesLoggedOut(data: data) {
            throw InnerTubeError.notAuthenticated
        }
        guard !data.isEmpty,
              let root = try? JSONNode.parse(data: data),
              root.keys != nil,
              root["error"] == nil,
              !InnerTubeParsers.containsErrorAlert(root) else {
            throw InnerTubeError.invalidResponse
        }
    }

    public func editWatchLater(videoId: String, add: Bool) async throws {
        try await editWatchLater(videoId: videoId, add: add, expectedSessionNamespace: nil)
    }

    public func editWatchLater(videoId: String, add: Bool, expectedSessionNamespace: String?) async throws {
        try Task.checkCancellation()
        try requireAuth(expectedSessionNamespace: expectedSessionNamespace)
        let anchorNamespace = sessionNamespace
        let generation = credentialGeneration
        let key = WatchLaterMutationKey(namespace: anchorNamespace, videoId: videoId)
        let previous = watchLaterMutationTails[key]?.task
        let id = UUID()
        // Keep the actual requests for one video in intent order, not just their UI acknowledgements.
        // Different videos/accounts retain their independent request lanes.
        let task = Task<Void, Error> { [weak self] in
            if let previous { _ = try? await previous.value }
            try Task.checkCancellation()
            guard let self else { throw CancellationError() }
            try await self.performQueuedWatchLaterEdit(
                videoId: videoId, add: add, generation: generation, expectedSessionNamespace: anchorNamespace
            )
        }
        watchLaterMutationTails[key] = (id, task)
        defer {
            if watchLaterMutationTails[key]?.id == id {
                watchLaterMutationTails.removeValue(forKey: key)
            }
        }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func performQueuedWatchLaterEdit(
        videoId: String,
        add: Bool,
        generation: UInt64,
        expectedSessionNamespace: String?
    ) async throws {
        guard credentialGeneration == generation, sessionNamespace == expectedSessionNamespace else {
            throw InnerTubeError.notAuthenticated
        }
        try requireAuth(expectedSessionNamespace: expectedSessionNamespace)
        let action: [String: String] = add
            ? ["action": "ACTION_ADD_VIDEO", "addedVideoId": videoId]
            : ["action": "ACTION_REMOVE_VIDEO_BY_VIDEO_ID", "removedVideoId": videoId]
        let data = try await post(
            path: "browse/edit_playlist",
            extraBody: [
                "playlistId": "WL",
                "actions": [action]
            ],
            allowTransportRetry: false,
            allowLoggedOutRetry: false,
            expectedSessionNamespace: expectedSessionNamespace
        )
        guard !data.isEmpty,
              let root = try? JSONNode.parse(data: data),
              root["error"] == nil,
              !InnerTubeParsers.containsErrorAlert(root),
              root["status"]?.string == "STATUS_SUCCEEDED" else {
            if Self.responseIndicatesLoggedOut(data: data) {
                throw InnerTubeError.notAuthenticated
            }
            throw InnerTubeError.invalidResponse
        }
    }

    public func setSubscription(channelId: String, subscribe: Bool) async throws {
        try await setSubscription(channelId: channelId, subscribe: subscribe, expectedSessionNamespace: nil)
    }

    public func setSubscription(channelId: String, subscribe: Bool, expectedSessionNamespace: String?) async throws {
        try requireAuth(expectedSessionNamespace: expectedSessionNamespace)
        let path = subscribe ? "subscription/subscribe" : "subscription/unsubscribe"
        let data = try await post(
            path: path,
            extraBody: ["channelIds": [channelId]],
            allowTransportRetry: false,
            allowLoggedOutRetry: false,
            expectedSessionNamespace: expectedSessionNamespace
        )
        if Self.responseIndicatesLoggedOut(data: data) {
            throw InnerTubeError.notAuthenticated
        }
        guard !data.isEmpty,
              let root = try? JSONNode.parse(data: data),
              root.keys != nil,
              root["error"] == nil,
              !InnerTubeParsers.containsErrorAlert(root) else {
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
    ) async -> Result<Data, Error> {
        do {
            return .success(
                try await post(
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

    private func post(
        path: String,
        extraBody: [String: any Sendable] = [:],
        allowTransportRetry: Bool = true,
        allowLoggedOutRetry: Bool = true,
        expectedSessionNamespace: String? = nil
    ) async throws -> Data {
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
                (data, response) = try await session.data(for: request)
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
                    performSessionReset()
                    continue
                }
                throw InnerTubeError.networkError(error.localizedDescription)
            }

            guard let httpResponse = response as? HTTPURLResponse else {
                throw InnerTubeError.invalidResponse
            }

            applyResponseCookies(from: httpResponse, requestGeneration: initialGeneration)

            if (200..<300).contains(httpResponse.statusCode) {
                if allowLoggedOutRetry && initialWasAuthenticated && Self.responseIndicatesLoggedOut(data: data) {
                    if attempt == 0, await recoverSession(forGeneration: initialGeneration) {
                        continue
                    }
                    throw InnerTubeError.notAuthenticated
                }
                return data
            }

            if (httpResponse.statusCode == 401 || httpResponse.statusCode == 403)
                && initialWasAuthenticated
                && attempt == 0,
               await recoverSession(forGeneration: initialGeneration) {
                continue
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
        self.credentials = updated
        if self.sessionNamespace == nil, updated.isAuthenticated {
            self.sessionNamespace = updated.cacheNamespace
        }
        if becameUnauthenticated {
            self.sessionNamespace = nil
            credentialGeneration &+= 1
            self.cachedTopbarPremium = nil
            self.cachedTopbarAvatarURL = nil
            self.lastContextBootstrapAt = nil
            self.inFlightRecovery?.task.cancel()
            self.inFlightRecovery = nil
            if let handler = onSessionExpired {
                Task { await handler(expiredNamespace) }
            }
        }
    }

    private func recoverSession(forGeneration generation: UInt64) async -> Bool {
        guard generation == credentialGeneration, credentials.isAuthenticated else {
            return false
        }
        if let existing = inFlightRecovery {
            let result = await existing.task.value
            return result && generation == credentialGeneration
        }

        let handler = sessionRecoveryHandler
        let hadHandler = (handler != nil)
        let expectedSessionNamespace = sessionNamespace
        let expectedCredentialNamespace = credentials.cacheNamespace
        let recoveryID = UUID()

        let task = Task<Bool, Never> { [weak self] in
            guard let self else { return false }
            let refreshed = await handler?()
            guard !Task.isCancelled else { return false }
            let applied = await self.applyRecoveredCredentials(
                refreshed,
                hadHandler: hadHandler,
                expectedSessionNamespace: expectedSessionNamespace,
                expectedCredentialNamespace: expectedCredentialNamespace,
                generation: generation
            )
            guard applied, !Task.isCancelled else { return false }
            await self.finishSessionRecoveryReset(generation: generation)
            return await self.isRecoveryStillValid(expectedSessionNamespace: expectedSessionNamespace, generation: generation)
        }

        inFlightRecovery = (recoveryID, task)
        let result = await task.value
        if inFlightRecovery?.id == recoveryID {
            inFlightRecovery = nil
        }
        return result && generation == credentialGeneration
    }

    private func applyRecoveredCredentials(
        _ refreshed: AuthCredentials?,
        hadHandler: Bool,
        expectedSessionNamespace: String?,
        expectedCredentialNamespace: String?,
        generation: UInt64
    ) -> Bool {
        guard generation == credentialGeneration,
              credentials.isAuthenticated,
              sessionNamespace == expectedSessionNamespace else {
            return false
        }
        if let refreshed {
            let matchesExpectedAccount = refreshed.cacheNamespace == expectedSessionNamespace
                || (expectedCredentialNamespace != nil && refreshed.cacheNamespace == expectedCredentialNamespace)
            guard refreshed.isAuthenticated, matchesExpectedAccount else {
                return false
            }
            self.credentials = refreshed
            if let vData = refreshed.visitorData, !vData.isEmpty {
                self.visitorData = vData
            }
            return true
        }
        return !hadHandler
    }

    private func finishSessionRecoveryReset(generation: UInt64) async {
        guard generation == credentialGeneration else { return }
        performSessionReset()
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
             .notConnectedToInternet,
             .secureConnectionFailed,
             .cannotLoadFromNetwork:
            return true
        default:
            return false
        }
    }

    internal static func responseIndicatesLoggedOut(data: Data) -> Bool {
        guard data.range(of: Data("logged_in".utf8)) != nil,
              let root = try? JSONNode.parse(data: data),
              let services = root["responseContext"]?["serviceTrackingParams"]?.array else {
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
