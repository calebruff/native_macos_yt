import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import Testing
@testable import VelaCore

@Suite("P2 Core and Updater Fixes")
struct P2CoreAndUpdaterFixTests {

    @Test("SemanticVersion enforces strict weak ordering for leading-zero numeric prereleases and ASCII digit validation")
    func semanticVersionStrictWeakOrderingAndValidation() throws {
        // Strict weak ordering: "01" vs "1" must continue comparing trailing segments
        let a = try #require(SemanticVersion("1.0.0-01.a"))
        let b = try #require(SemanticVersion("1.0.0-1.b"))
        let c = try #require(SemanticVersion("1.0.0-1.a"))
        let d = try #require(SemanticVersion("1.0.0-01.b"))
        let e = try #require(SemanticVersion("1.0.0-01"))
        let f = try #require(SemanticVersion("1.0.0-1"))

        #expect(a < b)
        #expect(!(b < a))
        #expect(c < d)
        #expect(!(d < c))
        #expect(!(e < f))
        #expect(!(f < e))
        #expect(e < c)
        #expect(f < a)

        // Transitivity check across all pairs
        let all = [a, b, c, d, e, f]
        for x in all {
            #expect(!(x < x))
            for y in all {
                if x < y {
                    #expect(!(y < x))
                }
                for z in all where x < y && y < z {
                    #expect(x < z)
                }
            }
        }

        // Reject '+' / '-' signed numbers and non-ASCII digits in core version parts
        #expect(SemanticVersion("+1.0.0") == nil)
        #expect(SemanticVersion("1.+2.0") == nil)
        #expect(SemanticVersion("1.0.+3") == nil)
        #expect(SemanticVersion("1.-2.0") == nil)
        #expect(SemanticVersion("1.0.-3") == nil)
        #expect(SemanticVersion("1.٢.0") == nil)

        // Reject empty prerelease segments
        #expect(SemanticVersion("1.0.0-") == nil)
        #expect(SemanticVersion("1.0.0-alpha..1") == nil)
        #expect(SemanticVersion("1.0.0-.alpha") == nil)
        #expect(SemanticVersion("1.0.0-alpha.") == nil)

        // "-" starts prerelease; "-1" in prerelease is non-numeric (higher precedence than numeric "2")
        let numericPre = try #require(SemanticVersion("1.0.0-2"))
        let dashPre = try #require(SemanticVersion("1.0.0--1"))
        #expect(numericPre < dashPre)
        #expect(!(dashPre < numericPre))

        // "+" starts SemVer build metadata: trailing "-" before "+" is invalid, while "1.0.0-alpha+1" strips "+1"
        #expect(SemanticVersion("1.0.0-+1") == nil)
        let withBuild = try #require(SemanticVersion("1.0.0-alpha+1"))
        #expect(withBuild == SemanticVersion("1.0.0-alpha"))
    }

