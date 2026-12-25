import Foundation
import Testing
@testable import VelaCore

private final class StubInnerTubeURLProtocol: URLProtocol {
    typealias ResultHandler = @Sendable (URLRequest) -> Result<(statusCode: Int, headers: [String: String], data: Data), Error>
    typealias ResponseHandler = @Sendable (URLRequest) -> Result<(url: URL?, statusCode: Int, headers: [String: String], data: Data), Error>
    typealias AsyncResultHandler = @Sendable (URLRequest, DeliveryBox) -> Void

    final class DeliveryBox: @unchecked Sendable {
        let proto: StubInnerTubeURLProtocol
        let url: URL
        private let lock = NSLock()
        private var cancelled = false

        init(proto: StubInnerTubeURLProtocol, url: URL) {
            self.proto = proto
            self.url = url
        }

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }

        func deliver(statusCode: Int, data: Data, responseURL: URL? = nil, headers: [String: String] = [:]) {
            lock.lock()
            let isCancelled = cancelled
            lock.unlock()
            guard !isCancelled, let client = proto.client else { return }
            var mergedHeaders = headers
            if mergedHeaders["Content-Type"] == nil {
                mergedHeaders["Content-Type"] = "application/json"
            }
            let response = HTTPURLResponse(
                url: responseURL ?? url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: mergedHeaders
            )!
            client.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(proto, didLoad: data)
            client.urlProtocolDidFinishLoading(proto)
        }

        func fail(with error: Error) {
            lock.lock()
            let isCancelled = cancelled
            lock.unlock()
            guard !isCancelled, let client = proto.client else { return }
            client.urlProtocol(proto, didFailWithError: error)
        }
    }

    final class Registry: @unchecked Sendable {
        static let shared = Registry()
        private let lock = NSLock()
        private var handler: ((URLRequest) -> (statusCode: Int, data: Data))?
        private var asyncHandler: (@Sendable (URLRequest, @escaping @Sendable (Int, Data) -> Void) -> Void)?
        private var asyncResultHandler: AsyncResultHandler?
        private var resultHandler: ResultHandler?
        private var responseHandler: ResponseHandler?
        private var recordedRequests: [URLRequest] = []

        func configure(_ handler: @escaping (URLRequest) -> (statusCode: Int, data: Data)) {
            lock.withLock {
                self.handler = handler
                self.asyncHandler = nil
                self.asyncResultHandler = nil
                self.resultHandler = nil
                self.responseHandler = nil
                self.recordedRequests = []
            }
        }

        func configureResult(_ handler: @escaping ResultHandler) {
            lock.withLock {
                self.handler = nil
                self.asyncHandler = nil
                self.asyncResultHandler = nil
                self.resultHandler = handler
                self.responseHandler = nil
                self.recordedRequests = []
            }
        }

        func configureResponse(_ handler: @escaping ResponseHandler) {
            lock.withLock {
                self.handler = nil
                self.asyncHandler = nil
                self.asyncResultHandler = nil
                self.resultHandler = nil
                self.responseHandler = handler
                self.recordedRequests = []
            }
        }

        func configureAsync(_ handler: @escaping @Sendable (URLRequest, @escaping @Sendable (Int, Data) -> Void) -> Void) {
            lock.withLock {
                self.handler = nil
                self.asyncHandler = handler
                self.asyncResultHandler = nil
                self.resultHandler = nil
                self.responseHandler = nil
                self.recordedRequests = []
            }
        }

        func configureAsyncBox(_ handler: @escaping AsyncResultHandler) {
            lock.withLock {
                self.handler = nil
                self.asyncHandler = nil
                self.asyncResultHandler = handler
                self.resultHandler = nil
                self.responseHandler = nil
                self.recordedRequests = []
            }
        }

        func clear() {
            lock.withLock {
                self.handler = nil
                self.asyncHandler = nil
                self.asyncResultHandler = nil
                self.resultHandler = nil
                self.responseHandler = nil
                self.recordedRequests = []
            }
        }

        func recordAndTakeHandler(_ request: URLRequest) -> (
            sync: ((URLRequest) -> (statusCode: Int, data: Data))?,
            async: (@Sendable (URLRequest, @escaping @Sendable (Int, Data) -> Void) -> Void)?,
            asyncResult: AsyncResultHandler?,
            result: ResultHandler?,
            response: ResponseHandler?
        ) {
            lock.withLock {
                recordedRequests.append(request)
                return (handler, asyncHandler, asyncResultHandler, resultHandler, responseHandler)
            }
        }

        func requests() -> [URLRequest] {
            lock.withLock {
                recordedRequests
            }
        }
    }

    private var activeDelivery: DeliveryBox?

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "www.youtube.com"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let handlers = Registry.shared.recordAndTakeHandler(request)
        if let responseHandler = handlers.response {
            switch responseHandler(request) {
            case .success(let result):
                var fields = result.headers
                if fields["Content-Type"] == nil {
                    fields["Content-Type"] = "application/json"
                }
                let response = HTTPURLResponse(
                    url: result.url ?? url,
                    statusCode: result.statusCode,
                    httpVersion: "HTTP/1.1",
                    headerFields: fields
                )!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: result.data)
                client?.urlProtocolDidFinishLoading(self)
            case .failure(let error):
                client?.urlProtocol(self, didFailWithError: error)
            }
            return
        }
        if let resultHandler = handlers.result {
            switch resultHandler(request) {
            case .success(let result):
                var fields = result.headers
                if fields["Content-Type"] == nil {
                    fields["Content-Type"] = "application/json"
                }
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: result.statusCode,
                    httpVersion: "HTTP/1.1",
                    headerFields: fields
                )!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: result.data)
                client?.urlProtocolDidFinishLoading(self)
            case .failure(let error):
                client?.urlProtocol(self, didFailWithError: error)
            }
            return
        }
        if let asyncResultHandler = handlers.asyncResult {
            let box = DeliveryBox(proto: self, url: url)
            activeDelivery = box
            let req = request
            DispatchQueue.global().async {
                asyncResultHandler(req, box)
            }
            return
        }
        if let asyncHandler = handlers.async {
            let box = DeliveryBox(proto: self, url: url)
            activeDelivery = box
            let req = request
            DispatchQueue.global().async {
                asyncHandler(req) { statusCode, data in
                    box.deliver(statusCode: statusCode, data: data)
                }
            }
            return
        }

        guard let result = handlers.sync?(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }

        let response = HTTPURLResponse(
            url: url,
            statusCode: result.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: result.data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        activeDelivery?.cancel()
        activeDelivery = nil
    }
}

