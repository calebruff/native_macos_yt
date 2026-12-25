import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import VelaCore

private final class Wave2StubURLProtocol: URLProtocol {
    final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        init(_ value: T) { self.value = value }
        func withLock<R>(_ body: (inout T) -> R) -> R { lock.withLock { body(&value) } }
    }

    private final class Delivery: @unchecked Sendable {
        private weak var proto: Wave2StubURLProtocol?
        private let fallbackURL: URL
        init(proto: Wave2StubURLProtocol, fallbackURL: URL) {
            self.proto = proto
            self.fallbackURL = fallbackURL
        }
        func deliver(responseURL: URL?, statusCode: Int, headers: [String: String], data: Data) {
            guard let proto else { return }
            let response = HTTPURLResponse(
                url: responseURL ?? fallbackURL,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            proto.client?.urlProtocol(proto, didLoad: data)
            proto.client?.urlProtocolDidFinishLoading(proto)
        }
    }

    typealias SyncHandler = @Sendable (URLRequest) -> (url: URL?, statusCode: Int, headers: [String: String], data: Data)
    typealias AsyncHandler = @Sendable (URLRequest, @escaping @Sendable (URL?, Int, [String: String], Data) -> Void) -> Void

    final class Registry: @unchecked Sendable {
        static let shared = Registry()
        private let lock = NSLock()
        private var syncHandler: SyncHandler?
        private var asyncHandler: AsyncHandler?
        private var recordedRequests: [URLRequest] = []
        private var stopLoadingCount = 0

        func configure(_ handler: @escaping SyncHandler) {
            lock.withLock {
                syncHandler = handler
                asyncHandler = nil
                recordedRequests.removeAll()
                stopLoadingCount = 0
            }
        }

        func configureAsync(_ handler: @escaping AsyncHandler) {
            lock.withLock {
                syncHandler = nil
                asyncHandler = handler
                recordedRequests.removeAll()
                stopLoadingCount = 0
            }
        }

        func clear() {
            lock.withLock {
                syncHandler = nil
                asyncHandler = nil
                recordedRequests.removeAll()
                stopLoadingCount = 0
            }
        }

        func recordStopLoading() {
            lock.withLock { stopLoadingCount += 1 }
        }

        func stopLoadingCalls() -> Int {
            lock.withLock { stopLoadingCount }
        }

        func record(_ request: URLRequest) -> (sync: SyncHandler?, async: AsyncHandler?) {
            lock.withLock {
                recordedRequests.append(request)
                return (syncHandler, asyncHandler)
            }
        }

        func requests() -> [URLRequest] {
            lock.withLock { recordedRequests }
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        let host = request.url?.host?.lowercased() ?? ""
        return host == "www.youtube.com" || host == "wave2.thumbs.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let handlers = Registry.shared.record(request)
        if let async = handlers.async {
            let req = request
            let delivery = Delivery(proto: self, fallbackURL: url)
            DispatchQueue.global().async {
                async(req) { responseURL, statusCode, headers, data in
                    delivery.deliver(responseURL: responseURL, statusCode: statusCode, headers: headers, data: data)
                }
            }
            return
        }
        guard let result = handlers.sync?(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let response = HTTPURLResponse(
            url: result.url ?? url,
            statusCode: result.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: result.headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: result.data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        Registry.shared.recordStopLoading()
    }
}

@Suite("P1 Wave 2 Client, SAPISID, ThumbnailPipeline & SubscriptionPage Fixes", .serialized)
struct P1ClientAndCacheWave2Tests {
    private static func makeStubSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.protocolClasses = [Wave2StubURLProtocol.self]
        return URLSession(configuration: config)
    }

    private static func makePNGData(width: Int = 64, height: Int = 64) throws -> Data {
        var bytes = [UInt8](repeating: 180, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let cgImage = context.makeImage() else {
            throw NSError(domain: "Wave2Tests", code: 1)
        }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else {
            throw NSError(domain: "Wave2Tests", code: 2)
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "Wave2Tests", code: 3)
        }
        return data as Data
    }

    // MARK: - P1-1: No auth recovery/retry on mutations; no 403 retry when credentials unchanged

    @Test("P1-1: Mutations never trigger 401/403 recovery retries, and 403 reads only retry if credentials actually refreshed")
    func mutationsNeverAuthRetryAnd403RequiresCredentialRefresh() async throws {
        defer { Wave2StubURLProtocol.Registry.shared.clear() }

        let creds = AuthCredentials(
            cookieHeader: "SAPISID=mut_sapi; SIDCC=old_cc",
            sapisid: "mut_sapi",
            cookies: [
                AuthCookie(name: "SAPISID", value: "mut_sapi", domain: ".youtube.com", path: "/", isSecure: true),
                AuthCookie(name: "SIDCC", value: "old_cc", domain: ".youtube.com", path: "/", isSecure: true)
            ]
        )
        let refreshedCreds = AuthCredentials(
            cookieHeader: "SAPISID=mut_sapi; SIDCC=fresh_cc",
            sapisid: "mut_sapi",
            cookies: [
                AuthCookie(name: "SAPISID", value: "mut_sapi", domain: ".youtube.com", path: "/", isSecure: true),
                AuthCookie(name: "SIDCC", value: "fresh_cc", domain: ".youtube.com", path: "/", isSecure: true)
            ]
        )

        let recoveryCalls = Wave2StubURLProtocol.Box(0)
        let returnRefreshed = Wave2StubURLProtocol.Box(false)

        for status in [401, 403] {
            Wave2StubURLProtocol.Registry.shared.configure { _ in
                (nil, status, [:], Data("{}".utf8))
            }
            recoveryCalls.withLock { $0 = 0 }
            let client = InnerTubeClient(
                credentials: creds,
                session: Self.makeStubSession(),
                sessionRecoveryHandler: {
                    recoveryCalls.withLock { $0 += 1 }
                    return refreshedCreds
                }
            )
            await #expect(throws: InnerTubeError.self) {
                try await client.setLikeStatus(videoId: "vid1", liked: true)
            }
            await #expect(throws: InnerTubeError.self) {
                try await client.editWatchLater(videoId: "vid1", add: true)
            }
            await #expect(throws: InnerTubeError.self) {
                try await client.setSubscription(channelId: "UC123", subscribe: true)
            }
            #expect(recoveryCalls.withLock { $0 } == 0)
            #expect(Wave2StubURLProtocol.Registry.shared.requests().count == 3)
        }

        // Read HTTP 403 with unchanged credentials from recovery handler -> must NOT retry
        Wave2StubURLProtocol.Registry.shared.configure { req in
            if req.url?.path == "/sw.js_data" {
                return (nil, 200, [:], Data(#"{"INNERTUBE_CLIENT_VERSION":"2.20261201.00.00"}"#.utf8))
            }
            if req.value(forHTTPHeaderField: "Cookie")?.contains("SIDCC=fresh_cc") == true {
                return (nil, 200, [:], Data("{\"items\":[]}".utf8))
            }
            return (nil, 403, [:], Data("{}".utf8))
        }
        recoveryCalls.withLock { $0 = 0 }
        returnRefreshed.withLock { $0 = false }
        let readClient = InnerTubeClient(
            credentials: creds,
            session: Self.makeStubSession(),
            sessionRecoveryHandler: {
                recoveryCalls.withLock { $0 += 1 }
                return returnRefreshed.withLock { $0 } ? refreshedCreds : creds
            }
        )
        await #expect(throws: InnerTubeError.self) {
            _ = try await readClient.fetchHome()
        }
        let browseAttemptsUnchanged = Wave2StubURLProtocol.Registry.shared.requests()
            .filter { $0.url?.path == "/youtubei/v1/browse" }
        #expect(browseAttemptsUnchanged.count == 1)

        // Read HTTP 403 when recovery handler DOES return refreshed credentials -> retries and succeeds
        Wave2StubURLProtocol.Registry.shared.configure { req in
            if req.url?.path == "/sw.js_data" {
                return (nil, 200, [:], Data(#"{"INNERTUBE_CLIENT_VERSION":"2.20261201.00.00"}"#.utf8))
            }
            if req.value(forHTTPHeaderField: "Cookie")?.contains("SIDCC=fresh_cc") == true {
                return (nil, 200, [:], Data("{\"items\":[]}".utf8))
            }
            return (nil, 403, [:], Data("{}".utf8))
        }
        returnRefreshed.withLock { $0 = true }
        let page = try await readClient.fetchHome()
        #expect(page.items.isEmpty)
        let browseAttemptsRefreshed = Wave2StubURLProtocol.Registry.shared.requests()
            .filter { $0.url?.path == "/youtubei/v1/browse" }
        #expect(browseAttemptsRefreshed.count == 2)
    }

    // MARK: - P1-2: cookieRevision skips redundant recovery & preserves rotated cookies

    @Test("P1-2: Newer cookieRevision skips sessionRecoveryHandler and unchanged recovery does not downgrade rotated cookies")
    func cookieRevisionSkipsRecoveryAndPreservesRotatedCookies() async throws {
        defer { Wave2StubURLProtocol.Registry.shared.clear() }

        let initialCreds = AuthCredentials(
            cookieHeader: "SAPISID=sapiA; SIDCC=v1",
            sapisid: "sapiA",
            cookies: [
                AuthCookie(name: "SAPISID", value: "sapiA", domain: ".youtube.com", path: "/", isSecure: true),
                AuthCookie(name: "SIDCC", value: "v1", domain: ".youtube.com", path: "/", isSecure: true)
            ]
        )
        let rotatedCreds = AuthCredentials(
            cookieHeader: "SAPISID=sapiA; SIDCC=v2",
            sapisid: "sapiA",
            cookies: [
                AuthCookie(name: "SAPISID", value: "sapiA", domain: ".youtube.com", path: "/", isSecure: true),
                AuthCookie(name: "SIDCC", value: "v2", domain: ".youtube.com", path: "/", isSecure: true)
            ]
        )

        let recoveryCalls = Wave2StubURLProtocol.Box(0)
        let heldRespond = Wave2StubURLProtocol.Box<(@Sendable (URL?, Int, [String: String], Data) -> Void)?>(nil)
        let arrived = Wave2StubURLProtocol.Box(false)
        let attemptCounter = Wave2StubURLProtocol.Box(0)

        Wave2StubURLProtocol.Registry.shared.configureAsync { req, respond in
            let n = attemptCounter.withLock { c -> Int in c += 1; return c }
            if n == 1 {
                heldRespond.withLock { $0 = respond }
                arrived.withLock { $0 = true }
                return
            }
            // Retry succeeds with fresher cookie v2
            respond(nil, 200, [:], Data("{\"items\":[]}".utf8))
        }

        let client = InnerTubeClient(
            credentials: initialCreds,
            session: Self.makeStubSession(),
            sessionRecoveryHandler: {
                recoveryCalls.withLock { $0 += 1 }
                return initialCreds
            }
        )

        let task = Task { try await client.fetchHome() }
        for _ in 0..<200 where !arrived.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(arrived.withLock { $0 })

        // Update cookies while request 1 is in flight (same account, fresher SIDCC=v2)
        await client.updateCredentials(rotatedCreds)
        heldRespond.withLock { $0 }?(nil, 401, [:], Data("{}".utf8))
        _ = try await task.value

        #expect(recoveryCalls.withLock { $0 } == 0)
        let sentCookies = Wave2StubURLProtocol.Registry.shared.requests()
            .compactMap { $0.value(forHTTPHeaderField: "Cookie") }
        #expect(sentCookies.count == 2)
        #expect(sentCookies[0].contains("SIDCC=v1"))
        #expect(sentCookies[1].contains("SIDCC=v2"))

        // Now test that unchanged recovery handler does NOT downgrade server-rotated Set-Cookie
        let step = Wave2StubURLProtocol.Box(0)
        Wave2StubURLProtocol.Registry.shared.configure { req in
            if req.url?.path == "/sw.js_data" {
                return (nil, 200, [:], Data(#"{"INNERTUBE_CLIENT_VERSION":"2.20261202.00.00"}"#.utf8))
            }
            let n = step.withLock { c -> Int in c += 1; return c }
            switch n {
            case 1:
                return (
                    nil,
                    200,
                    ["Set-Cookie": "SIDCC=server_rotated_v3; Domain=.youtube.com; Path=/; Secure"],
                    Data("{\"items\":[]}".utf8)
                )
            case 2:
                return (nil, 401, [:], Data("{}".utf8))
            default:
                return (nil, 200, [:], Data("{\"items\":[]}".utf8))
            }
        }
        let client2 = InnerTubeClient(
            credentials: initialCreds,
            session: Self.makeStubSession(),
            sessionRecoveryHandler: {
                // Simulates WKHTTPCookieStore returning stale pre-rotation credentials
                return initialCreds
            }
        )
        _ = try await client2.fetchHome() // rotates to server_rotated_v3
        _ = try await client2.fetchHome() // 401 -> recovery returns initialCreds (unchanged external) -> retry keeps server_rotated_v3!

        let browseReqs = Wave2StubURLProtocol.Registry.shared.requests()
            .filter { $0.url?.path == "/youtubei/v1/browse" }
        try #require(browseReqs.count == 3)
        #expect(browseReqs[2].value(forHTTPHeaderField: "Cookie")?.contains("SIDCC=server_rotated_v3") == true)
    }

    // MARK: - P1-6: Redirect policy, response URL validation & bootstrapClientContext freshness

    @Test("P1-6: Redirect policy rejects cross-origin/downgrade/off-API POST redirects and bootstrap updates timestamp only on extracted context")
    func redirectValidationAndBootstrapTimestampGuard() async throws {
        defer { Wave2StubURLProtocol.Registry.shared.clear() }

        let dummyResp = HTTPURLResponse(
            url: URL(string: "https://www.youtube.com/youtubei/v1/browse")!,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!

        var postReq = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/browse")!)
        postReq.httpMethod = "POST"
        let getReq = URLRequest(url: URL(string: "https://www.youtube.com/sw.js_data")!)

        // Cross-origin & HTTP downgrade redirects are refused
        #expect(InnerTubeClient.allowedRedirectRequest(
            from: postReq,
            response: dummyResp,
            newRequest: URLRequest(url: URL(string: "https://accounts.google.com/ServiceLogin")!)
        ) == nil)
        #expect(InnerTubeClient.allowedRedirectRequest(
            from: getReq,
            response: dummyResp,
            newRequest: URLRequest(url: URL(string: "http://www.youtube.com/sw.js_data")!)
        ) == nil)
        #expect(InnerTubeClient.allowedRedirectRequest(
            from: postReq,
            response: dummyResp,
            newRequest: URLRequest(url: URL(string: "https://www.youtube.com/signin")!)
        ) == nil)

        // Same-origin HTTPS redirects on allowed paths succeed
        #expect(InnerTubeClient.allowedRedirectRequest(
            from: postReq,
            response: dummyResp,
            newRequest: URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/browse?prettyPrint=false")!)
        ) != nil)
        #expect(InnerTubeClient.allowedRedirectRequest(
            from: getReq,
            response: dummyResp,
            newRequest: URLRequest(url: URL(string: "https://www.youtube.com/sw.js_data?v=2")!)
        ) != nil)

        // Response URL validation rejects non-HTTPS and non-www.youtube.com
        #expect(InnerTubeClient.isValidInnerTubeResponseURL(URL(string: "https://www.youtube.com/youtubei/v1/browse")!) == true)
        #expect(InnerTubeClient.isValidInnerTubeResponseURL(URL(string: "http://www.youtube.com/youtubei/v1/browse")!) == false)
        #expect(InnerTubeClient.isValidInnerTubeResponseURL(URL(string: "https://consent.youtube.com/m")!) == false)

        // bootstrapClientContextIfStale retries when prior 200 lacked context values, then caches once extracted
        let swCallCount = Wave2StubURLProtocol.Box(0)
        Wave2StubURLProtocol.Registry.shared.configure { _ in
            let n = swCallCount.withLock { c -> Int in c += 1; return c }
            if n == 1 {
                return (nil, 200, [:], Data("<html>consent page without context</html>".utf8))
            }
            return (nil, 200, [:], Data(#"{"INNERTUBE_CLIENT_VERSION":"2.20261225.00.00"}"#.utf8))
        }

        let client = InnerTubeClient(session: Self.makeStubSession())
        await client.bootstrapClientContextIfStale(maxAge: 1800)
        #expect(swCallCount.withLock { $0 } == 1)

        // Must NOT consider bootstrap fresh after empty/HTML response
        await client.bootstrapClientContextIfStale(maxAge: 1800)
        #expect(swCallCount.withLock { $0 } == 2)

        // Now that INNERTUBE_CLIENT_VERSION was extracted, bootstrap IS fresh
        await client.bootstrapClientContextIfStale(maxAge: 1800)
        #expect(swCallCount.withLock { $0 } == 2)
    }

    // MARK: - P1-8: fetchAccountInfo throws on failed account_menu and propagates CancellationError

    @Test("P1-8: fetchAccountInfo does not mask account_menu failure behind cached topbar metadata and propagates CancellationError")
    func fetchAccountInfoThrowsOnFailureAndCancellationDespiteCachedTopbar() async throws {
        defer { Wave2StubURLProtocol.Registry.shared.clear() }

        let creds = AuthCredentials(cookieHeader: "SAPISID=acc_sapi", sapisid: "acc_sapi")
        let homeTopbarJSON = """
        {
          "items": [],
          "topbar": {
            "desktopTopbarRenderer": {
              "logo": { "topbarLogoRenderer": { "iconImage": { "iconType": "YOUTUBE_PREMIUM_LOGO" } } },
              "topbarButtons": [{
                "topbarMenuButtonRenderer": {
                  "avatar": { "thumbnails": [{ "url": "https://yt3.ggpht.com/cached_avatar.jpg", "width": 88, "height": 88 }] }
                }
              }]
            }
          }
        }
        """

        Wave2StubURLProtocol.Registry.shared.configure { req in
            if req.url?.path.contains("account_menu") == true {
                return (nil, 500, [:], Data("{}".utf8))
            }
            return (nil, 200, [:], Data(homeTopbarJSON.utf8))
        }

        let client = InnerTubeClient(credentials: creds, session: Self.makeStubSession())
        // Populate cachedTopbarPremium + cachedTopbarAvatarURL via fetchHome()
        _ = try await client.fetchHome()

        // Now fetchAccountInfo fails on account_menu (topbar isn't refetched since both cached) -> MUST throw!
        await #expect(throws: InnerTubeError.self) {
            _ = try await client.fetchAccountInfo()
        }

        // Cancelled fetchAccountInfo must propagate CancellationError even with cached topbar metadata
        let cancelledTask = Task {
            try await withTaskCancellationHandler {
                try await client.fetchAccountInfo()
            } onCancel: {}
        }
        cancelledTask.cancel()
        do {
            _ = try await cancelledTask.value
            Issue.record("Expected CancellationError")
        } catch {
            #expect(error is CancellationError)
        }
    }

    // MARK: - P1-5: Dynamic expiry, __Secure-/__Host- prefixes, empty path normalization, cookies.isEmpty merging

    @Test("P1-5: AuthCredentials filters expired cookies dynamically, enforces prefixes/HTTPS, normalizes empty path, and merges into empty cookies")
    func authCredentialsExpiryPrefixesAndEmptyCookieMerging() throws {
        let now = Date()
        let past = now.addingTimeInterval(-30)
        let future = now.addingTimeInterval(3600)

        // 1. Empty path normalizes to "/"
        let emptyPathCookie = AuthCookie(name: "SID", value: "v", domain: ".youtube.com", path: "")
        #expect(emptyPathCookie.path == "/")

        // 2. Dynamic expiry filtering for sapisid*, isAuthenticated, cacheNamespace, and authorizationHeader
        let expiringCreds = AuthCredentials(
            cookieHeader: "SAPISID=live_secret",
            sapisid: "live_secret",
            cookies: [
                AuthCookie(name: "SAPISID", value: "live_secret", domain: ".youtube.com", path: "/", isSecure: true, expiresDate: past)
            ]
        )
        #expect(expiringCreds.isAuthenticated(at: now) == false)
        #expect(expiringCreds.isAuthenticated == false)
        #expect(expiringCreds.sapisid == nil)
        #expect(expiringCreds.cacheNamespace == nil)
        #expect(SAPISIDHasher.authorizationHeader(credentials: expiringCreds) == nil)
        #expect(expiringCreds.isAuthenticated(at: past.addingTimeInterval(-10)) == true)

        // 3. mergingResponseCookies works when cookies.isEmpty (seeds from cookieHeader and merges/deletes)
        let headerOnlyCreds = AuthCredentials(
            cookieHeader: "SAPISID=seed_sapi; PREF=tz=UTC",
            sapisid: "seed_sapi"
        )
        let httpsURL = URL(string: "https://www.youtube.com/youtubei/v1/browse")!
        let httpURL = URL(string: "http://www.youtube.com/youtubei/v1/browse")!

        let newCookie = try #require(HTTPCookie(properties: [
            .domain: ".youtube.com",
            .path: "/",
            .name: "__Secure-1PSIDTS",
            .value: "ts_value",
            .secure: "TRUE",
            .expires: future
        ]))
        let mergedFromEmpty = headerOnlyCreds.mergingResponseCookies([newCookie], for: httpsURL, now: now)
        #expect(mergedFromEmpty.isAuthenticated == true)
        #expect(mergedFromEmpty.sapisid == "seed_sapi")
        #expect(mergedFromEmpty.cookieHeader.contains("__Secure-1PSIDTS=ts_value"))
        #expect(mergedFromEmpty.cookieHeader.contains("SAPISID=seed_sapi"))

        // 4. Reject Secure cookie over HTTP, invalid __Secure- (not Secure), and invalid __Host- (domain cookie or non-root path)
        let insecureSecurePrefix = try #require(HTTPCookie(properties: [
            .domain: ".youtube.com",
            .path: "/",
            .name: "__Secure-BAD",
            .value: "nope"
        ]))
        let domainHostPrefix = try #require(HTTPCookie(properties: [
            .domain: ".youtube.com",
            .path: "/",
            .name: "__Host-BAD_DOM",
            .value: "nope",
            .secure: "TRUE"
        ]))
        let subpathHostPrefix = try #require(HTTPCookie(properties: [
            .domain: "www.youtube.com",
            .path: "/youtubei",
            .name: "__Host-BAD_PATH",
            .value: "nope",
            .secure: "TRUE"
        ]))
        let validHostPrefix = try #require(HTTPCookie(properties: [
            .domain: "www.youtube.com",
            .path: "/",
            .name: "__Host-OK",
            .value: "yes",
            .secure: "TRUE"
        ]))

        let overHTTP = mergedFromEmpty.mergingResponseCookies([validHostPrefix], for: httpURL, now: now)
        #expect(!overHTTP.cookieHeader.contains("__Host-OK"))

        let overHTTPS = mergedFromEmpty.mergingResponseCookies(
            [insecureSecurePrefix, domainHostPrefix, subpathHostPrefix, validHostPrefix],
            for: httpsURL,
            now: now
        )
        #expect(!overHTTPS.cookieHeader.contains("__Secure-BAD"))
        #expect(!overHTTPS.cookieHeader.contains("__Host-BAD_DOM"))
        #expect(!overHTTPS.cookieHeader.contains("__Host-BAD_PATH"))
        #expect(overHTTPS.cookieHeader.contains("__Host-OK=yes"))

        // 5. Prunes already-expired cookies on merge
        let withExpired = AuthCredentials(
            cookieHeader: "SAPISID=seed_sapi",
            sapisid: "seed_sapi",
            cookies: [
                AuthCookie(name: "SAPISID", value: "seed_sapi", domain: ".youtube.com", path: "/", isSecure: true, expiresDate: future),
                AuthCookie(name: "STALE", value: "old", domain: ".youtube.com", path: "/", isSecure: true, expiresDate: past)
            ]
        )
        let pruned = withExpired.mergingResponseCookies([validHostPrefix], for: httpsURL, now: now)
        #expect(!pruned.cookies.contains(where: { $0.name == "STALE" }))
    }

    // MARK: - P1-3 & P1-4: ThumbnailPipeline off-actor I/O & demand retry after aborted prefetch

    @Test("P1-3 & P1-4: Demand request retries cleanly after joining an aborted prefetch and clears inFlight before completion")
    func thumbnailPipelineDemandRetriesAfterAbortedPrefetch() async throws {
        defer { Wave2StubURLProtocol.Registry.shared.clear() }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-p1-thumb-wave2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pngData = try Self.makePNGData(width: 96, height: 96)
        let url = URL(string: "https://wave2.thumbs.test/\(UUID().uuidString)/img.png")!

        let firstRespond = Wave2StubURLProtocol.Box<(@Sendable (URL?, Int, [String: String], Data) -> Void)?>(nil)
        let callCount = Wave2StubURLProtocol.Box(0)

        Wave2StubURLProtocol.Registry.shared.configureAsync { _, respond in
            let n = callCount.withLock { c -> Int in c += 1; return c }
            if n == 1 {
                firstRespond.withLock { $0 = respond }
                return
            }
            respond(nil, 200, ["Content-Type": "image/png"], pngData)
        }

        let pipeline = ThumbnailPipeline(
            session: Self.makeStubSession(),
            diskDirectory: tempDir,
            maxDiskBytes: 2 * 1024 * 1024
        )

        // Start a prefetch and wait until its download is in flight
        await pipeline.prefetch(urls: [url], maxPixelSize: 64)
        for _ in 0..<200 where firstRespond.withLock({ $0 == nil }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(firstRespond.withLock { $0 != nil })

        // Simulate the prefetch failing (e.g. aborted/503) while a visible demand joins it
        let demandTask = Task {
            await pipeline.image(for: url, maxPixelSize: 64)
        }
        try await Task.sleep(for: .milliseconds(15))
        firstRespond.withLock { $0 }?(nil, 503, [:], Data())

        // Demand request must retry cleanly (second fetch returns 200) instead of sticking on nil!
        let image = await demandTask.value
        #expect(image != nil)
        #expect(callCount.withLock { $0 } == 2)
        #expect(await pipeline.diskCacheUsage() == pngData.count)
        let trimmed = await pipeline.trimDiskCacheIfNeeded()
        #expect(trimmed == pngData.count)
    }

    // MARK: - SubscriptionPage.isComplete (#22)

    @Test("parseSubscriptionPage sets isComplete=true only for complete non-paginated primary FEchannels response")
    func parseSubscriptionPageCompleteness() {
        let guideOnly = Data(#"""
        {"items":[{"guideSubscriptionsSectionRenderer":{"items":[
          {"guideEntryRenderer":{"formattedTitle":{"simpleText":"Guide Chan"},"navigationEndpoint":{"browseEndpoint":{"browseId":"UC_G1"}}}}
        ]}}]}
        """#.utf8)
        let guidePage = InnerTubeParsers.parseSubscriptionPage(guideData: guideOnly, channelsBrowseData: nil)
        #expect(guidePage.isComplete == false)
        #expect(guidePage.channels.map(\.id) == ["UC_G1"])

        let completeBrowse = Data(#"""
        {"contents":{"twoColumnBrowseResultsRenderer":{"tabs":[{"tabRenderer":{"selected":true,"content":{
          "sectionListRenderer":{"contents":[{"itemSectionRenderer":{"contents":[
            {"shelfRenderer":{"content":{"expandedShelfContentsRenderer":{"items":[
              {"channelRenderer":{"channelId":"UC_C1","title":{"simpleText":"Complete One"},
                "subscribeButton":{"subscribeButtonRenderer":{"channelId":"UC_C1","subscribed":true}}}}
            ]}}}}
          ]}}]}
        }}}]}}}
        """#.utf8)
        let completePage = InnerTubeParsers.parseSubscriptionPage(guideData: nil, channelsBrowseData: completeBrowse)
        #expect(completePage.isComplete == true)
        #expect(completePage.channels.map(\.id) == ["UC_C1"])

        let paginatedBrowse = Data(#"""
        {"contents":{"twoColumnBrowseResultsRenderer":{"tabs":[{"tabRenderer":{"selected":true,"content":{
          "sectionListRenderer":{"contents":[
            {"itemSectionRenderer":{"contents":[
              {"channelRenderer":{"channelId":"UC_P1","title":{"simpleText":"Page One"}}}
            ]}},
            {"continuationItemRenderer":{"continuationEndpoint":{"continuationCommand":{"token":"MORE_SUBS"}}}}
          ]}
        }}}]}}}
        """#.utf8)
        let paginatedPage = InnerTubeParsers.parseSubscriptionPage(guideData: nil, channelsBrowseData: paginatedBrowse)
        #expect(paginatedPage.isComplete == false)
        #expect(paginatedPage.channels.map(\.id) == ["UC_P1"])

        let errorBrowse = Data(#"""
        {"alerts":[{"alertRenderer":{"type":"ERROR"}}],"contents":{"sectionListRenderer":{"contents":[]}}}
        """#.utf8)
        let errorPage = InnerTubeParsers.parseSubscriptionPage(guideData: nil, channelsBrowseData: errorBrowse)
        #expect(errorPage.isComplete == false)
    }

    // MARK: - Verifier regression tests (owned session generation & URLSession cancellation propagation)

    @Test("P1-6 regression: updateCredentials invalidates owned URLSession so subsequent 3xx redirect Set-Cookie applies under the new generation")
    func ownedSessionRecreatesOnCredentialGenerationChangeForRedirectCookies() async throws {
        let client = InnerTubeClient()

        // Step 1: Materialize owned session at generation 0 (unauthenticated)
        let initial = try #require(await client.activeOwnedSessionForTesting())
        #expect(initial.generation == 0)

        // Step 2: Sign in -> bumps credentialGeneration to 1 and invalidates previous owned session
        let acctA = AuthCredentials(
            cookieHeader: "SAPISID=sapiA; SIDCC=old_cc",
            sapisid: "sapiA",
            cookies: [
                AuthCookie(name: "SAPISID", value: "sapiA", domain: ".youtube.com", path: "/", isSecure: true),
                AuthCookie(name: "SIDCC", value: "old_cc", domain: ".youtube.com", path: "/", isSecure: true)
            ]
        )
        await client.updateCredentials(acctA)
        #expect(await client.currentOwnedSessionGenerationForTesting == nil)

        // Step 3: New owned session binds to generation 1; redirect delegate merges Set-Cookie cleanly
        let next = try #require(await client.activeOwnedSessionForTesting())
        #expect(next.generation == 1)
        #expect(next.session !== initial.session)

        let delegate = try #require(next.session.delegate as? URLSessionTaskDelegate)
        let url = URL(string: "https://www.youtube.com/sw.js_data")!
        let dummyTask = next.session.dataTask(with: URLRequest(url: url))
        let redirectResponse = HTTPURLResponse(
            url: url,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Set-Cookie": "SIDCC=redirect_rotated; Domain=.youtube.com; Path=/; Secure"]
        )!
        let targetReq = URLRequest(url: URL(string: "https://www.youtube.com/sw.js_data?v=2")!)

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            delegate.urlSession?(
                next.session,
                task: dummyTask,
                willPerformHTTPRedirection: redirectResponse,
                newRequest: targetReq
            ) { allowedReq in
                #expect(allowedReq?.url == targetReq.url)
                cont.resume()
            }
        }
        dummyTask.cancel()

        // Wait briefly for delegate's actor hop to apply the cookie
        let browseURL = URL(string: "https://www.youtube.com/youtubei/v1/browse")!
        for _ in 0..<100 {
            if await client.currentCookieHeaderForTesting(for: browseURL).contains("SIDCC=redirect_rotated") {
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await client.currentCookieHeaderForTesting(for: browseURL).contains("SIDCC=redirect_rotated"))
    }

    @Test("P1-3 regression: ThumbnailPipeline.clearAll cancels in-flight URLSession downloads immediately")
    func thumbnailPipelineClearAllCancelsUnderlyingURLSessionDownload() async throws {
        defer { Wave2StubURLProtocol.Registry.shared.clear() }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-p1-thumb-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let url = URL(string: "https://wave2.thumbs.test/\(UUID().uuidString)/slow.png")!
        let started = Wave2StubURLProtocol.Box(false)
        Wave2StubURLProtocol.Registry.shared.configureAsync { _, _ in
            // Intentionally hold request open until cancelled
            started.withLock { $0 = true }
        }

        let pipeline = ThumbnailPipeline(
            session: Self.makeStubSession(),
            diskDirectory: tempDir,
            maxDiskBytes: 1024 * 1024
        )
        let loadTask = Task {
            await pipeline.image(for: url, maxPixelSize: 64)
        }
        for _ in 0..<200 where !started.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(started.withLock { $0 })

        await pipeline.clearAll()

        for _ in 0..<200 where Wave2StubURLProtocol.Registry.shared.stopLoadingCalls() == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(Wave2StubURLProtocol.Registry.shared.stopLoadingCalls() >= 1)
        let img = await loadTask.value
        #expect(img == nil)
    }
}