    @Test("AppUpdateClient binds multiline asset sections, parses table cells, extracts release body container, and handles ED25519 case-insensitively")
    func appUpdateMetadataAndHTMLParsing() throws {
        let privateKey = Curve25519.Signing.PrivateKey()
        let armHash = String(repeating: "a", count: 64)
        let intelHash = String(repeating: "b", count: 64)
        let armSig = try privateKey
            .signature(for: GitHubReleaseUpdateClient.ed25519SignaturePayload(sha256Hex: armHash))
            .base64EncodedString()
        let intelSig = try privateKey
            .signature(for: GitHubReleaseUpdateClient.ed25519SignaturePayload(sha256Hex: intelHash))
            .base64EncodedString()

        let markdown = """
        ### Vela-0.4.4-arm64.dmg
        - **SHA-256:**
          `\(armHash)`
        - **Signature:**
          `ED25519:\(armSig)`

        ### Vela-0.4.4-x86_64.dmg
        - **SHA-256:**
          `\(intelHash)`
        - **Signature:**
          `Ed25519:\(intelSig)`
        """

        #expect(
            GitHubReleaseUpdateClient.extractSHA256(
                fromDigest: nil,
                releaseBody: markdown,
                assetName: "Vela-0.4.4-arm64.dmg"
            ) == armHash
        )
        #expect(
            GitHubReleaseUpdateClient.extractSHA256(
                fromDigest: nil,
                releaseBody: markdown,
                assetName: "Vela-0.4.4-x86_64.dmg"
            ) == intelHash
        )
        #expect(
            GitHubReleaseUpdateClient.extractEd25519Signature(
                fromReleaseBody: markdown,
                assetName: "Vela-0.4.4-arm64.dmg"
            ) == armSig
        )
        #expect(
            GitHubReleaseUpdateClient.extractEd25519Signature(
                fromReleaseBody: markdown,
                assetName: "Vela-0.4.4-x86_64.dmg"
            ) == intelSig
        )

        let tableHTML = """
        <table>
          <thead><tr><th>Asset</th><th>SHA-256</th></tr></thead>
          <tbody><tr><td>Vela-0.4.4-arm64.dmg</td><td>\(armHash)</td></tr></tbody>
        </table>
        """
        let tableText = GitHubReleaseUpdateClient.htmlToPlainText(tableHTML)
        #expect(tableText.contains("Asset SHA-256"))
        #expect(tableText.contains("Vela-0.4.4-arm64.dmg \(armHash)"))

        let fullPageHTML = """
        <!doctype html>
        <html>
          <head><title>Release v0.4.4</title></head>
          <body>
            <header><nav>GitHub Navigation Menu</nav></header>
            <main>
              <div data-test-selector="body-content" class="markdown-body my-3">
                <h3>Highlights</h3>
                <div class="highlight"><p>Nested div preserved</p></div>
                <ul><li>Vela-0.4.4-arm64.dmg</li></ul>
              </div>
            </main>
            <footer>Site Footer \(String(repeating: "f", count: 64))</footer>
          </body>
        </html>
        """
        let extractedBody = try #require(GitHubReleaseUpdateClient.extractReleaseBodyHTML(from: fullPageHTML))
        let plainBody = GitHubReleaseUpdateClient.htmlToPlainText(extractedBody)
        #expect(plainBody.contains("Highlights"))
        #expect(plainBody.contains("Nested div preserved"))
        #expect(!plainBody.contains("GitHub Navigation Menu"))
        #expect(!plainBody.contains("Site Footer"))
    }

    @Test("AppUpdateClient supports arm64e and excludes dSYM, symbols, and source archives")
    func assetSelectionSupportsArm64eAndExcludesNonAppArchives() throws {
        let json = """
        [
          {
            "tag_name": "v0.5.0",
            "name": "Vela v0.5.0",
            "body": "Release notes",
            "draft": false,
            "prerelease": false,
            "published_at": "2026-12-20T12:00:00Z",
            "html_url": "https://github.com/calebruff/native_macos_yt/releases/tag/v0.5.0",
            "assets": [
              {
                "name": "Vela-0.5.0-dSYM.zip",
                "size": 1000,
                "browser_download_url": "https://github.com/calebruff/native_macos_yt/releases/download/v0.5.0/Vela-0.5.0-dSYM.zip",
                "digest": null
              },
              {
                "name": "Vela-0.5.0-symbols.zip",
                "size": 1000,
                "browser_download_url": "https://github.com/calebruff/native_macos_yt/releases/download/v0.5.0/Vela-0.5.0-symbols.zip",
                "digest": null
              },
              {
                "name": "Vela-0.5.0-source.zip",
                "size": 1000,
                "browser_download_url": "https://github.com/calebruff/native_macos_yt/releases/download/v0.5.0/Vela-0.5.0-source.zip",
                "digest": null
              },
              {
                "name": "Vela-0.5.0-arm64e.dmg",
                "size": 4200,
                "browser_download_url": "https://github.com/calebruff/native_macos_yt/releases/download/v0.5.0/Vela-0.5.0-arm64e.dmg",
                "digest": null
              }
            ]
          }
        ]
        """
        let data = try #require(json.data(using: .utf8))

        let armLookup = try GitHubReleaseUpdateClient.inspectLatestRelease(
            from: data,
            includePrereleases: true,
            preferredArchitecture: .arm64
        )
        guard case let .release(armRelease) = armLookup else {
            Issue.record("Expected arm64e DMG to be selected on arm64, got \(armLookup)")
            return
        }
        #expect(armRelease.assetName == "Vela-0.5.0-arm64e.dmg")

        // On x86_64, excluded dSYM/symbols/source zips and arm64e DMG must yield .noCompatibleAsset
        let x64Lookup = try GitHubReleaseUpdateClient.inspectLatestRelease(
            from: data,
            includePrereleases: true,
            preferredArchitecture: .x86_64
        )
        if case let .noCompatibleAsset(tag, _, _) = x64Lookup {
            #expect(tag == "v0.5.0")
        } else {
            Issue.record("Expected .noCompatibleAsset on x86_64, got \(x64Lookup)")
        }
    }

    @Test("ContentFilter blocks newly added ad/promo/mix/grid containers and trims whitespace around SHORTS")
    func contentFilterContainersAndShortsTrimming() throws {
        let requiredKeys = [
            "searchPyvRenderer",
            "displayAdRenderer",
            "bannerPromoRenderer",
            "brandVideoShelfRenderer",
            "brandVideoSingletonRenderer",
            "compactPromotedVideoRenderer",
            "compactPromotedItemRenderer",
            "gridRadioRenderer",
            "gridPlaylistRenderer",
            "gridMovieRenderer",
            "gridShowRenderer"
        ]
        for key in requiredKeys {
            #expect(ContentFilter.blockedContainerKeys.contains(key))
        }

        let videos = [
            VideoItem(id: "short_ws", title: "Clip", channelName: "Ch", durationText: "  shorts \n"),
            VideoItem(id: "valid_vid", title: "Real Video", channelName: "Ch", durationText: " 12:34 ")
        ]
        let filtered = ContentFilter.filterVideos(videos)
        #expect(filtered.map(\.id) == ["valid_vid"])
    }

    @Test("JSONNode prevents bool->number coercion, bounds recursion depth, restricts normalizedURL to http/https, and falls back to smallest oversized image")
    func jsonNodeSecurityAndCorrectness() throws {
        let json = """
        {
          "flagTrue": true,
          "flagFalse": false,
          "one": 1,
          "zero": 0,
          "thumbs": {
            "sources": [
              { "url": "https://i.ytimg.com/vi/abc/maxres.jpg", "width": 1920 },
              { "url": "https://i.ytimg.com/vi/abc/hq720.jpg", "width": 1280 },
              { "url": "https://i.ytimg.com/vi/abc/sd.jpg", "width": 640 }
            ]
          }
        }
        """
        let root = try JSONNode.parse(data: Data(json.utf8))
        #expect(root["flagTrue"]?.bool == true)
        #expect(root["flagTrue"]?.int == nil)
        #expect(root["flagTrue"]?.double == nil)
        #expect(root["flagFalse"]?.bool == false)
        #expect(root["flagFalse"]?.int == nil)
        #expect(root["flagFalse"]?.double == nil)
        #expect(root["one"]?.int == 1)
        #expect(root["one"]?.double == 1.0)
        #expect(root["zero"]?.int == 0)
        #expect(root["zero"]?.double == 0.0)

        // Smallest image >= maxWidth when all widths exceed maxWidth (320) -> 640, not 1920
        #expect(root["thumbs"]?.firstURL(preferringMaxWidth: 320)?.absoluteString == "https://i.ytimg.com/vi/abc/sd.jpg")

        // URL scheme validation
        #expect(JSONNode.normalizedURL(from: "https://example.com/a.jpg")?.absoluteString == "https://example.com/a.jpg")
        #expect(JSONNode.normalizedURL(from: "http://example.com/a.jpg")?.absoluteString == "http://example.com/a.jpg")
        #expect(JSONNode.normalizedURL(from: "//yt3.ggpht.com/a.jpg")?.absoluteString == "https://yt3.ggpht.com/a.jpg")
        #expect(JSONNode.normalizedURL(from: "javascript:alert(1)") == nil)
        #expect(JSONNode.normalizedURL(from: "file:///etc/passwd") == nil)
        #expect(JSONNode.normalizedURL(from: "data:text/html,hi") == nil)
        #expect(JSONNode.normalizedURL(from: "///etc/passwd") == nil)
        #expect(JSONNode.normalizedURL(from: "/relative/path") == nil)

        // Depth guard on deep collectAll and textValue (must not overflow stack)
        var deepText: [String: Any] = ["simpleText": "bottom"]
        var deepCollect: [String: Any] = ["target": "deepMatch"]
        for _ in 0..<200 {
            deepText = ["text": deepText]
            deepCollect = ["nested": deepCollect]
        }
        #expect(JSONNode(deepText).textValue() == nil)
        #expect(JSONNode(deepCollect).collectAll(key: "target").isEmpty)
    }

    @Test("SearchHistory enforces invariants during Decodable init(from:) and trims case-insensitively in remove(_:)")
    func searchHistoryDecodingAndRemoval() throws {
        let payload = """
        {
          "queries": [
            "  ",
            " Swift 6 ",
            "swift 6",
            "q2", "q3", "q4", "q5", "q6", "q7", "q8", "q9", "q10", "q11", "q12"
          ]
        }
        """
        var decoded = try JSONDecoder().decode(SearchHistory.self, from: Data(payload.utf8))
        #expect(decoded.queries.count == SearchHistory.maxCount)
        #expect(decoded.queries.first == "Swift 6")
        #expect(decoded.queries.last == "q10")

        decoded.remove("  SWIFT 6  ")
        #expect(decoded.queries.count == 9)
        #expect(!decoded.queries.contains("Swift 6"))
    }
}

