import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import VelaCore

private final class P0RevocationURLProtocol: URLProtocol {
    final class State: @unchecked Sendable {
        static let shared = State()
        private let lock = NSLock()
        private var handler: ((URLRequest) -> (statusCode: Int, headers: [String: String], data: Data))?
        private var recordedRequests: [URLRequest] = []

        func configure(_ handler: @escaping (URLRequest) -> (statusCode: Int, headers: [String: String], data: Data)) {
            lock.withLock {
                self.handler = handler
                self.recordedRequests = []
            }
        }

        func clear() {
            lock.withLock {
                self.handler = nil
                self.recordedRequests = []
            }
        }

        func recordAndHandle(_ request: URLRequest) -> (statusCode: Int, headers: [String: String], data: Data)? {
            lock.withLock {
                recordedRequests.append(request)
                return handler?(request)
            }
        }

        func requests() -> [URLRequest] {
            lock.withLock { recordedRequests }
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "www.youtube.com"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, let result = State.shared.recordAndHandle(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        var headers = result.headers
        if headers["Content-Type"] == nil {
            headers["Content-Type"] = "application/json"
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: result.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: result.data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class P0ThumbnailPolicyURLProtocol: URLProtocol {
    final class State: @unchecked Sendable {
        static let shared = State()
        private let lock = NSLock()
        private var payloads: [URL: Data] = [:]
        private var observedRequests: [URL: [URLRequest]] = [:]

        func register(url: URL, data: Data) {
            lock.withLock {
                payloads[url] = data
                observedRequests[url] = []
            }
        }

        func clear(url: URL) {
            lock.withLock {
                payloads.removeValue(forKey: url)
                observedRequests.removeValue(forKey: url)
            }
        }

        func handle(_ request: URLRequest) -> Data? {
            guard let url = request.url else { return nil }
            return lock.withLock {
                observedRequests[url, default: []].append(request)
                return payloads[url]
            }
        }

        func requests(for url: URL) -> [URLRequest] {
            lock.withLock { observedRequests[url, default: []] }
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "p0-thumbs.vela.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, let data = State.shared.handle(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": "image/png",
                "Cache-Control": "public, max-age=86400"
            ]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .allowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("P0 Security and Core Fixes", .serialized)
struct P0SecurityAndCoreFixTests {
    private static func makePNGData(width: Int = 32, height: Int = 32) throws -> Data {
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
            throw NSError(domain: "P0SecurityAndCoreFixTests", code: 1)
        }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else {
            throw NSError(domain: "P0SecurityAndCoreFixTests", code: 2)
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "P0SecurityAndCoreFixTests", code: 3)
        }
        return data as Data
    }

    @Test("P0 #3: VideoItem.watchURL safely encodes malformed video IDs without crashing or injecting query params")
    func videoItemWatchURLSafeConstruction() throws {
        let valid = VideoItem(id: "dQw4w9WgXcQ", title: "Valid", channelName: "Chan")
        #expect(valid.watchURL.absoluteString == "https://www.youtube.com/watch?v=dQw4w9WgXcQ")

        let adversarialIDs = [
            "",
            "has spaces here",
            "../../evil?foo=1&bar=2#frag",
            "abc&list=PLinjected&t=99",
            "<script>alert(1)</script>",
            "line1\nline2",
            "emoji-🚀-id"
        ]

        for rawID in adversarialIDs {
            let item = VideoItem(id: rawID, title: "Test", channelName: "Chan")
            let url = item.watchURL
            let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
            #expect(components.scheme == "https")
            #expect(components.host == "www.youtube.com")
            #expect(components.path == "/watch")
            #expect(components.fragment == nil)
            let queryItems = components.queryItems ?? []
            #expect(queryItems.count == 1)
            #expect(queryItems.first?.name == "v")
            #expect(queryItems.first?.value == rawID)
        }
    }

    @Test("P0 #5: SAPISIDHasher returns nil when credentials are unauthenticated even if sapisid1p lingers")
    func sapisidHasherRequiresAuthenticatedCredentials() {
        let lingering1POnly = AuthCredentials(
            cookieHeader: "SID=stale_sid; __Secure-1PAPISID=leftover_1p",
            sapisid: nil,
            sapisid1p: "leftover_1p",
            sapisid3p: nil,
            visitorData: "stale-visitor"
        )
        #expect(lingering1POnly.isAuthenticated == false)
        #expect(SAPISIDHasher.authorizationHeader(credentials: lingering1POnly) == nil)

        let authenticated3P = AuthCredentials(
            cookieHeader: "__Secure-1PAPISID=one; __Secure-3PAPISID=three",
            sapisid: nil,
            sapisid1p: "one",
            sapisid3p: "three"
        )
        #expect(authenticated3P.isAuthenticated == true)
        let header = SAPISIDHasher.authorizationHeader(credentials: authenticated3P, timestamp: 1_710_000_000)
        #expect(header != nil)
        #expect(header?.contains("SAPISIDHASH 1710000000_") == true)
        #expect(header?.contains("SAPISID1PHASH 1710000000_") == true)
        #expect(header?.contains("SAPISID3PHASH 1710000000_") == true)
    }

    @Test("P0 #5: InnerTubeClient synchronously clears credentials and auth headers upon server session revocation")
    func innerTubeClientSynchronouslyWipesCredentialsOnRevocation() async throws {
        defer { P0RevocationURLProtocol.State.shared.clear() }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [P0RevocationURLProtocol.self]
        let session = URLSession(configuration: config)

        let cookies = [
            AuthCookie(name: "SAPISID", value: "active_sapi", domain: ".youtube.com", path: "/", isSecure: true),
            AuthCookie(name: "__Secure-1PAPISID", value: "active_1p", domain: ".youtube.com", path: "/", isSecure: true),
            AuthCookie(name: "SID", value: "sensitive_sid", domain: ".youtube.com", path: "/", isSecure: true),
            AuthCookie(name: "HSID", value: "sensitive_hsid", domain: ".youtube.com", path: "/", isSecure: true),
            AuthCookie(name: "VISITOR_INFO1_LIVE", value: "acct_visitor", domain: ".youtube.com", path: "/", isSecure: true)
        ]
        let initialCredentials = AuthCredentials(
            cookieHeader: "SAPISID=active_sapi; __Secure-1PAPISID=active_1p; SID=sensitive_sid; HSID=sensitive_hsid",
            sapisid: "active_sapi",
            sapisid1p: "active_1p",
            sapisid3p: nil,
            visitorData: "acct_visitor",
            cookies: cookies
        )
        let expectedNamespace = try #require(initialCredentials.cacheNamespace)

        actor ExpiryGate {
            private var capturedNamespace: String?
            private var releaseContinuation: CheckedContinuation<Void, Never>?
            private var released = false

            func onExpired(_ namespace: String?) async {
                capturedNamespace = namespace
                if !released {
                    await withCheckedContinuation { continuation in
                        releaseContinuation = continuation
                    }
                }
            }

            func release() {
                released = true
                releaseContinuation?.resume()
                releaseContinuation = nil
            }

            func namespace() -> String? { capturedNamespace }
        }

        let gate = ExpiryGate()
        let callCounter = NSLock()
        var callCount = 0

        P0RevocationURLProtocol.State.shared.configure { _ in
            let currentCall = callCounter.withLock { () -> Int in
                callCount += 1
                return callCount
            }
            if currentCall == 1 {
                // Server revokes SAPISID while leaving SID, HSID, and __Secure-1PAPISID untouched.
                return (
                    200,
                    ["Set-Cookie": "SAPISID=; Max-Age=0; Domain=.youtube.com; Path=/; Secure"],
                    Data("{\"items\":[]}".utf8)
                )
            }
            return (200, [:], Data("{\"items\":[]}".utf8))
        }

        let client = InnerTubeClient(
            credentials: initialCredentials,
            session: session,
            onSessionExpired: { namespace in
                await gate.onExpired(namespace)
            }
        )

        // Request 1 triggers server revocation.
        _ = try await client.fetchHome()

        // Request 2 fires immediately BEFORE onSessionExpired completes.
        // Credentials, residual SID/HSID cookies, Authorization header, and visitorData must already be wiped.
        _ = try await client.fetchHome()

        let requests = P0RevocationURLProtocol.State.shared.requests()
        #expect(requests.count == 2)
        #expect(requests[0].value(forHTTPHeaderField: "Cookie")?.contains("SAPISID=active_sapi") == true)
        #expect(requests[0].value(forHTTPHeaderField: "Authorization")?.contains("SAPISIDHASH") == true)

        let secondCookie = requests[1].value(forHTTPHeaderField: "Cookie") ?? ""
        #expect(secondCookie.isEmpty)
        #expect(!secondCookie.contains("sensitive_sid"))
        #expect(!secondCookie.contains("sensitive_hsid"))
        #expect(!secondCookie.contains("active_1p"))
        #expect(requests[1].value(forHTTPHeaderField: "Authorization") == nil)
        #expect(requests[1].value(forHTTPHeaderField: "X-Goog-Visitor-Id") == nil)

        await gate.release()
        for _ in 0..<40 where await gate.namespace() == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await gate.namespace() == expectedNamespace)
    }

    @Test("P0 #6: ThumbnailPipeline uses ephemeral non-caching session and reloadIgnoringLocalCacheData")
    func thumbnailPipelinePreventsURLCacheAndCookieLeaks() async throws {
        let defaultConfig = ThumbnailPipeline.makeDefaultSessionConfiguration()
        #expect(defaultConfig.urlCache == nil)
        #expect(defaultConfig.httpShouldSetCookies == false)
        #expect(defaultConfig.httpCookieStorage == nil)
        #expect(defaultConfig.timeoutIntervalForResource == 30)
        #expect(defaultConfig.requestCachePolicy == .reloadIgnoringLocalCacheData)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-p0-thumb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let url = URL(string: "https://p0-thumbs.vela.test/\(UUID().uuidString)/private-avatar.png")!
        let pngData = try Self.makePNGData()
        P0ThumbnailPolicyURLProtocol.State.shared.register(url: url, data: pngData)
        defer { P0ThumbnailPolicyURLProtocol.State.shared.clear(url: url) }

        // Even if an injected session has a populated URLCache, ThumbnailPipeline must bypass it
        // after clearAll() because requests use .reloadIgnoringLocalCacheData.
        let urlCache = URLCache(memoryCapacity: 4 * 1024 * 1024, diskCapacity: 0)
        let cachedResp = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "image/png", "Cache-Control": "public, max-age=86400"]
        )!
        urlCache.storeCachedResponse(
            CachedURLResponse(response: cachedResp, data: pngData),
            for: URLRequest(url: url)
        )

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.urlCache = urlCache
        sessionConfig.protocolClasses = [P0ThumbnailPolicyURLProtocol.self]
        let pipeline = ThumbnailPipeline(
            session: URLSession(configuration: sessionConfig),
            diskDirectory: tempDir,
            maxDiskBytes: 2 * 1024 * 1024,
            trimWriteInterval: 1
        )

        let first = await pipeline.image(for: url, maxPixelSize: 64)
        #expect(first != nil)

        await pipeline.clearAll()

        let second = await pipeline.image(for: url, maxPixelSize: 64)
        #expect(second != nil)

        let recorded = P0ThumbnailPolicyURLProtocol.State.shared.requests(for: url)
        #expect(recorded.count == 2)
        for req in recorded {
            #expect(req.cachePolicy == .reloadIgnoringLocalCacheData)
        }
    }
}
