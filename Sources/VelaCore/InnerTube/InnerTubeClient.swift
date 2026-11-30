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
    private let session: URLSession
    private var credentials: AuthCredentials
    private var credentialGeneration: UInt64 = 0
    private var clientVersion: String
    private var visitorData: String?
    private var cachedTopbarPremium: Bool?
    private var cachedTopbarAvatarURL: URL?
    private let languageCode: String
    private let regionCode: String

    private static let baseEndpoint = URL(string: "https://www.youtube.com/youtubei/v1/")!
    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.0 Safari/605.1.15"

    public init(
        credentials: AuthCredentials = AuthCredentials(cookieHeader: ""),
        session: URLSession? = nil
    ) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.httpMaximumConnectionsPerHost = 6
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 30
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.httpShouldSetCookies = false
            self.session = URLSession(configuration: config)
        }

        self.credentials = credentials
        self.clientVersion = "2.20261101.00.00"
        self.visitorData = credentials.visitorData

        let preferredLang = Locale.preferredLanguages.first ?? "ru"
        self.languageCode = preferredLang.hasPrefix("ru") ? "ru" : "en"
        self.regionCode = Locale.current.region?.identifier ?? "US"
    }

    public func updateCredentials(_ newCredentials: AuthCredentials) {
        let accountChanged = (self.credentials != newCredentials)
        self.credentials = newCredentials
        if let vData = newCredentials.visitorData, !vData.isEmpty {
            self.visitorData = vData
        } else {
            self.visitorData = nil
        }
        if accountChanged || !newCredentials.isAuthenticated {
            credentialGeneration &+= 1
            self.cachedTopbarPremium = nil
            self.cachedTopbarAvatarURL = nil
        }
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
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let rawText = String(data: data, encoding: .utf8) else {
                return
            }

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
        var payload: [String: Any] = ["context": makeContext()]
        if let continuation {
            payload["continuation"] = continuation
        } else {
            payload["browseId"] = "FEwhat_to_watch"
        }
        let data = try await post(path: "browse", body: payload)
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
        var payload: [String: Any] = ["context": makeContext()]
        if let continuation {
            payload["continuation"] = continuation
        } else {
            payload["browseId"] = "FEsubscriptions"
        }
        let data = try await post(path: "browse", body: payload)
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

        let guideBody = try serializeBody()
        let channelsBody = try serializeBody(["browseId": "FEchannels"])
        async let guideTask = try? post(path: "guide", bodyData: guideBody)
        async let channelsTask = try? post(path: "browse", bodyData: channelsBody)

        let (guideData, channelsData) = await (guideTask, channelsTask)
        if guideData == nil && channelsData == nil {
            throw InnerTubeError.invalidResponse
        }
        return InnerTubeParsers.parseSubscribedChannels(guideData: guideData, channelsBrowseData: channelsData)
    }

    public func fetchChannelVideos(channelId: String, continuation: String? = nil) async throws -> FeedPage {
        var payload: [String: Any] = ["context": makeContext()]
        if let continuation {
            payload["continuation"] = continuation
        } else {
            payload["browseId"] = channelId
            payload["params"] = "EgZ2aWRlb3PyBgQKAjoA" // Videos tab only (excludes Shorts & Community tabs)
        }
        let data = try await post(path: "browse", body: payload)
        return try InnerTubeParsers.parseFeed(data: data, allowShelfSections: true)
    }

    public func fetchHistory(continuation: String? = nil) async throws -> FeedPage {
        try requireAuth()
        var payload: [String: Any] = ["context": makeContext()]
        if let continuation {
            payload["continuation"] = continuation
        } else {
            payload["browseId"] = "FEhistory"
        }
        let data = try await post(path: "browse", body: payload)
        return try InnerTubeParsers.parseFeed(data: data, allowShelfSections: true)
    }

    public func fetchPlaylist(playlistId: String, continuation: String? = nil) async throws -> FeedPage {
        if playlistId == "WL" || playlistId == "LL" {
            try requireAuth()
        }
        var payload: [String: Any] = ["context": makeContext()]
        if let continuation {
            payload["continuation"] = continuation
        } else {
            payload["browseId"] = playlistId.hasPrefix("VL") ? playlistId : "VL\(playlistId)"
        }
        let data = try await post(path: "browse", body: payload)
        return try InnerTubeParsers.parseFeed(data: data, allowShelfSections: true)
    }

    public func fetchUserPlaylists() async throws -> [PlaylistSummary] {
        try requireAuth()

        let browseBody = try serializeBody(["browseId": "FEplaylist_aggregation"])
        let guideBody = try serializeBody()
        async let browseResult = postResult(path: "browse", bodyData: browseBody)
        async let guideResult = postResult(path: "guide", bodyData: guideBody)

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
        let data = try await post(path: "browse", body: [
            "context": makeContext(),
            "browseId": browseId
        ])
        return try InnerTubeParsers.parsePlaylistLatestThumbnail(data: data)
    }

    public func fetchAccountInfo() async throws -> AccountInfo {
        try requireAuth()
        let generation = credentialGeneration
        let menuBody = try serializeBody()
        async let menuResult = postResult(path: "account/account_menu", bodyData: menuBody)

        var topbarData: Data?
        var topbarError: Error?
        if cachedTopbarPremium == nil || cachedTopbarAvatarURL == nil {
            let homeBody = try serializeBody(["browseId": "FEwhat_to_watch"])
            switch await postResult(path: "browse", bodyData: homeBody) {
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
        var payload: [String: Any] = ["context": makeContext()]
        if let continuation {
            payload["continuation"] = continuation
        } else {
            payload["query"] = query
            payload["params"] = "EgIQAQ==" // Filter: Videos only
        }
        let data = try await post(path: "search", body: payload)
        return try InnerTubeParsers.parseFeed(data: data, allowShelfSections: true)
    }

    // MARK: - Watch Page & Comments

    public func fetchWatchDetails(videoId: String) async throws -> WatchDetails {
        let payload: [String: Any] = [
            "context": makeContext(),
            "videoId": videoId
        ]
        let data = try await post(path: "next", body: payload)
        return try InnerTubeParsers.parseWatchDetails(videoId: videoId, data: data)
    }

    public func fetchComments(continuation: String) async throws -> CommentsPage {
        let payload: [String: Any] = [
            "context": makeContext(),
            "continuation": continuation
        ]
        let data = try await post(path: "next", body: payload)
        return try InnerTubeParsers.parseComments(data: data)
    }

    // MARK: - Account Actions

    public func setLikeStatus(videoId: String, liked: Bool) async throws {
        try requireAuth()
        let path = liked ? "like/like" : "like/removelike"
        let payload: [String: Any] = [
            "context": makeContext(),
            "target": ["videoId": videoId]
        ]
        let data = try await post(path: path, body: payload)
        guard !data.isEmpty, (try? JSONNode.parse(data: data))?.keys != nil else {
            throw InnerTubeError.invalidResponse
        }
    }

    public func editWatchLater(videoId: String, add: Bool) async throws {
        try requireAuth()
        let action: [String: Any] = add
            ? ["action": "ACTION_ADD_VIDEO", "addedVideoId": videoId]
            : ["action": "ACTION_REMOVE_VIDEO_BY_VIDEO_ID", "removedVideoId": videoId]
        let payload: [String: Any] = [
            "context": makeContext(),
            "playlistId": "WL",
            "actions": [action]
        ]
        let data = try await post(path: "browse/edit_playlist", body: payload)
        guard !data.isEmpty,
              let root = try? JSONNode.parse(data: data),
              root["status"]?.string == "STATUS_SUCCEEDED" else {
            throw InnerTubeError.invalidResponse
        }
    }

    public func setSubscription(channelId: String, subscribe: Bool) async throws {
        try requireAuth()
        let path = subscribe ? "subscription/subscribe" : "subscription/unsubscribe"
        let payload: [String: Any] = [
            "context": makeContext(),
            "channelIds": [channelId]
        ]
        let data = try await post(path: path, body: payload)
        guard !data.isEmpty, (try? JSONNode.parse(data: data))?.keys != nil else {
            throw InnerTubeError.invalidResponse
        }
    }

    // MARK: - Request Mechanics

    private func requireAuth() throws {
        guard credentials.isAuthenticated else {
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

    private func serializeBody(_ extra: [String: Any] = [:]) throws -> Data {
        var payload = extra
        payload["context"] = makeContext()
        return try JSONSerialization.data(withJSONObject: payload, options: [])
    }

    private func postResult(path: String, bodyData: Data) async -> Result<Data, Error> {
        do {
            return .success(try await post(path: path, bodyData: bodyData))
        } catch {
            return .failure(error)
        }
    }

    private func post(path: String, body: [String: Any]) async throws -> Data {
        let bodyData = try JSONSerialization.data(withJSONObject: body, options: [])
        return try await post(path: path, bodyData: bodyData)
    }

    private func post(path: String, bodyData: Data) async throws -> Data {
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
            throw InnerTubeError.networkError(error.localizedDescription)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw InnerTubeError.invalidResponse
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            throw InnerTubeError.httpError(httpResponse.statusCode)
        }
        return data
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