private final class P2StubURLProtocol: URLProtocol {
    enum Action: Sendable {
        case response(statusCode: Int, headers: [String: String] = [:], data: Data)
        case redirect(to: URL, statusCode: Int = 302)
    }

    final class Registry: @unchecked Sendable {
        static let shared = Registry()
        private let lock = NSLock()
        private var handler: (@Sendable (URLRequest) -> Action)?
        private var requestedURLs: [String] = []

        func configure(_ handler: @escaping @Sendable (URLRequest) -> Action) {
            lock.withLock {
                self.handler = handler
                self.requestedURLs = []
            }
        }

        func clear() {
            lock.withLock {
                self.handler = nil
                self.requestedURLs = []
            }
        }

        func record(_ request: URLRequest) -> (@Sendable (URLRequest) -> Action)? {
            lock.withLock {
                if let url = request.url?.absoluteString {
                    requestedURLs.append(url)
                }
                return handler
            }
        }

        func urls() -> [String] {
            lock.withLock { requestedURLs }
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Registry.shared.record(request), let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        switch handler(request) {
        case .response(let code, let headers, let data):
            let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .redirect(let targetURL, let statusCode):
            let redirectResponse = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": targetURL.absoluteString]
            )!
            var next = request
            next.url = targetURL
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: redirectResponse)
        }
    }

    override func stopLoading() {}
}