@Suite("InnerTubeClient", .serialized)
struct InnerTubeClientTests {
    private static func makeStubSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubInnerTubeURLProtocol.self]
        return URLSession(configuration: config)
    }

    private static let authCredentials = AuthCredentials(
        cookieHeader: "SAPISID=secret",
        sapisid: "secret",
        visitorData: "visitor-1"
    )

    @Test("fetchUserPlaylists throws when both endpoints fail and returns playlists when one succeeds")
    func fetchUserPlaylistsErrorAndPartialSuccess() async throws {
        defer { StubInnerTubeURLProtocol.Registry.shared.clear() }

        StubInnerTubeURLProtocol.Registry.shared.configure { _ in
            (503, Data("{}".utf8))
        }

        let client = InnerTubeClient(credentials: Self.authCredentials, session: Self.makeStubSession())

        var thrownError: Error?
        do {
            _ = try await client.fetchUserPlaylists()
        } catch {
            thrownError = error
        }
        #expect(thrownError != nil)

        let guideJSON = """
        {
          "items": [
            {
              "guideSectionRenderer": {
                "items": [
                  {
                    "guideEntryRenderer": {
                      "formattedTitle": { "simpleText": "Saved Talks" },
                      "navigationEndpoint": {
                        "browseEndpoint": { "browseId": "VLPL_PARTIAL_OK" }
                      }
                    }
                  }
                ]
              }
            }
          ]
        }
        """

        StubInnerTubeURLProtocol.Registry.shared.configure { request in
            if request.url?.path.contains("guide") == true {
                return (200, Data(guideJSON.utf8))
            }
            return (500, Data("{}".utf8))
        }

        let partial = try await client.fetchUserPlaylists()
        #expect(partial.count == 1)
        #expect(partial.first?.id == "PL_PARTIAL_OK")
        #expect(partial.first?.title == "Saved Talks")
    }

    @Test("Cookie header honors domain, host-only, path boundary, secure, and expiry rules per URL")
    func scopedCookieHeadersPerRequestURL() async {
        defer { StubInnerTubeURLProtocol.Registry.shared.clear() }

        let now = Date()
        let cookies: [AuthCookie] = [
            AuthCookie(name: "SAPISID", value: "broad_sapi", domain: ".youtube.com", path: "/", isSecure: true, isHostOnly: false),
            AuthCookie(name: "INNER_ONLY", value: "v1_secret", domain: "www.youtube.com", path: "/youtubei", isSecure: true, isHostOnly: true),
            AuthCookie(name: "PREFIX_TRAP", value: "bad", domain: ".youtube.com", path: "/youtube", isSecure: true, isHostOnly: false),
            AuthCookie(name: "APEX_HOST_ONLY", value: "bad", domain: "youtube.com", path: "/", isSecure: true, isHostOnly: true),
            AuthCookie(name: "OTHER_SUB", value: "bad", domain: "music.youtube.com", path: "/", isSecure: true, isHostOnly: false),
            AuthCookie(name: "EXPIRED", value: "bad", domain: ".youtube.com", path: "/", isSecure: true, expiresDate: now.addingTimeInterval(-60), isHostOnly: false)
        ]

        let browseURL = URL(string: "https://www.youtube.com/youtubei/v1/browse")!
        let swURL = URL(string: "https://www.youtube.com/sw.js_data")!
        let httpBrowseURL = URL(string: "http://www.youtube.com/youtubei/v1/browse")!

        let credentials = AuthCredentials(
            cookieHeader: "SAPISID=broad_sapi",
            sapisid: "broad_sapi",
            cookies: cookies
        )

        #expect(credentials.cookieHeader(for: swURL, now: now) == "SAPISID=broad_sapi")
        #expect(credentials.cookieHeader(for: browseURL, now: now) == "INNER_ONLY=v1_secret; SAPISID=broad_sapi")
        #expect(credentials.cookieHeader(for: httpBrowseURL, now: now).isEmpty)

        StubInnerTubeURLProtocol.Registry.shared.configure { _ in
            (200, Data("{\"items\":[]}".utf8))
        }

        let client = InnerTubeClient(credentials: credentials, session: Self.makeStubSession())
        await client.bootstrapClientContext()
        _ = try? await client.fetchHome()

        let requests = StubInnerTubeURLProtocol.Registry.shared.requests()
        let swRequest = requests.first { $0.url?.path == "/sw.js_data" }
        let browseRequest = requests.first { $0.url?.path == "/youtubei/v1/browse" }

        #expect(swRequest?.value(forHTTPHeaderField: "Cookie") == "SAPISID=broad_sapi")
        #expect(browseRequest?.value(forHTTPHeaderField: "Cookie") == "INNER_ONLY=v1_secret; SAPISID=broad_sapi")
    }

    @Test("updateCredentials clears cached topbar Premium and avatar across account switches")
    func updateCredentialsClearsCachedTopbarMetadataOnAccountSwitch() async throws {
        defer { StubInnerTubeURLProtocol.Registry.shared.clear() }

        let accountATopbarJSON = """
        {
          "topbar": {
            "desktopTopbarRenderer": {
              "logo": {
                "topbarLogoRenderer": {
                  "iconImage": { "iconType": "YOUTUBE_PREMIUM_LOGO" }
                }
              },
              "topbarButtons": [
                {
                  "topbarMenuButtonRenderer": {
                    "avatar": {
                      "thumbnails": [{ "url": "https://yt3.ggpht.com/avatar_A.jpg", "width": 88, "height": 88 }]
                    }
                  }
                }
              ]
            }
          }
        }
        """

        let accountBTopbarJSON = """
        {
          "topbar": {
            "desktopTopbarRenderer": {
              "logo": {
                "topbarLogoRenderer": {
                  "iconImage": { "iconType": "YOUTUBE_LOGO" }
                }
              }
            }
          }
        }
        """

        let emptyMenuJSON = """
        {
          "actions": [
            {
              "openPopupAction": {
                "popup": {
                  "multiPageMenuRenderer": {
                    "header": {
                      "activeAccountHeaderRenderer": {
                        "accountName": { "simpleText": "User" }
                      }
                    }
                  }
                }
              }
            }
          ]
        }
        """

        let accountA = AuthCredentials(cookieHeader: "SAPISID=secretA", sapisid: "secretA")
        let accountB = AuthCredentials(cookieHeader: "SAPISID=secretB", sapisid: "secretB")

        let client = InnerTubeClient(credentials: accountA, session: Self.makeStubSession())
        StubInnerTubeURLProtocol.Registry.shared.configure { request in
            if request.url?.path.contains("account_menu") == true {
                return (200, Data(emptyMenuJSON.utf8))
            }
            return (200, Data(accountATopbarJSON.utf8))
        }

        let infoA = try await client.fetchAccountInfo()
        #expect(infoA.isPremium == true)
        #expect(infoA.avatarURL?.absoluteString == "https://yt3.ggpht.com/avatar_A.jpg")

        await client.updateCredentials(accountB)
        StubInnerTubeURLProtocol.Registry.shared.configure { request in
            if request.url?.path.contains("account_menu") == true {
                return (200, Data(emptyMenuJSON.utf8))
            }
            return (200, Data(accountBTopbarJSON.utf8))
        }

        let infoB = try await client.fetchAccountInfo()
        #expect(infoB.isPremium == false)
        #expect(infoB.avatarURL == nil)
    }

    @Test("Late fetchHome response from previous account cannot overwrite next account topbar metadata")
    func lateFetchHomeCannotOverwriteNextAccountTopbarMetadata() async throws {
        defer { StubInnerTubeURLProtocol.Registry.shared.clear() }

        let accountATopbarJSON = """
        {
          "contents": {
            "twoColumnBrowseResultsRenderer": {
              "tabs": [
                {
                  "tabRenderer": {
                    "content": {
                      "richGridRenderer": {
                        "contents": []
                      }
                    }
                  }
                }
              ]
            }
          },
          "topbar": {
            "desktopTopbarRenderer": {
              "logo": {
                "topbarLogoRenderer": {
                  "iconImage": { "iconType": "YOUTUBE_PREMIUM_LOGO" }
                }
              },
              "topbarButtons": [
                {
                  "topbarMenuButtonRenderer": {
                    "avatar": {
                      "thumbnails": [{ "url": "https://yt3.ggpht.com/avatar_A.jpg", "width": 88, "height": 88 }]
                    }
                  }
                }
              ]
            }
          }
        }
        """

        let accountBTopbarJSON = """
        {
          "topbar": {
            "desktopTopbarRenderer": {
              "logo": {
                "topbarLogoRenderer": {
                  "iconImage": { "iconType": "YOUTUBE_LOGO" }
                }
              },
              "topbarButtons": [
                {
                  "topbarMenuButtonRenderer": {
                    "avatar": {
                      "thumbnails": [{ "url": "https://yt3.ggpht.com/avatar_B.jpg", "width": 88, "height": 88 }]
                    }
                  }
                }
              ]
            }
          }
        }
        """

        let accountBMenuJSON = """
        {
          "actions": [
            {
              "openPopupAction": {
                "popup": {
                  "multiPageMenuRenderer": {
                    "header": {
                      "activeAccountHeaderRenderer": {
                        "accountName": { "simpleText": "User B" }
                      }
                    }
                  }
                }
              }
            }
          ]
        }
        """

        final class PendingHomeBox: @unchecked Sendable {
            private let lock = NSLock()
            private var respondA: (@Sendable (Int, Data) -> Void)?
            private var arrivedCont: CheckedContinuation<Void, Never>?
            private var didArrive = false

            func suspendFirstHome(_ respond: @escaping @Sendable (Int, Data) -> Void) {
                lock.lock()
                respondA = respond
                didArrive = true
                let cont = arrivedCont
                arrivedCont = nil
                lock.unlock()
                cont?.resume()
            }

            func waitUntilFirstHomeArrives() async {
                await withCheckedContinuation { cont in
                    lock.lock()
                    if didArrive {
                        lock.unlock()
                        cont.resume()
                    } else {
                        arrivedCont = cont
                        lock.unlock()
                    }
                }
            }

            func releaseFirstHome(data: Data) {
                lock.lock()
                let fn = respondA
                respondA = nil
                lock.unlock()
                fn?(200, data)
            }
        }

        let box = PendingHomeBox()
        StubInnerTubeURLProtocol.Registry.shared.configureAsync { request, respond in
            if request.url?.path.contains("account_menu") == true {
                respond(200, Data(accountBMenuJSON.utf8))
                return
            }
            if request.value(forHTTPHeaderField: "Cookie")?.contains("SAPISID=secretA") == true {
                box.suspendFirstHome(respond)
                return
            }
            respond(200, Data(accountBTopbarJSON.utf8))
        }

        let accountA = AuthCredentials(cookieHeader: "SAPISID=secretA", sapisid: "secretA")
        let accountB = AuthCredentials(cookieHeader: "SAPISID=secretB", sapisid: "secretB")
        let client = InnerTubeClient(credentials: accountA, session: Self.makeStubSession())

        let homeATask = Task {
            try await client.fetchHome()
        }
        await box.waitUntilFirstHomeArrives()

        // Switch credentials BEFORE Account A's fetchHome completes, then release Account A's Premium+avatar response.
        await client.updateCredentials(accountB)
        box.releaseFirstHome(data: Data(accountATopbarJSON.utf8))
        _ = try await homeATask.value

        let infoB = try await client.fetchAccountInfo()
        #expect(infoB.displayName == "User B")
        #expect(infoB.isPremium == false)
        #expect(infoB.avatarURL?.absoluteString == "https://yt3.ggpht.com/avatar_B.jpg")
    }

    @Test func subscriptionPageKeepsExplicitNegativesOutOfGuideResults() async throws {
        defer { StubInnerTubeURLProtocol.Registry.shared.clear() }
        let client = InnerTubeClient(credentials: AuthCredentials(cookieHeader: "SAPISID=test", sapisid: "test"),
                                     session: Self.makeStubSession())
        StubInnerTubeURLProtocol.Registry.shared.configure { request in
            if request.url?.path.hasSuffix("/guide") == true {
                return (200, Data(#"""
                {"guideSubscriptionsSectionRenderer":{"items":[
                  {"guideEntryRenderer":{"formattedTitle":"Old","navigationEndpoint":{"browseEndpoint":{"browseId":"UC1"}}}},
                  {"guideEntryRenderer":{"formattedTitle":"Keep","navigationEndpoint":{"browseEndpoint":{"browseId":"UC2"}}}}
                ]}}
                """#.utf8))
            }
            return (200, Data(#"""
            {"contents":{"sectionListRenderer":{"contents":[
              {"channelRenderer":{"channelId":"UC1","subscribeButton":{
                "subscribeButtonViewModel":{"channelId":"UC1","subscribed":false}}}},
              {"channelRenderer":{"channelId":"UC2","subscribeButton":{
                "subscribeButtonRenderer":{"channelId":"UC3","subscribed":false}}}}
            ]}}}
            """#.utf8))
        }
        let page = try await client.fetchSubscriptionPage()
        #expect(page.unsubscribedIDs == ["UC1"])
        #expect(page.channels.map(\.id) == ["UC2"])
    }

    @Test(arguments: ["LL", "WL"])
    func membershipUsesOnlyTheRequestedPlaylistAndItsCursor(id: String) async throws {
        defer { StubInnerTubeURLProtocol.Registry.shared.clear() }
        let client = InnerTubeClient(credentials: AuthCredentials(cookieHeader: "SAPISID=test", sapisid: "test"),
                                     session: Self.makeStubSession())
        let page = Data(#"""
        {"contents":{"sectionListRenderer":{"contents":[
          {"playlistVideoListRenderer":{"playlistId":"\#(id)","contents":[
            {"playlistVideoRenderer":{"videoId":"A","title":"Alpha"}},
            {"continuationItemRenderer":{"continuationEndpoint":{"continuationCommand":{"token":"p2"}}}}
          ]}},
          {"shelfRenderer":{"items":[
            {"videoRenderer":{"videoId":"Z","title":"Suggested"}},
            {"continuationItemRenderer":{"continuationEndpoint":{"continuationCommand":{"token":"other"}}}}
          ]}}
        ]}}}
        """#.utf8)
        StubInnerTubeURLProtocol.Registry.shared.configure { _ in (200, page) }
        let first = try await client.fetchPlaylist(playlistId: id)
        #expect(first.items.map(\.id) == ["A"] && first.continuation == "p2")
        await #expect(throws: InnerTubeError.self) {
            try await client.fetchPlaylist(playlistId: id == "WL" ? "LL" : "WL")
        }
        for rows in ["null", #"{"playlistVideoRenderer":{"videoId":"B","title":"Beta"}},null"#] {
            let data = Data(#"""
            {"onResponseReceivedActions":[{"appendContinuationItemsAction":{"continuationItems":[\#(rows)]}}]}
            """#.utf8)
            StubInnerTubeURLProtocol.Registry.shared.configure { _ in (200, data) }
            await #expect(throws: InnerTubeError.self) {
                try await client.fetchPlaylist(playlistId: id, continuation: "p2")
            }
        }
        StubInnerTubeURLProtocol.Registry.shared.configure { _ in
            (200, Data(#"""
            {"onResponseReceivedActions":[{"appendContinuationItemsAction":{"continuationItems":[
              {"playlistVideoRenderer":{"videoId":"B","title":"Beta"}},
              {"shelfRenderer":{"items":[{"videoRenderer":{"videoId":"Z","title":"Suggested"}}]}}
            ]}}]}
            """#.utf8))
        }
        let next = try await client.fetchPlaylist(playlistId: id, continuation: "p2")
        #expect(next.items.map(\.id) == ["B"] && next.continuation == nil)
    }

    @Test("editWatchLater calls browse/edit_playlist with WL actions and validates response status")
    func editWatchLaterUsesBrowseEditPlaylistEndpoint() async throws {
        defer { StubInnerTubeURLProtocol.Registry.shared.clear() }

        let account = AuthCredentials(cookieHeader: "SAPISID=sapiWL", sapisid: "sapiWL")
        let client = InnerTubeClient(credentials: account, session: Self.makeStubSession())

        StubInnerTubeURLProtocol.Registry.shared.configure { request in
            #expect(request.url?.path == "/youtubei/v1/browse/edit_playlist")
            return (200, Data(#"{"status":"STATUS_SUCCEEDED"}"#.utf8))
        }

        try await client.editWatchLater(videoId: "vid-add-1", add: true)
        try await client.editWatchLater(videoId: "vid-rem-2", add: false)

        let requests = StubInnerTubeURLProtocol.Registry.shared.requests()
        #expect(requests.count == 2)

        func bodyJSON(from request: URLRequest) throws -> [String: Any] {
            let data: Data
            if let direct = request.httpBody {
                data = direct
            } else if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                var collected = Data()
                while stream.hasBytesAvailable {
                    let read = stream.read(&buffer, maxLength: buffer.count)
                    if read > 0 {
                        collected.append(buffer, count: read)
                    } else {
                        break
                    }
                }
                data = collected
            } else {
                Issue.record("Missing HTTP body")
                return [:]
            }
            return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        }

        let addBody = try bodyJSON(from: requests[0])
        #expect(addBody["playlistId"] as? String == "WL")
        let addActions = addBody["actions"] as? [[String: Any]]
        #expect(addActions?.first?["action"] as? String == "ACTION_ADD_VIDEO")
        #expect(addActions?.first?["addedVideoId"] as? String == "vid-add-1")

        let removeBody = try bodyJSON(from: requests[1])
        #expect(removeBody["playlistId"] as? String == "WL")
        let removeActions = removeBody["actions"] as? [[String: Any]]
        #expect(removeActions?.first?["action"] as? String == "ACTION_REMOVE_VIDEO_BY_VIDEO_ID")
        #expect(removeActions?.first?["removedVideoId"] as? String == "vid-rem-2")

        StubInnerTubeURLProtocol.Registry.shared.configure { _ in
            (200, Data(#"{"status":"STATUS_FAILED"}"#.utf8))
        }
        await #expect(throws: InnerTubeError.self) {
            try await client.editWatchLater(videoId: "vid-fail", add: true)
        }

        // HTTP 200 with HTML, empty payload, or JSON lacking STATUS_SUCCEEDED must fail instead of returning success.
        for badPayload in [
            Data("<html><body>Sign in</body></html>".utf8),
            Data(),
            Data("{}".utf8)
        ] {
            StubInnerTubeURLProtocol.Registry.shared.configure { _ in
                (200, badPayload)
            }
            await #expect(throws: InnerTubeError.self) {
                try await client.editWatchLater(videoId: "vid-html", add: true)
            }
        }
    }

    private final class SendableBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value

        init(_ value: Value) {
            self.value = value
        }

        func withLock<R>(_ body: (inout Value) -> R) -> R {
            lock.withLock {
                body(&value)
            }
        }
    }

    @Test("InnerTube response Set-Cookie headers merge into credentials and reject cross-domain cookies")
    func responseSetCookieMergingAndCrossDomainRejection() async throws {
        defer { StubInnerTubeURLProtocol.Registry.shared.clear() }

        let now = Date()
        let initialCookies = [
            AuthCookie(name: "SAPISID", value: "sapi_stable", domain: ".youtube.com", path: "/", isSecure: true),
            AuthCookie(name: "__Secure-1PSIDTS", value: "old_ts", domain: ".youtube.com", path: "/", isSecure: true)
        ]
        let initialCreds = AuthCredentials(
            cookieHeader: "__Secure-1PSIDTS=old_ts; SAPISID=sapi_stable",
            sapisid: "sapi_stable",
            cookies: initialCookies
        )

        // Direct mergingResponseCookies rejects foreign domain cookies while keeping SAPISID.
        let evilCookie = try #require(HTTPCookie(properties: [
            .domain: ".evil.com",
            .path: "/",
            .name: "__Secure-1PSIDTS",
            .value: "hijacked",
            .secure: "TRUE"
        ]))
        let mergedAfterEvil = initialCreds.mergingResponseCookies(
            [evilCookie],
            for: URL(string: "https://www.youtube.com/youtubei/v1/browse")!,
            now: now
        )
        #expect(mergedAfterEvil.sapisid == "sapi_stable")
        #expect(!mergedAfterEvil.cookieHeader.contains("hijacked"))

        let browseCallCount = SendableBox(0)
        StubInnerTubeURLProtocol.Registry.shared.configureResult { request in
            if request.url?.path == "/youtubei/v1/browse" {
                let callNumber = browseCallCount.withLock { count -> Int in
                    count += 1
                    return count
                }
                if callNumber == 1 {
                    return .success((
                        statusCode: 200,
                        headers: ["Set-Cookie": "__Secure-1PSIDTS=rotated_ts; Domain=.youtube.com; Path=/; Secure"],
                        data: Data("{\"items\":[]}".utf8)
                    ))
                }
                return .success((statusCode: 200, headers: [:], data: Data("{\"items\":[]}".utf8)))
            }
            return .success((statusCode: 200, headers: [:], data: Data("{}".utf8)))
        }

        let client = InnerTubeClient(credentials: initialCreds, session: Self.makeStubSession())
        _ = try await client.fetchHome()
        _ = try await client.fetchHome()

        let requests = StubInnerTubeURLProtocol.Registry.shared.requests()
        #expect(requests.count == 2)
        #expect(requests[0].value(forHTTPHeaderField: "Cookie")?.contains("__Secure-1PSIDTS=old_ts") == true)
        #expect(requests[1].value(forHTTPHeaderField: "Cookie")?.contains("__Secure-1PSIDTS=rotated_ts") == true)
        #expect(requests[1].value(forHTTPHeaderField: "Cookie")?.contains("SAPISID=sapi_stable") == true)
    }

    @Test("HTTP 401 and silent logged_in=0 trigger coalesced recovery retry while double logged_in=0 throws notAuthenticated")
    func authRecoveryOn401AndLoggedOutResponse() async throws {
        defer { StubInnerTubeURLProtocol.Registry.shared.clear() }

        let initialCreds = AuthCredentials(cookieHeader: "SAPISID=sapi1; SIDCC=stale_cc", sapisid: "sapi1")
        let refreshedCreds = AuthCredentials(cookieHeader: "SAPISID=sapi1; SIDCC=fresh_cc", sapisid: "sapi1")
        let recoveryCalls = SendableBox(0)

        let loggedOutPayload = """
        {
          "responseContext": {
            "serviceTrackingParams": [
              { "service": "GFEEDBACK", "params": [{ "key": "logged_in", "value": "0" }] }
            ]
          }
        }
        """

        StubInnerTubeURLProtocol.Registry.shared.configure { request in
            if request.url?.path == "/sw.js_data" {
                return (200, Data(#"{"INNERTUBE_CLIENT_VERSION":"2.20261201.00.00"}"#.utf8))
            }
            let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
            if cookie.contains("SIDCC=stale_cc") {
                return (200, Data(loggedOutPayload.utf8))
            }
            return (200, Data("{\"items\":[]}".utf8))
        }

        let client = InnerTubeClient(
            credentials: initialCreds,
            session: Self.makeStubSession(),
            sessionRecoveryHandler: {
                recoveryCalls.withLock { $0 += 1 }
                return refreshedCreds
            }
        )

        async let first: FeedPage = client.fetchHome()
        async let second: FeedPage = client.fetchSubscriptionsFeed()
        _ = try await (first, second)

        #expect(recoveryCalls.withLock { $0 } == 1)
        let browseAfterRecovery = StubInnerTubeURLProtocol.Registry.shared.requests()
            .filter { $0.url?.path == "/youtubei/v1/browse" }
            .compactMap { $0.value(forHTTPHeaderField: "Cookie") }
        #expect(browseAfterRecovery.contains { $0.contains("SIDCC=fresh_cc") })

        // HTTP 401 also recovers when credentials roll back to stale.
        await client.updateCredentials(AuthCredentials(cookieHeader: "SAPISID=sapi1; SIDCC=stale_cc", sapisid: "sapi1"))
        recoveryCalls.withLock { $0 = 0 }
        StubInnerTubeURLProtocol.Registry.shared.configure { request in
            if request.url?.path == "/sw.js_data" {
                return (200, Data("{}".utf8))
            }
            if request.value(forHTTPHeaderField: "Cookie")?.contains("SIDCC=stale_cc") == true {
                return (401, Data("{}".utf8))
            }
            return (200, Data("{\"items\":[]}".utf8))
        }
        _ = try await client.fetchHome()
        #expect(recoveryCalls.withLock { $0 } == 1)

        // Persistent logged_in="0" after recovery throws InnerTubeError.notAuthenticated.
        StubInnerTubeURLProtocol.Registry.shared.configure { request in
            if request.url?.path == "/sw.js_data" {
                return (200, Data("{}".utf8))
            }
            return (200, Data(loggedOutPayload.utf8))
        }
        do {
            _ = try await client.fetchHome()
            Issue.record("Expected InnerTubeError.notAuthenticated when logged_in=0 persists")
        } catch let error as InnerTubeError {
            guard case .notAuthenticated = error else {
                Issue.record("Unexpected InnerTubeError: \(error)")
                return
            }
        }

        // Mutations like editWatchLater must not trigger logged_in=0 recovery retries.
        recoveryCalls.withLock { $0 = 0 }
        StubInnerTubeURLProtocol.Registry.shared.configure { _ in
            (200, Data(#"{"status":"STATUS_SUCCEEDED","responseContext":{"serviceTrackingParams":[{"service":"GFEEDBACK","params":[{"key":"logged_in","value":"0"}]}]}}"#.utf8))
        }
        try await client.editWatchLater(videoId: "vid-1", add: true)
        #expect(recoveryCalls.withLock { $0 } == 0)
    }

    @Test("Recoverable URLError retries once while CancellationError propagates without retry")
    func transportErrorRetryAndCancellationPropagation() async throws {
        defer { StubInnerTubeURLProtocol.Registry.shared.clear() }

        let attemptCount = SendableBox(0)
        StubInnerTubeURLProtocol.Registry.shared.configureResult { _ in
            let attempt = attemptCount.withLock { count -> Int in
                count += 1
                return count
            }
            if attempt == 1 {
                return .failure(URLError(.networkConnectionLost))
            }
            return .success((statusCode: 200, headers: [:], data: Data("{\"items\":[]}".utf8)))
        }

        let client = InnerTubeClient(credentials: Self.authCredentials, session: Self.makeStubSession())
        _ = try await client.fetchHome()
        #expect(attemptCount.withLock { $0 } == 2)

        attemptCount.withLock { $0 = 0 }
        StubInnerTubeURLProtocol.Registry.shared.configureResult { _ in
            attemptCount.withLock { $0 += 1 }
            return .failure(URLError(.cancelled))
        }

        do {
            _ = try await client.fetchHome()
            Issue.record("Expected CancellationError")
        } catch {
            #expect(error is CancellationError)
        }
        #expect(attemptCount.withLock { $0 } == 1)
    }

    @Test("Mutations never retry on dropped responses and account switch mid-failure aborts read retry")
    func mutationsNeverRetryAndAccountSwitchPreventsCrossAccountRetry() async throws {
        defer { StubInnerTubeURLProtocol.Registry.shared.clear() }

        let accountA = AuthCredentials(cookieHeader: "SAPISID=sapiA", sapisid: "sapiA")
        let accountB = AuthCredentials(cookieHeader: "SAPISID=sapiB", sapisid: "sapiB")

        StubInnerTubeURLProtocol.Registry.shared.configureResult { _ in
            .failure(URLError(.networkConnectionLost))
        }
        let client = InnerTubeClient(credentials: accountA, session: Self.makeStubSession())

        await #expect(throws: InnerTubeError.self) {
            try await client.editWatchLater(videoId: "vid-wl", add: true)
        }
        await #expect(throws: InnerTubeError.self) {
            try await client.setLikeStatus(videoId: "vid-like", liked: true)
        }
        await #expect(throws: InnerTubeError.self) {
            try await client.setSubscription(channelId: "ch-sub", subscribe: true)
        }
        // Exactly 1 HTTP attempt per mutation — zero automatic retries when server outcome is unknown.
        #expect(StubInnerTubeURLProtocol.Registry.shared.requests().count == 3)

        // Now test a read request whose attempt 0 fails with .networkConnectionLost AFTER switching to Account B.
        final class FirstFailBox: @unchecked Sendable {
            private let lock = NSLock()
            private var box: StubInnerTubeURLProtocol.DeliveryBox?
            private var arrivedCont: CheckedContinuation<Void, Never>?
            private var arrived = false

            func hold(_ deliveryBox: StubInnerTubeURLProtocol.DeliveryBox) {
                let cont = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                    box = deliveryBox
                    arrived = true
                    let c = arrivedCont
                    arrivedCont = nil
                    return c
                }
                cont?.resume()
            }

            func waitForArrival() async {
                await withCheckedContinuation { cont in
                    let ready: Bool = lock.withLock {
                        if arrived { return true }
                        arrivedCont = cont
                        return false
                    }
                    if ready { cont.resume() }
                }
            }

            func failAttempt(_ error: Error) {
                let target = lock.withLock { () -> StubInnerTubeURLProtocol.DeliveryBox? in
                    let b = box
                    box = nil
                    return b
                }
                target?.fail(with: error)
            }
        }

        let failBox = FirstFailBox()
        let reqCounter = SendableBox(0)
        StubInnerTubeURLProtocol.Registry.shared.configureAsyncBox { _, box in
            let n = reqCounter.withLock { c -> Int in c += 1; return c }
            if n == 1 {
                failBox.hold(box)
            } else {
                box.deliver(statusCode: 200, data: Data("{\"items\":[]}".utf8))
            }
        }

        let readTask = Task {
            try await client.fetchHome()
        }
        await failBox.waitForArrival()

        // Switch credentials to Account B while attempt 0 is in-flight, then drop attempt 0's connection.
        await client.updateCredentials(accountB)
        failBox.failAttempt(URLError(.networkConnectionLost))

        await #expect(throws: InnerTubeError.self) {
            _ = try await readTask.value
        }
        // Only the original Account A request was sent; never retried under Account B.
        let sent = StubInnerTubeURLProtocol.Registry.shared.requests()
        #expect(sent.count == 1)
        #expect(sent[0].value(forHTTPHeaderField: "Cookie")?.contains("SAPISID=sapiA") == true)
    }

    @Test("Server deleting SAPISID clears session credentials, stops Authorization header, and fires onSessionExpired")
    func serverDeletingSAPISIDExpiresSession() async throws {
        defer { StubInnerTubeURLProtocol.Registry.shared.clear() }

        let expiredNamespace = SendableBox<String?>(nil)
        let initialCreds = AuthCredentials(
            cookieHeader: "SAPISID=sapi_live; PREF=tz=UTC",
            sapisid: "sapi_live",
            cookies: [
                AuthCookie(name: "SAPISID", value: "sapi_live", domain: ".youtube.com", path: "/", isSecure: true),
                AuthCookie(name: "PREF", value: "tz=UTC", domain: ".youtube.com", path: "/", isSecure: true)
            ]
        )

        let callCount = SendableBox(0)
        StubInnerTubeURLProtocol.Registry.shared.configureResponse { _ in
            let n = callCount.withLock { c -> Int in c += 1; return c }
            if n == 1 {
                return .success((
                    url: nil,
                    statusCode: 200,
                    headers: [
                        "Set-Cookie": "SAPISID=; Domain=.youtube.com; Path=/; Expires=Thu, 01 Jan 1970 00:00:00 GMT"
                    ],
                    data: Data("{\"items\":[]}".utf8)
                ))
            }
            return .success((url: nil, statusCode: 200, headers: [:], data: Data("{\"items\":[]}".utf8)))
        }

        let client = InnerTubeClient(
            credentials: initialCreds,
            session: Self.makeStubSession(),
            onSessionExpired: { namespace in
                expiredNamespace.withLock { $0 = namespace }
            }
        )

        _ = try await client.fetchHome()
        try await Task.sleep(for: .milliseconds(25))
        #expect(expiredNamespace.withLock { $0 } == initialCreds.cacheNamespace)

        // Authenticated requests must immediately fail with .notAuthenticated.
        await #expect(throws: InnerTubeError.self) {
            _ = try await client.fetchSubscriptionsFeed()
        }

        // Subsequent unauthenticated Home request omits both SAPISID cookie and Authorization header.
        _ = try await client.fetchHome()
        let requests = StubInnerTubeURLProtocol.Registry.shared.requests()
        #expect(requests.count == 2)
        #expect(requests[0].value(forHTTPHeaderField: "Authorization") != nil)
        #expect(requests[1].value(forHTTPHeaderField: "Cookie") == nil)
        #expect(requests[1].value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test("Set-Cookie without explicit Domain binds to redirected HTTPURLResponse.url rather than original request URL")
    func setCookieBindsToRedirectedResponseURLHost() async throws {
        defer { StubInnerTubeURLProtocol.Registry.shared.clear() }

        let initialCreds = AuthCredentials(
            cookieHeader: "SAPISID=sapi_ok",
            sapisid: "sapi_ok",
            cookies: [
                AuthCookie(name: "SAPISID", value: "sapi_ok", domain: ".youtube.com", path: "/", isSecure: true)
            ]
        )

        let callCount = SendableBox(0)
        StubInnerTubeURLProtocol.Registry.shared.configureResponse { _ in
            let n = callCount.withLock { c -> Int in c += 1; return c }
            if n == 1 {
                return .success((
                    url: URL(string: "https://consent.example.com/check")!,
                    statusCode: 200,
                    headers: ["Set-Cookie": "SAPISID=hijacked; Path=/; Secure"],
                    data: Data("{\"items\":[]}".utf8)
                ))
            }
            return .success((url: nil, statusCode: 200, headers: [:], data: Data("{\"items\":[]}".utf8)))
        }

        let client = InnerTubeClient(credentials: initialCreds, session: Self.makeStubSession())
        await #expect(throws: InnerTubeError.self) {
            _ = try await client.fetchHome()
        }
        _ = try await client.fetchHome()

        let requests = StubInnerTubeURLProtocol.Registry.shared.requests()
        #expect(requests.count == 2)
        let secondCookie = requests[1].value(forHTTPHeaderField: "Cookie") ?? ""
        #expect(secondCookie.contains("SAPISID=sapi_ok"))
        #expect(!secondCookie.contains("hijacked"))
    }

    @Test("HTTP 401 and 403 Set-Cookie deleting SAPISID clears credentials without calling recovery handler or sending stale Authorization")
    func http401And403DeletingSAPISIDExpiresSessionBeforeRecovery() async throws {
        for statusCode in [401, 403] {
            defer { StubInnerTubeURLProtocol.Registry.shared.clear() }

            let expiredNamespace = SendableBox<String?>(nil)
            let recoveryCalls = SendableBox(0)
            let initialCreds = AuthCredentials(
                cookieHeader: "SAPISID=sapi_revoked; PREF=tz=UTC",
                sapisid: "sapi_revoked",
                cookies: [
                    AuthCookie(name: "SAPISID", value: "sapi_revoked", domain: ".youtube.com", path: "/", isSecure: true),
                    AuthCookie(name: "PREF", value: "tz=UTC", domain: ".youtube.com", path: "/", isSecure: true)
                ]
            )

            let callCount = SendableBox(0)
            StubInnerTubeURLProtocol.Registry.shared.configureResponse { _ in
                let n = callCount.withLock { c -> Int in c += 1; return c }
                if n == 1 {
                    return .success((
                        url: nil,
                        statusCode: statusCode,
                        headers: [
                            "Set-Cookie": "SAPISID=; Domain=.youtube.com; Path=/; Expires=Thu, 01 Jan 1970 00:00:00 GMT"
                        ],
                        data: Data("{\"error\":{\"code\":\(statusCode)}}".utf8)
                    ))
                }
                return .success((url: nil, statusCode: 200, headers: [:], data: Data("{\"items\":[]}".utf8)))
            }

            let client = InnerTubeClient(
                credentials: initialCreds,
                session: Self.makeStubSession(),
                sessionRecoveryHandler: {
                    recoveryCalls.withLock { $0 += 1 }
                    return initialCreds
                },
                onSessionExpired: { namespace in
                    expiredNamespace.withLock { $0 = namespace }
                }
            )

            await #expect(throws: InnerTubeError.self) {
                _ = try await client.fetchHome()
            }
            try await Task.sleep(for: .milliseconds(25))
            #expect(recoveryCalls.withLock { $0 } == 0)
            #expect(expiredNamespace.withLock { $0 } == initialCreds.cacheNamespace)

            // Authenticated endpoints must immediately fail without calling network or recovery.
            await #expect(throws: InnerTubeError.self) {
                _ = try await client.fetchSubscriptionsFeed()
            }
            #expect(recoveryCalls.withLock { $0 } == 0)

            // Subsequent unauthenticated Home call must omit Authorization and deleted SAPISID.
            _ = try await client.fetchHome()
            let requests = StubInnerTubeURLProtocol.Registry.shared.requests()
            #expect(requests.count == 2)
            #expect(requests[0].value(forHTTPHeaderField: "Authorization") != nil)
            #expect(requests[1].value(forHTTPHeaderField: "Authorization") == nil)
            let followUpCookie = requests[1].value(forHTTPHeaderField: "Cookie") ?? ""
            #expect(!followUpCookie.contains("SAPISID"))
            StubInnerTubeURLProtocol.Registry.shared.clear()
        }
    }

    @Test("BrowserUserAgent formats macOS OS version dynamically and InnerTubeClient uses it")
    func browserUserAgentFormatsOperatingSystemVersion() async throws {
        defer { StubInnerTubeURLProtocol.Registry.shared.clear() }

        #expect(BrowserUserAgent.versionString(for: OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)) == "27.0")
        #expect(BrowserUserAgent.versionString(for: OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)) == "27.3")
        #expect(BrowserUserAgent.versionString(for: OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 1)) == "27.2.1")
        #expect(
            BrowserUserAgent.safariApplicationName(for: OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0))
                == "Version/27.3 Safari/605.1.15"
        )
        #expect(
            BrowserUserAgent.safariUserAgent(for: OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 1))
                == "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.2.1 Safari/605.1.15"
        )

        let expectedVersion = BrowserUserAgent.versionString()
        let expectedUA = BrowserUserAgent.safariUserAgent()
        #expect(expectedUA.contains("Version/\(expectedVersion) Safari/605.1.15"))

        StubInnerTubeURLProtocol.Registry.shared.configureResponse { _ in
            .success((url: nil, statusCode: 200, headers: [:], data: Data("{\"items\":[]}".utf8)))
        }
        let client = InnerTubeClient(session: Self.makeStubSession())
        _ = try await client.fetchHome()

        let requests = StubInnerTubeURLProtocol.Registry.shared.requests()
        #expect(requests.count == 1)
        #expect(requests[0].value(forHTTPHeaderField: "User-Agent") == expectedUA)
    }

    @Test("Within-session SAPISID rotation keeps original sessionNamespace for 401 recovery and session expiry")
    func cookieRotationKeepsOriginalSessionNamespaceForRecoveryAndExpiry() async throws {
        defer { StubInnerTubeURLProtocol.Registry.shared.clear() }

        let initialCreds = AuthCredentials(
            cookieHeader: "SAPISID=origA; PREF=tz=UTC",
            sapisid: "origA",
            cookies: [
                AuthCookie(name: "SAPISID", value: "origA", domain: ".youtube.com", path: "/", isSecure: true),
                AuthCookie(name: "PREF", value: "tz=UTC", domain: ".youtube.com", path: "/", isSecure: true)
            ]
        )
        let originalNamespace = initialCreds.cacheNamespace
        let recoveryCalls = SendableBox(0)
        let expiredNamespace = SendableBox<String?>(nil)
        let step = SendableBox(0)

        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.protocolClasses = [StubInnerTubeURLProtocol.self]

        StubInnerTubeURLProtocol.Registry.shared.configureResponse { _ in
            let current = step.withLock { s -> Int in s += 1; return s }
            switch current {
            case 1:
                return .success((
                    url: nil,
                    statusCode: 200,
                    headers: ["Set-Cookie": "SAPISID=rotA1; Domain=.youtube.com; Path=/; Secure"],
                    data: Data("{\"items\":[]}".utf8)
                ))
            case 2:
                return .success((url: nil, statusCode: 401, headers: [:], data: Data("{}".utf8)))
            case 3:
                return .success((url: nil, statusCode: 200, headers: [:], data: Data("{\"items\":[]}".utf8)))
            default:
                return .success((
                    url: nil,
                    statusCode: 200,
                    headers: ["Set-Cookie": "SAPISID=; Domain=.youtube.com; Path=/; Expires=Thu, 01 Jan 1970 00:00:00 GMT"],
                    data: Data("{\"items\":[]}".utf8)
                ))
            }
        }

        let client = InnerTubeClient(
            credentials: initialCreds,
            session: URLSession(configuration: config),
            sessionRecoveryHandler: {
                recoveryCalls.withLock { $0 += 1 }
                return initialCreds
            },
            onSessionExpired: { namespace in
                expiredNamespace.withLock { $0 = namespace }
            }
        )

        _ = try await client.fetchHome()
        _ = try await client.fetchHome()
        #expect(recoveryCalls.withLock { $0 } == 1)

        _ = try await client.fetchHome()
        try await Task.sleep(for: .milliseconds(25))
        #expect(expiredNamespace.withLock { $0 } == originalNamespace)
    }

    @Test("HTTP 200 logged_in=0 and error JSON fail setLikeStatus and setSubscription without triggering recovery")
    func loggedOutAndErrorResponsesFailLikeAndSubscribeMutations() async throws {
        defer { StubInnerTubeURLProtocol.Registry.shared.clear() }

        let creds = AuthCredentials(
            cookieHeader: "SAPISID=mutA",
            sapisid: "mutA",
            cookies: [AuthCookie(name: "SAPISID", value: "mutA", domain: ".youtube.com", path: "/", isSecure: true)]
        )
        let loggedOutBody = Data(#"{"responseContext":{"serviceTrackingParams":[{"service":"GFEEDBACK","params":[{"key":"logged_in","value":"0"}]}]}}"#.utf8)
        let errorBody = Data(#"{"error":{"code":400,"message":"Bad Request"}}"#.utf8)
        let recoveryCalls = SendableBox(0)

        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.protocolClasses = [StubInnerTubeURLProtocol.self]

        StubInnerTubeURLProtocol.Registry.shared.configure { _ in
            (200, loggedOutBody)
        }
        let client = InnerTubeClient(
            credentials: creds,
            session: URLSession(configuration: config),
            sessionRecoveryHandler: {
                recoveryCalls.withLock { $0 += 1 }
                return creds
            }
        )

        let likeLoggedOutError = await #expect(throws: InnerTubeError.self) {
            try await client.setLikeStatus(videoId: "vid-like-1", liked: true)
        }
        if case .notAuthenticated = likeLoggedOutError {} else {
            Issue.record("Expected InnerTubeError.notAuthenticated, got \(String(describing: likeLoggedOutError))")
        }
        let subLoggedOutError = await #expect(throws: InnerTubeError.self) {
            try await client.setSubscription(channelId: "ch-sub-1", subscribe: true)
        }
        if case .notAuthenticated = subLoggedOutError {} else {
            Issue.record("Expected InnerTubeError.notAuthenticated, got \(String(describing: subLoggedOutError))")
        }

        StubInnerTubeURLProtocol.Registry.shared.configure { _ in
            (200, errorBody)
        }

        let likeJsonError = await #expect(throws: InnerTubeError.self) {
            try await client.setLikeStatus(videoId: "vid-like-1", liked: true)
        }
        if case .invalidResponse = likeJsonError {} else {
            Issue.record("Expected InnerTubeError.invalidResponse, got \(String(describing: likeJsonError))")
        }
        let subJsonError = await #expect(throws: InnerTubeError.self) {
            try await client.setSubscription(channelId: "ch-sub-1", subscribe: true)
        }
        if case .invalidResponse = subJsonError {} else {
            Issue.record("Expected InnerTubeError.invalidResponse, got \(String(describing: subJsonError))")
        }
        #expect(recoveryCalls.withLock { $0 } == 0)
    }

    @Test("Mutations reject mismatched expectedSessionNamespace inside actor without sending network requests")
    func expectedSessionNamespacePreventsCrossAccountMutation() async throws {
        defer { StubInnerTubeURLProtocol.Registry.shared.clear() }

        let credsA = AuthCredentials(
            cookieHeader: "SAPISID=accountA",
            sapisid: "accountA",
            cookies: [AuthCookie(name: "SAPISID", value: "accountA", domain: ".youtube.com", path: "/", isSecure: true)]
        )
        let credsB = AuthCredentials(
            cookieHeader: "SAPISID=accountB",
            sapisid: "accountB",
            cookies: [AuthCookie(name: "SAPISID", value: "accountB", domain: ".youtube.com", path: "/", isSecure: true)]
        )

        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.protocolClasses = [StubInnerTubeURLProtocol.self]
        StubInnerTubeURLProtocol.Registry.shared.configure { _ in
            (200, Data(#"{"status":"STATUS_SUCCEEDED"}"#.utf8))
        }

        let client = InnerTubeClient(credentials: credsA, session: URLSession(configuration: config))
        await client.updateCredentials(credsB)

        let expectedA = credsA.cacheNamespace
        let likeErr = await #expect(throws: InnerTubeError.self) {
            try await client.setLikeStatus(videoId: "vid-1", liked: true, expectedSessionNamespace: expectedA)
        }
        if case .notAuthenticated = likeErr {} else {
            Issue.record("Expected .notAuthenticated for like, got \(String(describing: likeErr))")
        }
        let wlErr = await #expect(throws: InnerTubeError.self) {
            try await client.editWatchLater(videoId: "vid-1", add: true, expectedSessionNamespace: expectedA)
        }
        if case .notAuthenticated = wlErr {} else {
            Issue.record("Expected .notAuthenticated for editWatchLater, got \(String(describing: wlErr))")
        }
        let subErr = await #expect(throws: InnerTubeError.self) {
            try await client.setSubscription(channelId: "ch-1", subscribe: true, expectedSessionNamespace: expectedA)
        }
        if case .notAuthenticated = subErr {} else {
            Issue.record("Expected .notAuthenticated for subscribe, got \(String(describing: subErr))")
        }

        #expect(StubInnerTubeURLProtocol.Registry.shared.requests().isEmpty)
    }
}

extension InnerTubeClientTests {
    @Test("Like and subscription reject an explicit API error alert in an HTTP 200 response")
    func mutationErrorAlertMustNotConfirmSuccess() async throws {
        defer { StubInnerTubeURLProtocol.Registry.shared.clear() }
        let body = Data(#"{"alerts":[{"alertRenderer":{"type":"ERROR","text":{"simpleText":"Request rejected"}}}]}"#.utf8)
        StubInnerTubeURLProtocol.Registry.shared.configure { _ in (200, body) }
        let client = InnerTubeClient(credentials: Self.authCredentials, session: Self.makeStubSession())
        await #expect(throws: InnerTubeError.self) {
            try await client.setLikeStatus(videoId: "test-A", liked: true)
        }
        await #expect(throws: InnerTubeError.self) {
            try await client.setSubscription(channelId: "test-C", subscribe: true)
        }
        #expect(StubInnerTubeURLProtocol.Registry.shared.requests().count == 2)
    }
}

extension InnerTubeClientTests {
    @Test("Two Watch Later writes for the same video are serialized at the actual client")
    func sameVideoWatchLaterWritesAreSerialized() async throws {
        defer { StubInnerTubeURLProtocol.Registry.shared.clear() }
        let response = Data(#"{"status":"STATUS_SUCCEEDED"}"#.utf8)
        let first = SendableBox<StubInnerTubeURLProtocol.DeliveryBox?>(nil)
        let received = SendableBox(0)
        StubInnerTubeURLProtocol.Registry.shared.configureAsyncBox { request, delivery in
            if request.url?.path.hasSuffix("/browse/edit_playlist") != true {
                delivery.deliver(statusCode: 200, data: Data("{}".utf8))
                return
            }
            let number = received.withLock { value in value += 1; return value }
            if number == 1 {
                first.withLock { $0 = delivery }
            } else {
                delivery.deliver(statusCode: 200, data: response)
            }
        }
        let client = InnerTubeClient(credentials: Self.authCredentials, session: Self.makeStubSession())
        let earlier = Task { try await client.editWatchLater(videoId: "A", add: false) }
        for _ in 0..<100 {
            if first.withLock({ $0 != nil }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let delivery = try #require(first.withLock { $0 })
        let later = Task { try await client.editWatchLater(videoId: "A", add: true) }
        try await Task.sleep(for: .milliseconds(40))
        #expect(received.withLock { $0 } == 1)
        delivery.deliver(statusCode: 200, data: response)
        try await earlier.value
        try await later.value
        #expect(received.withLock { $0 } == 2)
    }
}

extension InnerTubeClientTests {
    @Test("Queued Watch Later writes from an old account do not run after an account switch")
    func queuedWatchLaterWriteCannotCrossAccountSwitch() async throws {
        defer { StubInnerTubeURLProtocol.Registry.shared.clear() }
        let response = Data(#"{"status":"STATUS_SUCCEEDED"}"#.utf8)
        let first = SendableBox<StubInnerTubeURLProtocol.DeliveryBox?>(nil)
        let requests = SendableBox(0)
        StubInnerTubeURLProtocol.Registry.shared.configureAsyncBox { request, delivery in
            if request.url?.path.hasSuffix("/browse/edit_playlist") != true {
                delivery.deliver(statusCode: 200, data: Data("{}".utf8))
                return
            }
            let number = requests.withLock { n in n += 1; return n }
            if number == 1 { first.withLock { $0 = delivery } }
            else { delivery.deliver(statusCode: 200, data: response) }
        }
        let old = AuthCredentials(cookieHeader: "SAPISID=test-A", sapisid: "test-A")
        let new = AuthCredentials(cookieHeader: "SAPISID=test-B", sapisid: "test-B")
        let client = InnerTubeClient(credentials: old, session: Self.makeStubSession())
        let started = Task { try await client.editWatchLater(videoId: "A", add: false) }
        for _ in 0..<100 {
            if first.withLock({ $0 != nil }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let delivery = try #require(first.withLock { $0 })
        let queued = Task { try await client.editWatchLater(videoId: "A", add: true) }
        try await Task.sleep(for: .milliseconds(40))
        #expect(requests.withLock { $0 } == 1)
        await client.updateCredentials(new)
        // Account B has a separate lane, even with the same video ID.
        try await client.editWatchLater(videoId: "A", add: true)
        delivery.deliver(statusCode: 200, data: response)
        _ = try? await started.value
        await #expect(throws: InnerTubeError.self) { try await queued.value }
        #expect(requests.withLock { $0 } == 2)
    }
}

extension InnerTubeClientTests {
    @Test func subscriptionWritesFollowIntentOrder() async throws {
        try await checkWriteOrder(subscription: true)
    }

    @Test func likeWritesFollowIntentOrder() async throws {
        try await checkWriteOrder(subscription: false)
    }

    private func checkWriteOrder(subscription: Bool) async throws {
        defer { StubInnerTubeURLProtocol.Registry.shared.clear() }
        let held = SendableBox<StubInnerTubeURLProtocol.DeliveryBox?>(nil)
        let applied = SendableBox<[Bool]>([])
        let response = Data(#"{"status":"STATUS_SUCCEEDED"}"#.utf8)
        let enablePath = subscription ? "/subscription/subscribe" : "/like/like"
        let disablePath = subscription ? "/subscription/unsubscribe" : "/like/removelike"
        StubInnerTubeURLProtocol.Registry.shared.configureAsyncBox { request, delivery in
            if request.url?.path.hasSuffix(enablePath) == true {
                held.withLock { $0 = delivery }
                return
            }
            if request.url?.path.hasSuffix(disablePath) == true {
                // The simulated service applies this write as soon as it arrives.
                applied.withLock { $0.append(false) }
            }
            delivery.deliver(statusCode: 200, data: response)
        }
        let client = InnerTubeClient(credentials: Self.authCredentials, session: Self.makeStubSession())
        @Sendable func send(_ value: Bool) async throws {
            if subscription {
                try await client.setSubscription(channelId: "C", subscribe: value)
            } else {
                try await client.setLikeStatus(videoId: "A", liked: value)
            }
        }
        let first = Task { try await send(true) }
        for _ in 0..<200 {
            if held.withLock({ $0 != nil }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let pending = try #require(held.withLock { $0 })
        let second = Task { try await send(false) }
        // Bound the wait also in a corrected client that serializes both calls.
        for _ in 0..<60 {
            if applied.withLock({ !$0.isEmpty }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        applied.withLock { $0.append(true) }
        pending.deliver(statusCode: 200, data: response)
        try await first.value
        try await second.value
        let serverWrites = applied.withLock { $0 }
        #expect(serverWrites == [true, false])
    }

    @Test func failedLikeDoesNotBlockNextWriteOrUnrelatedSubscription() async throws {
        defer { StubInnerTubeURLProtocol.Registry.shared.clear() }
        let held = SendableBox<StubInnerTubeURLProtocol.DeliveryBox?>(nil)
        let sent = SendableBox<[String]>([])
        StubInnerTubeURLProtocol.Registry.shared.configureAsyncBox { request, delivery in
            let name = request.url?.lastPathComponent ?? ""
            sent.withLock { $0.append(name) }
            if name == "like" {
                held.withLock { $0 = delivery }
            } else {
                delivery.deliver(statusCode: 200, data: Data("{}".utf8))
            }
        }
        let client = InnerTubeClient(credentials: Self.authCredentials, session: Self.makeStubSession())
        let first = Task { try await client.setLikeStatus(videoId: "A", liked: true) }
        for _ in 0..<200 {
            if held.withLock({ $0 != nil }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let pending = try #require(held.withLock { $0 })
        let second = Task { try await client.setLikeStatus(videoId: "A", liked: false) }
        let independent = Task { try await client.setSubscription(channelId: "A", subscribe: true) }
        for _ in 0..<200 {
            if sent.withLock({ $0.contains("subscribe") }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let before = sent.withLock { $0 }
        pending.deliver(statusCode: 500, data: Data("{}".utf8))
        await #expect(throws: InnerTubeError.self) { try await first.value }
        try await second.value
        try await independent.value
        #expect(before == ["like", "subscribe"])
        #expect(sent.withLock { $0 } == ["like", "subscribe", "removelike"])
    }
}