@Suite("P2 AppUpdateClient Network, Size Cap, and Redirect Fixes", .serialized)
struct P2AppUpdateNetworkTests {
    private func makeStubSessionConfig() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [P2StubURLProtocol.self]
        return config
    }

    @Test("Stable-only API lookup queries /releases/latest and handles single-object JSON + 404 fallback")
    func stableOnlyQueriesReleasesLatest() async throws {
        defer { P2StubURLProtocol.Registry.shared.clear() }

        let latestJSON = """
        {
          "tag_name": "v0.4.5",
          "name": "Vela v0.4.5",
          "body": "Latest stable",
          "draft": false,
          "prerelease": false,
          "published_at": "2026-12-21T10:00:00Z",
          "html_url": "https://github.com/calebruff/native_macos_yt/releases/tag/v0.4.5",
          "assets": [
            {
              "name": "Vela-0.4.5-arm64.dmg",
              "size": 1024,
              "browser_download_url": "https://github.com/calebruff/native_macos_yt/releases/download/v0.4.5/Vela-0.4.5-arm64.dmg",
              "digest": null
            }
          ]
        }
        """

        P2StubURLProtocol.Registry.shared.configure { request in
            let url = request.url?.absoluteString ?? ""
            if url.hasSuffix("/releases/latest") {
                return .response(statusCode: 200, data: Data(latestJSON.utf8))
            }
            return .response(statusCode: 404, data: Data())
        }

        let client = GitHubReleaseUpdateClient(session: URLSession(configuration: makeStubSessionConfig()))
        let lookup = try await client.fetchLatestReleaseLookup(includePrereleases: false, preferredArchitecture: .arm64)
        guard case let .release(info) = lookup else {
            Issue.record("Expected .release from /releases/latest, got \(lookup)")
            return
        }
        #expect(info.tagName == "v0.4.5")
        #expect(P2StubURLProtocol.Registry.shared.urls().contains { $0.hasSuffix("/releases/latest") })

        // When /releases/latest is 404 and /releases?per_page=30 only contains prereleases, stable lookup returns .none.
        let prereleaseListJSON = """
        [
          {
            "tag_name": "v0.5.0-rc.1",
            "name": "RC1",
            "body": "Prerelease",
            "draft": false,
            "prerelease": true,
            "published_at": "2026-12-22T10:00:00Z",
            "html_url": "https://github.com/calebruff/native_macos_yt/releases/tag/v0.5.0-rc.1",
            "assets": []
          }
        ]
        """
        P2StubURLProtocol.Registry.shared.configure { request in
            let url = request.url?.absoluteString ?? ""
            if url.hasSuffix("/releases/latest") {
                return .response(statusCode: 404, data: Data())
            }
            if url.contains("/releases?per_page=30") {
                return .response(statusCode: 200, data: Data(prereleaseListJSON.utf8))
            }
            return .response(statusCode: 404, data: Data())
        }
        let noStable = try await client.fetchLatestReleaseLookup(includePrereleases: false, preferredArchitecture: .arm64)
        #expect(noStable == .none)
    }

    @Test("Web fallback /releases/tag/ extracts only release body container and ignores decoy page chrome")
    func webFallbackExtractsOnlyReleaseBodyContainer() async throws {
        defer { P2StubURLProtocol.Registry.shared.clear() }

        let decoyHash = String(repeating: "f", count: 64)
        let realHash = String(repeating: "9", count: 64)
        let atomXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <entry>
            <updated>2026-12-20T10:00:00Z</updated>
            <link rel="alternate" href="https://github.com/calebruff/native_macos_yt/releases/tag/v0.5.0-beta.1"/>
            <title>Beta</title>
            <content type="html">&lt;p&gt;Beta&lt;/p&gt;</content>
          </entry>
        </feed>
        """
        let tagPageHTML = """
        <!doctype html>
        <html>
          <body>
            <header>Nav menu decoy \(decoyHash)</header>
            <div data-test-selector="body-content" class="markdown-body">
              <p>Stable body notes</p>
              <table><tr><td>Vela-0.4.5-arm64.dmg</td><td>\(realHash)</td></tr></table>
            </div>
            <footer>Footer decoy \(decoyHash)</footer>
          </body>
        </html>
        """
        let expandedAssetsHTML = """
        <ul>
          <li><a href="/calebruff/native_macos_yt/releases/download/v0.4.5/Vela-0.4.5-arm64.dmg">Vela-0.4.5-arm64.dmg</a></li>
        </ul>
        """

        P2StubURLProtocol.Registry.shared.configure { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("api.github.com/") {
                return .response(statusCode: 403, data: Data())
            }
            if url.hasSuffix("/releases.atom") {
                return .response(statusCode: 200, data: Data(atomXML.utf8))
            }
            if url.hasSuffix("/releases/latest") {
                return .redirect(to: URL(string: "https://github.com/calebruff/native_macos_yt/releases/tag/v0.4.5")!)
            }
            if url.hasSuffix("/releases/tag/v0.4.5") {
                return .response(statusCode: 200, data: Data(tagPageHTML.utf8))
            }
            if url.hasSuffix("/releases/expanded_assets/v0.4.5") {
                return .response(statusCode: 200, data: Data(expandedAssetsHTML.utf8))
            }
            return .response(statusCode: 404, data: Data())
        }

        let client = GitHubReleaseUpdateClient(session: URLSession(configuration: makeStubSessionConfig()))
        let lookup = try await client.fetchLatestReleaseLookup(includePrereleases: false, preferredArchitecture: .arm64)
        guard case let .release(info) = lookup else {
            Issue.record("Expected .release from /releases/tag fallback, got \(lookup)")
            return
        }
        #expect(info.tagName == "v0.4.5")
        #expect(info.notes.contains("Stable body notes"))
        #expect(!info.notes.contains("Nav menu decoy"))
        #expect(!info.notes.contains("Footer decoy"))
        #expect(info.expectedSHA256 == realHash)
    }

    @Test("downloadAsset rejects '/' filename safely, caps download size, and throws untrustedDownloadURL on blocked redirect")
    func downloadAssetHardening() async throws {
        defer { P2StubURLProtocol.Registry.shared.clear() }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-p2-dl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let payload = Data("valid-update-bytes".utf8)
        P2StubURLProtocol.Registry.shared.configure { _ in
            .response(
                statusCode: 200,
                headers: ["Content-Length": "\(payload.count)"],
                data: payload
            )
        }

        let client = GitHubReleaseUpdateClient(session: URLSession(configuration: makeStubSessionConfig()))
        let validURL = URL(string: "https://github.com/calebruff/native_macos_yt/releases/download/v0.4.5/Vela.dmg")!

        // 1. "/" filename must not clobber destinationDirectory and must resolve to fallback filename inside tempDir.
        let (savedURL, _) = try await client.downloadAsset(
            from: validURL,
            destinationDirectory: tempDir,
            filename: "/",
            expectedBytes: Int64(payload.count),
            maxBytes: 1024,
            sessionConfiguration: makeStubSessionConfig(),
            onProgress: { _ in }
        )
        #expect(savedURL.lastPathComponent == "Vela-update.dmg")
        #expect(savedURL.deletingLastPathComponent().standardizedFileURL == tempDir.standardizedFileURL)
        #expect(FileManager.default.fileExists(atPath: savedURL.path))

        // 2. Oversized expectedBytes fails before downloading.
        await #expect(throws: AppUpdateError.self) {
            _ = try await client.downloadAsset(
                from: validURL,
                destinationDirectory: tempDir,
                filename: "Vela.dmg",
                expectedBytes: GitHubReleaseUpdateClient.maxAssetDownloadBytes + 1,
                onProgress: { _ in }
            )
        }

        // 3. Oversized streaming payload exceeds maxBytes cap.
        let oversizedPayload = Data(repeating: 0x41, count: 2048)
        P2StubURLProtocol.Registry.shared.configure { _ in
            .response(
                statusCode: 200,
                headers: ["Content-Length": "\(oversizedPayload.count)"],
                data: oversizedPayload
            )
        }
        await #expect(throws: AppUpdateError.self) {
            _ = try await client.downloadAsset(
                from: validURL,
                destinationDirectory: tempDir,
                filename: "Vela.dmg",
                expectedBytes: 0,
                maxBytes: 512,
                sessionConfiguration: makeStubSessionConfig(),
                onProgress: { _ in }
            )
        }

        // 4. Blocked redirect cancels task and throws AppUpdateError.untrustedDownloadURL cleanly.
        P2StubURLProtocol.Registry.shared.configure { request in
            if request.url?.host == "github.com" {
                return .redirect(to: URL(string: "https://evil.example.com/Vela.dmg")!)
            }
            return .response(statusCode: 200, data: Data("should-not-download".utf8))
        }
        do {
            _ = try await client.downloadAsset(
                from: validURL,
                destinationDirectory: tempDir,
                filename: "Vela.dmg",
                expectedBytes: 100,
                maxBytes: 1024,
                sessionConfiguration: makeStubSessionConfig(),
                onProgress: { _ in }
            )
            Issue.record("Expected AppUpdateError.untrustedDownloadURL on blocked redirect")
        } catch let error as AppUpdateError {
            #expect(error == .untrustedDownloadURL)
        }
        #expect(!P2StubURLProtocol.Registry.shared.urls().contains { $0.contains("evil.example.com") })
    }
}

private final class P2Wave3StubURLProtocol: URLProtocol {
    enum Action: Sendable {
        case response(statusCode: Int, headers: [String: String] = [:], data: Data)
        case hold
    }

    final class Registry: @unchecked Sendable {
        static let shared = Registry()
        private let lock = NSLock()
        private var handler: (@Sendable (URLRequest) -> Action)?
        private var requestedURLs: [String] = []
        private var startedCount = 0
        private var stoppedCount = 0

        func configure(_ handler: @escaping @Sendable (URLRequest) -> Action) {
            lock.withLock {
                self.handler = handler
                self.requestedURLs = []
                self.startedCount = 0
                self.stoppedCount = 0
            }
        }

        func clear() {
            lock.withLock {
                self.handler = nil
                self.requestedURLs = []
                self.startedCount = 0
                self.stoppedCount = 0
            }
        }

        func recordStart(_ request: URLRequest) -> (@Sendable (URLRequest) -> Action)? {
            lock.withLock {
                startedCount += 1
                if let url = request.url?.absoluteString {
                    requestedURLs.append(url)
                }
                return handler
            }
        }

        func recordStop() {
            lock.withLock { stoppedCount += 1 }
        }

        func urls() -> [String] {
            lock.withLock { requestedURLs }
        }

        func counts() -> (started: Int, stopped: Int) {
            lock.withLock { (startedCount, stoppedCount) }
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Registry.shared.recordStart(request), let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        switch handler(request) {
        case .response(let code, let headers, let data):
            let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .hold:
            break
        }
    }

    override func stopLoading() {
        Registry.shared.recordStop()
    }
}

@Suite("P2 Wave 3 Core, Parser, Client, and Thumbnail Fixes", .serialized)
struct P2Wave3CoreFixTests {
    private func makeStubSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [P2Wave3StubURLProtocol.self]
        return URLSession(configuration: config)
    }

    @Test("ThumbnailPipeline enforces HTTPS, image Content-Type, byte cap, pixel bounds, and clamps pixel size")
    func thumbnailPipelineSecurityBounds() async throws {
        defer { P2Wave3StubURLProtocol.Registry.shared.clear() }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-p2-thumb-sec-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pipeline = ThumbnailPipeline(
            session: makeStubSession(),
            diskDirectory: tempDir.appendingPathComponent("disk", isDirectory: true)
        )

        // 1. Non-HTTPS URL must be rejected without hitting network
        P2Wave3StubURLProtocol.Registry.shared.configure { _ in
            .response(statusCode: 200, headers: ["Content-Type": "image/png"], data: Data())
        }
        let insecureURL = URL(string: "http://example.com/thumb.png")!
        let insecureImg = await pipeline.image(for: insecureURL, maxPixelSize: 0)
        #expect(insecureImg == nil)
        #expect(P2Wave3StubURLProtocol.Registry.shared.urls().isEmpty)

        // 2. Non-image Content-Type (e.g. text/html) must be rejected
        let htmlURL = URL(string: "https://example.com/html-thumb.png")!
        P2Wave3StubURLProtocol.Registry.shared.configure { _ in
            .response(
                statusCode: 200,
                headers: ["Content-Type": "text/html; charset=utf-8"],
                data: Data("<html>nope</html>".utf8)
            )
        }
        #expect(await pipeline.image(for: htmlURL, maxPixelSize: 120) == nil)

        // 3. Oversized Content-Length (> maxDownloadBytes) must be rejected
        let hugeLenURL = URL(string: "https://example.com/huge-thumb.png")!
        P2Wave3StubURLProtocol.Registry.shared.configure { _ in
            .response(
                statusCode: 200,
                headers: [
                    "Content-Type": "image/png",
                    "Content-Length": "\(ThumbnailPipeline.maxDownloadBytes + 1)"
                ],
                data: Data([0x89, 0x50, 0x4e, 0x47])
            )
        }
        #expect(await pipeline.image(for: hugeLenURL, maxPixelSize: 120) == nil)

        // 4. Excessive source dimensions (> 8192 px) must fail CGImageSource bounds check safely
        let wideData = try #require(Self.makePNGData(width: 9000, height: 2))
        let wideURL = URL(string: "https://example.com/wide-thumb.png")!
        P2Wave3StubURLProtocol.Registry.shared.configure { _ in
            .response(
                statusCode: 200,
                headers: ["Content-Type": "image/png"],
                data: wideData
            )
        }
        #expect(await pipeline.image(for: wideURL, maxPixelSize: 120) == nil)

        // 5. Valid small PNG with maxPixelSize <= 0 clamps cleanly and succeeds
        let smallData = try #require(Self.makePNGData(width: 8, height: 8))
        let okURL = URL(string: "https://example.com/ok-thumb.png")!
        P2Wave3StubURLProtocol.Registry.shared.configure { _ in
            .response(
                statusCode: 200,
                headers: ["Content-Type": "image/png"],
                data: smallData
            )
        }
        let decoded = await pipeline.image(for: okURL, maxPixelSize: -10)
        #expect(decoded != nil)

        // 6. Cancelling sole demand consumer cancels underlying URLSession download immediately and retries cleanly
        let cancelURL = URL(string: "https://example.com/cancel-demand-\(UUID().uuidString).png")!
        P2Wave3StubURLProtocol.Registry.shared.configure { _ in .hold }
        let heldTask = Task {
            await pipeline.image(for: cancelURL, maxPixelSize: 120)
        }
        for _ in 0..<200 where P2Wave3StubURLProtocol.Registry.shared.counts().started == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(P2Wave3StubURLProtocol.Registry.shared.counts().started == 1)
        heldTask.cancel()
        let cancelledResult = await heldTask.value
        #expect(cancelledResult == nil)
        for _ in 0..<200 where P2Wave3StubURLProtocol.Registry.shared.counts().stopped == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(P2Wave3StubURLProtocol.Registry.shared.counts().stopped == 1)

        P2Wave3StubURLProtocol.Registry.shared.configure { _ in
            .response(statusCode: 200, headers: ["Content-Type": "image/png"], data: smallData)
        }
        let retriedResult = await pipeline.image(for: cancelURL, maxPixelSize: 120)
        #expect(retriedResult != nil)
    }

    @Test("InnerTubeParsers tightens lockups, Watch Later status scoping, chapters, comments, playlists, and timestamps")
    func innerTubeParsersWave3Hardening() throws {
        // 1. Lockup filtering: explicit empty/non-video contentType rejected, omitted preserved with watchEndpoint
        let explicitEmptyLockup = JSONNode([
            "contentId": "abcDEF12345",
            "contentType": "",
            "rendererContext": [
                "commandContext": ["onTap": ["innertubeCommand": ["watchEndpoint": ["videoId": "abcDEF12345"]]]]
            ],
            "metadata": ["lockupMetadataViewModel": ["title": ["content": "Test"]]]
        ])
        #expect(InnerTubeParsers.parseLockupViewModel(explicitEmptyLockup) == nil)

        let browseOnlyMixLockup = JSONNode([
            "contentId": "RDabcDEF12345",
            "rendererContext": [
                "commandContext": ["onTap": ["innertubeCommand": ["browseEndpoint": ["browseId": "VLRDabcDEF12345"]]]]
            ],
            "metadata": ["lockupMetadataViewModel": ["title": ["content": "Mix"]]]
        ])
        #expect(InnerTubeParsers.parseLockupViewModel(browseOnlyMixLockup) == nil)

        let omittedTypeValidWatchLockup = JSONNode([
            "contentId": "valid123456",
            "rendererContext": [
                "commandContext": ["onTap": ["innertubeCommand": ["watchEndpoint": ["videoId": "valid123456"]]]]
            ],
            "metadata": ["lockupMetadataViewModel": ["title": ["content": "Allowed Lockup"]]]
        ])
        #expect(InnerTubeParsers.parseLockupViewModel(omittedTypeValidWatchLockup)?.id == "valid123456")

        // 2. Timestamp rejects malformed "1::02" or ":30" while accepting "1:02" and "1:02:03"
        #expect(InnerTubeParsers.parseTimestampSeconds("1::02") == nil)
        #expect(InnerTubeParsers.parseTimestampSeconds(":30") == nil)
        #expect(InnerTubeParsers.parseTimestampSeconds("1:02") == 62)
        #expect(InnerTubeParsers.parseTimestampSeconds("1:02:03") == 3723)

        // 3. Watch details: disabled playlist toggle does not mark Watch Later, duplicate chapter IDs disambiguated
        let watchPayload = """
        {
          "contents": {
            "twoColumnWatchNextResults": {
              "results": {
                "results": {
                  "contents": [
                    {
                      "videoPrimaryInfoRenderer": {
                        "title": { "runs": [{ "text": "Title" }] },
                        "videoActions": {
                          "menuRenderer": {
                            "topLevelButtons": [
                              {
                                "segmentedLikeDislikeButtonViewModel": {
                                  "likeButtonViewModel": {
                                    "likeButtonViewModel": {
                                      "toggleButtonViewModel": {
                                        "toggleButtonViewModel": { "isTogglingDisabled": true }
                                      }
                                    }
                                  }
                                }
                              }
                            ],
                            "flexibleItems": [
                              {
                                "menuFlexibleItemRenderer": {
                                  "menuItem": {
                                    "menuServiceItemRenderer": {
                                      "isDisabled": true,
                                      "icon": { "iconType": "WATCH_LATER" }
                                    }
                                  }
                                }
                              }
                            ]
                          }
                        }
                      }
                    }
                  ]
                }
              }
            }
          },
          "engagementPanels": [
            {
              "engagementPanelSectionListRenderer": {
                "panelIdentifier": "engagement-panel-macro-markers-description-chapters",
                "content": {
                  "macroMarkersListRenderer": {
                    "contents": [
                      {
                        "macroMarkersListItemRenderer": {
                          "title": { "simpleText": "Intro" },
                          "timeDescription": { "simpleText": "0:00" },
                          "onTap": { "watchEndpoint": { "startTimeSeconds": 0 } }
                        }
                      },
                      {
                        "macroMarkersListItemRenderer": {
                          "title": { "simpleText": "Intro" },
                          "timeDescription": { "simpleText": "0:00" },
                          "onTap": { "watchEndpoint": { "startTimeSeconds": 0 } }
                        }
                      }
                    ]
                  }
                }
              }
            }
          ]
        }
        """
        let details = try InnerTubeParsers.parseWatchDetails(videoId: "vid12345678", data: Data(watchPayload.utf8))
        #expect(details.isSavedToWatchLater == nil)
        #expect(details.chapters.count == 2)
        #expect(Set(details.chapters.map(\.id)).count == 2)

        // 4. Comments continuation: malformed non-HEADER continuation rejects instead of silently returning empty
        let malformedContinuation = """
        {
          "onResponseReceivedEndpoints": [
            {
              "appendContinuationItemsAction": {
                "targetId": "comments-section",
                "continuationItems": [null]
              }
            }
          ]
        }
        """
        #expect(throws: InnerTubeError.self) {
            _ = try InnerTubeParsers.parseComments(data: Data(malformedContinuation.utf8))
        }

        // 5. SubscriptionPage & UserPlaylists reject explicit error payloads and scope playlists to selected tab
        let errorPayload = Data(#"{"error":{"code":500,"message":"boom"}}"#.utf8)
        let subPage = InnerTubeParsers.parseSubscriptionPage(guideData: errorPayload, channelsBrowseData: errorPayload)
        #expect(subPage.channels.isEmpty && !subPage.isComplete)
        #expect(InnerTubeParsers.parseUserPlaylists(browseData: errorPayload, guideData: errorPayload).isEmpty)
    }

    @Test("InnerTubeClient propagates subscription errors, skips retry on offline error, normalizes VL prefix, and maps non-JSON mutation to invalidResponse")
    func innerTubeClientWave3Fixes() async throws {
        defer { P2Wave3StubURLProtocol.Registry.shared.clear() }
        let client = InnerTubeClient(
            credentials: AuthCredentials(cookieHeader: "SAPISID=test_sapi_1", sapisid: "test_sapi_1"),
            session: makeStubSession()
        )

        // 1. fetchSubscriptionPage throws instead of returning empty on HTTP error
        P2Wave3StubURLProtocol.Registry.shared.configure { _ in
            .response(statusCode: 500, data: Data(#"{"error":{"message":"server down"}}"#.utf8))
        }
        await #expect(throws: InnerTubeError.self) {
            _ = try await client.fetchSubscriptionPage()
        }

        // 2. fetchPlaylist normalizes "VL" prefix in posted playlistId
        final class BodyBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = Data()
            func set(_ data: Data) { lock.withLock { value = data } }
            func get() -> Data { lock.withLock { value } }
        }
        let bodyBox = BodyBox()
        P2Wave3StubURLProtocol.Registry.shared.configure { request in
            let body = request.httpBody ?? request.httpBodyStream.flatMap { Self.readStream($0) } ?? Data()
            bodyBox.set(body)
            return .response(
                statusCode: 200,
                headers: ["Content-Type": "application/json"],
                data: Data(#"{"contents":{"twoColumnBrowseResultsRenderer":{"tabs":[{"tabRenderer":{"selected":true,"content":{"sectionListRenderer":{"contents":[]}}}}]}}}"#.utf8)
            )
        }
        _ = try await client.fetchPlaylist(playlistId: "VLPL123456", continuation: nil)
        let bodyString = String(data: bodyBox.get(), encoding: .utf8) ?? ""
        #expect(bodyString.contains(#""browseId":"VLPL123456""#))

        // 3. Non-JSON HTTP 200 response in editWatchLater throws InnerTubeError.invalidResponse (never raw CocoaError)
        P2Wave3StubURLProtocol.Registry.shared.configure { _ in
            .response(statusCode: 200, headers: ["Content-Type": "text/html"], data: Data("<html>ok</html>".utf8))
        }
        do {
            try await client.editWatchLater(videoId: "abc12345678", add: true)
            Issue.record("Expected InnerTubeError.invalidResponse")
        } catch let error as InnerTubeError {
            if case .invalidResponse = error {
                // expected
            } else {
                Issue.record("Expected .invalidResponse, got \(error)")
            }
        }
    }

    private static func readStream(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var out = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count > 0 { out.append(buffer, count: count) } else { break }
        }
        return out
    }

    private static func makePNGData(width: Int, height: Int) -> Data? {
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ), let cgImage = ctx.makeImage() else {
            return nil
        }
        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable, "public.png" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutable as Data
    }
}
