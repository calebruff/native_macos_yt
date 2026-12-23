import CryptoKit
import Foundation
import Testing
@testable import VelaCore

@Suite("AppUpdateClient and SemanticVersion")
struct AppUpdateTests {
    @Test("SemanticVersion parses tags and compares stable vs prerelease versions")
    func semanticVersionParsingAndOrdering() throws {
        let v1 = try #require(SemanticVersion("v0.1.0"))
        let v1Upper = try #require(SemanticVersion("V0.1"))
        #expect(v1 == v1Upper)
        #expect(v1.description == "0.1.0")

        let pre1 = try #require(SemanticVersion("v0.2.0-beta.1"))
        let pre2 = try #require(SemanticVersion("v0.2.0-beta.2"))
        let pre10 = try #require(SemanticVersion("v0.2.0-beta.10"))
        let stable = try #require(SemanticVersion("0.2.0"))
        let majorBump = try #require(SemanticVersion("1.0.0"))

        #expect(v1 < pre1)
        #expect(pre1 < pre2)
        #expect(pre2 < pre10)
        #expect(pre10 < stable)
        #expect(stable < majorBump)

        #expect(SemanticVersion("") == nil)
        #expect(SemanticVersion("invalid") == nil)
        #expect(SemanticVersion("1") == nil)
        #expect(SemanticVersion("1.2.3-") == nil)
        #expect(SemanticVersion("-1.0.0") == nil)
    }

    @Test("GitHub releases parser filters drafts/untrusted URLs, selects DMG, and extracts SHA-256")
    func parseGitHubReleases() throws {
        let shaDigest = String(repeating: "A", count: 64)
        let shaBody = String(repeating: "b", count: 64)
        let json = """
        [
          {
            "tag_name": "v9.9.9",
            "name": "Draft Release",
            "body": "Should be ignored",
            "draft": true,
            "prerelease": false,
            "published_at": "2026-11-30T10:00:00Z",
            "html_url": "https://github.com/calebruff/native_macos_yt/releases/tag/v9.9.9",
            "assets": [
              {
                "name": "Vela-9.9.9.dmg",
                "size": 1024,
                "browser_download_url": "https://github.com/calebruff/native_macos_yt/releases/download/v9.9.9/Vela-9.9.9.dmg",
                "digest": null
              }
            ]
          },
          {
            "tag_name": "v0.3.0",
            "name": "Untrusted Host",
            "body": "Evil URL must be ignored",
            "draft": false,
            "prerelease": false,
            "published_at": "2026-11-30T11:00:00Z",
            "html_url": "https://github.com/calebruff/native_macos_yt/releases/tag/v0.3.0",
            "assets": [
              {
                "name": "Vela-0.3.0.dmg",
                "size": 2048,
                "browser_download_url": "https://evil-github.com/Vela-0.3.0.dmg",
                "digest": null
              }
            ]
          },
          {
            "tag_name": "v0.2.0-rc.1",
            "name": "Vela v0.2.0 RC1",
            "body": "### Highlights\\n- Pre-release test",
            "draft": false,
            "prerelease": true,
            "published_at": "2026-11-30T12:30:00Z",
            "html_url": "https://github.com/calebruff/native_macos_yt/releases/tag/v0.2.0-rc.1",
            "assets": [
              {
                "name": "Vela-0.2.0-rc.1.zip",
                "size": 3000,
                "browser_download_url": "https://github.com/calebruff/native_macos_yt/releases/download/v0.2.0-rc.1/Vela-0.2.0-rc.1.zip",
                "digest": null
              },
              {
                "name": "Vela-0.2.0-rc.1.dmg",
                "size": 3283386,
                "browser_download_url": "https://github.com/calebruff/native_macos_yt/releases/download/v0.2.0-rc.1/Vela-0.2.0-rc.1.dmg",
                "digest": "sha256:\(shaDigest)"
              }
            ]
          },
          {
            "tag_name": "v0.1.5",
            "name": "",
            "body": "SHA-256 (Vela-0.1.5.dmg):\\n\(shaBody)",
            "draft": false,
            "prerelease": false,
            "published_at": "2026-11-29T12:00:00Z",
            "html_url": "https://github.com/calebruff/native_macos_yt/releases/tag/v0.1.5",
            "assets": [
              {
                "name": "Vela-0.1.5.dmg",
                "size": 3100000,
                "browser_download_url": "https://objects.githubusercontent.com/vela/Vela-0.1.5.dmg",
                "digest": null
              }
            ]
          }
        ]
        """

        let data = try #require(json.data(using: .utf8))
        let allReleases = try GitHubReleaseUpdateClient.parseReleases(from: data, includePrereleases: true)
        #expect(allReleases.map(\.tagName) == ["v0.2.0-rc.1", "v0.1.5"])

        let rc = allReleases[0]
        #expect(rc.title == "Vela v0.2.0 RC1")
        #expect(rc.isPrerelease == true)
        #expect(rc.assetName == "Vela-0.2.0-rc.1.dmg")
        #expect(rc.expectedSHA256 == String(repeating: "a", count: 64))

        let stable = allReleases[1]
        #expect(stable.title == "v0.1.5")
        #expect(stable.isPrerelease == false)
        #expect(stable.expectedSHA256 == shaBody)

        let stableOnly = try GitHubReleaseUpdateClient.parseReleases(from: data, includePrereleases: false)
        #expect(stableOnly.map(\.tagName) == ["v0.1.5"])

        #expect(GitHubReleaseUpdateClient.isAllowedReleaseURL(URL(string: "https://release-assets.githubusercontent.com/file.dmg")!) == true)
        #expect(GitHubReleaseUpdateClient.isAllowedReleaseURL(URL(string: "http://github.com/file.dmg")!) == false)
        #expect(GitHubReleaseUpdateClient.isAllowedReleaseURL(URL(string: "https://github.com.evil.test/file.dmg")!) == false)
    }

    @Test("sha256Hex computes streaming SHA-256 digest matching CryptoKit")
    func sha256FileHashing() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-sha-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("sample.bin")
        let payload = Data("vela-update-check-payload".utf8)
        try payload.write(to: fileURL)

        let actual = try GitHubReleaseUpdateClient.sha256Hex(ofFileAt: fileURL)
        let expected = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        #expect(actual == expected)
    }

    @Test("extractSHA256 binds hashes strictly to matching asset filename without cross-matching other assets")
    func sha256BindsStrictlyToAssetFilename() {
        let zipHash = String(repeating: "1", count: 64)
        let dmgHash = String(repeating: "2", count: 64)
        let twoAssetNotes = """
        ### Checksums
        - `Vela-0.1.5.zip`: `\(zipHash)`
        - `Vela-0.1.5.dmg`: `\(dmgHash)`
        """

        #expect(
            GitHubReleaseUpdateClient.extractSHA256(
                fromDigest: nil,
                releaseBody: twoAssetNotes,
                assetName: "Vela-0.1.5.dmg"
            ) == dmgHash
        )
        #expect(
            GitHubReleaseUpdateClient.extractSHA256(
                fromDigest: nil,
                releaseBody: twoAssetNotes,
                assetName: "Vela-0.1.5.zip"
            ) == zipHash
        )

        // When notes only publish the ZIP hash, DMG lookup must NOT inherit ZIP's SHA-256.
        let zipOnlyNotes = "- `Vela-0.1.5.zip`: `\(zipHash)`"
        #expect(
            GitHubReleaseUpdateClient.extractSHA256(
                fromDigest: nil,
                releaseBody: zipOnlyNotes,
                assetName: "Vela-0.1.5.dmg"
            ) == nil
        )

        // Multiline unlabeled header without other asset filenames still matches unambiguously.
        let singleUnlabeledNotes = "SHA-256:\n\(dmgHash)"
        #expect(
            GitHubReleaseUpdateClient.extractSHA256(
                fromDigest: nil,
                releaseBody: singleUnlabeledNotes,
                assetName: "Vela-0.1.5.dmg"
            ) == dmgHash
        )
    }

    @Test("extractEd25519Signature binds to asset filename and verifies Ed25519 signature over SHA-256 payload")
    func ed25519SignatureExtractionAndVerification() throws {
        let privateKey = Curve25519.Signing.PrivateKey()
        let publicBase64 = privateKey.publicKey.rawRepresentation.base64EncodedString()
        let dmgHash = String(repeating: "a", count: 64)
        let zipHash = String(repeating: "b", count: 64)

        let dmgSig = try privateKey.signature(for: GitHubReleaseUpdateClient.ed25519SignaturePayload(sha256Hex: dmgHash)).base64EncodedString()
        let zipSig = try privateKey.signature(for: GitHubReleaseUpdateClient.ed25519SignaturePayload(sha256Hex: zipHash)).base64EncodedString()

        let notes = """
        - **SHA-256 (`Vela-0.1.2.zip`):** `\(zipHash)`
        - **Signature (`Vela-0.1.2.zip`):** `ed25519:\(zipSig)`
        - **SHA-256 (`Vela-0.1.2.dmg`):** `\(dmgHash)`
        - **Signature (`Vela-0.1.2.dmg`):** `ed25519:\(dmgSig)`
        """

        let extracted = try #require(
            GitHubReleaseUpdateClient.extractEd25519Signature(fromReleaseBody: notes, assetName: "Vela-0.1.2.dmg")
        )
        #expect(extracted == dmgSig)
        #expect(GitHubReleaseUpdateClient.verifyEd25519Signature(extracted, publicKeyBase64: publicBase64, sha256Hex: dmgHash) == true)
        #expect(GitHubReleaseUpdateClient.verifyEd25519Signature(extracted, publicKeyBase64: publicBase64, sha256Hex: zipHash) == false)

        let otherKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        #expect(GitHubReleaseUpdateClient.verifyEd25519Signature(extracted, publicKeyBase64: otherKey, sha256Hex: dmgHash) == false)
    }

    @Test("inspectLatestRelease distinguishes no-compatible-asset from up-to-date and prefers matching architecture")
    func inspectLatestReleaseArchitectureAndNoCompatibleAsset() throws {
        let json = """
        [
          {
            "tag_name": "v0.3.0",
            "name": "Future Release Without Mac Asset",
            "body": "Notes only",
            "draft": false,
            "prerelease": false,
            "published_at": "2026-11-30T12:00:00Z",
            "html_url": "https://github.com/calebruff/native_macos_yt/releases/tag/v0.3.0",
            "assets": [
              {
                "name": "Vela-0.3.0-x86_64.dmg",
                "size": 1000,
                "browser_download_url": "https://github.com/calebruff/native_macos_yt/releases/download/v0.3.0/Vela-0.3.0-x86_64.dmg",
                "digest": null
              }
            ]
          },
          {
            "tag_name": "v0.2.0",
            "name": "Universal + Arch Release",
            "body": "Notes",
            "draft": false,
            "prerelease": false,
            "published_at": "2026-11-29T12:00:00Z",
            "html_url": "https://github.com/calebruff/native_macos_yt/releases/tag/v0.2.0",
            "assets": [
              {
                "name": "Vela-0.2.0-universal.dmg",
                "size": 4000,
                "browser_download_url": "https://github.com/calebruff/native_macos_yt/releases/download/v0.2.0/Vela-0.2.0-universal.dmg",
                "digest": null
              },
              {
                "name": "Vela-0.2.0-arm64.dmg",
                "size": 2500,
                "browser_download_url": "https://github.com/calebruff/native_macos_yt/releases/download/v0.2.0/Vela-0.2.0-arm64.dmg",
                "digest": null
              },
              {
                "name": "Vela-0.2.0-x86_64.dmg",
                "size": 2600,
                "browser_download_url": "https://github.com/calebruff/native_macos_yt/releases/download/v0.2.0/Vela-0.2.0-x86_64.dmg",
                "digest": null
              }
            ]
          }
        ]
        """
        let data = try #require(json.data(using: .utf8))

        // On arm64, v0.3.0 has only x86_64 DMG -> must report .noCompatibleAsset rather than silently falling back or reporting up-to-date.
        let armLookup = try GitHubReleaseUpdateClient.inspectLatestRelease(
            from: data,
            includePrereleases: true,
            preferredArchitecture: .arm64
        )
        if case let .noCompatibleAsset(tag, version, _) = armLookup {
            #expect(tag == "v0.3.0")
            #expect(version == SemanticVersion("0.3.0"))
        } else {
            Issue.record("Expected .noCompatibleAsset for arm64 on x86_64-only v0.3.0, got \(armLookup)")
        }

        // On x86_64, v0.3.0 selects its x86_64 DMG.
        let x64Lookup = try GitHubReleaseUpdateClient.inspectLatestRelease(
            from: data,
            includePrereleases: true,
            preferredArchitecture: .x86_64
        )
        if case let .release(info) = x64Lookup {
            #expect(info.assetName == "Vela-0.3.0-x86_64.dmg")
        } else {
            Issue.record("Expected .release for x86_64, got \(x64Lookup)")
        }

        // parseReleases picks exact arch DMG over universal DMG on arm64/x86_64.
        let armParsed = try GitHubReleaseUpdateClient.parseReleases(from: data, includePrereleases: true, preferredArchitecture: .arm64)
        #expect(armParsed.first?.assetName == "Vela-0.2.0-arm64.dmg")

        // Architecture-tagged create_dmg output (e.g. Vela-0.1.2-arm64.dmg) is never treated as universal for x86_64.
        let armOnlyJSON = """
        [
          {
            "tag_name": "v0.1.2",
            "name": "Vela v0.1.2",
            "body": "Notes",
            "draft": false,
            "prerelease": true,
            "published_at": "2026-11-30T19:00:00Z",
            "html_url": "https://github.com/calebruff/native_macos_yt/releases/tag/v0.1.2",
            "assets": [
              {
                "name": "Vela-0.1.2-arm64.dmg",
                "size": 3435000,
                "browser_download_url": "https://github.com/calebruff/native_macos_yt/releases/download/v0.1.2/Vela-0.1.2-arm64.dmg",
                "digest": null
              }
            ]
          }
        ]
        """
        let armOnlyData = try #require(armOnlyJSON.data(using: .utf8))
        let x64OnArmOnly = try GitHubReleaseUpdateClient.inspectLatestRelease(
            from: armOnlyData,
            includePrereleases: true,
            preferredArchitecture: .x86_64
        )
        if case let .noCompatibleAsset(tag, _, _) = x64OnArmOnly {
            #expect(tag == "v0.1.2")
        } else {
            Issue.record("Expected .noCompatibleAsset on x86_64 for Vela-0.1.2-arm64.dmg, got \(x64OnArmOnly)")
        }
    }
}

private final class StubUpdateURLProtocol: URLProtocol {
    enum Action: Sendable {
        case response(statusCode: Int, headers: [String: String] = [:], data: Data, finalURL: URL? = nil)
        case redirect(to: URL, statusCode: Int = 302)
    }

    typealias Handler = @Sendable (URLRequest) -> Action

    final class Registry: @unchecked Sendable {
        static let shared = Registry()
        private let lock = NSLock()
        private var handler: Handler?
        private var recordedRequests: [URLRequest] = []

        func configure(_ handler: @escaping Handler) {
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

        func recordAndTakeHandler(_ request: URLRequest) -> Handler? {
            lock.withLock {
                recordedRequests.append(request)
                return handler
            }
        }

        func requests() -> [URLRequest] {
            lock.withLock {
                recordedRequests
            }
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Registry.shared.recordAndTakeHandler(request),
              let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }

        switch handler(request) {
        case .response(let statusCode, let headers, let data, let finalURL):
            let response = HTTPURLResponse(
                url: finalURL ?? url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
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
            var nextRequest = request
            nextRequest.url = targetURL
            client?.urlProtocol(self, wasRedirectedTo: nextRequest, redirectResponse: redirectResponse)
        }
    }

    override func stopLoading() {}
}

@Suite("GitHubReleaseUpdateClient Network & Fallback", .serialized)
struct GitHubReleaseUpdateClientFallbackTests {
    private func makeStubClient() -> GitHubReleaseUpdateClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubUpdateURLProtocol.self]
        let session = URLSession(configuration: config)
        return GitHubReleaseUpdateClient(owner: "calebruff", repo: "native_macos_yt", session: session)
    }

    private func xmlEscaped(_ string: String) -> String {
        string
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    @Test("HTTP 403 rate limit falls back to GitHub releases Atom + expanded_assets while preserving SHA-256 and Ed25519 verification")
    func rateLimitFallsBackToWebReleasesAndPreservesVerification() async throws {
        defer { StubUpdateURLProtocol.Registry.shared.clear() }

        let privateKey = Curve25519.Signing.PrivateKey()
        let publicKeyBase64 = privateKey.publicKey.rawRepresentation.base64EncodedString()
        let dmgHash = "ca8a23ee6abb157f4b6ddaa196b92726b974a62cae54ce763490ddb435edc834"
        let sigBase64 = try privateKey
            .signature(for: GitHubReleaseUpdateClient.ed25519SignaturePayload(sha256Hex: dmgHash))
            .base64EncodedString()

        let notesHTML = """
        <h3>What&#39;s Changed</h3>
        <ul>
        <li><strong>Tabbed Video Watching:</strong> Tabs &amp; session restore.</li>
        <li><strong>SHA-256 (<code>Vela-0.2.0-arm64.dmg</code>):</strong> <code>\(dmgHash)</code></li>
        <li><strong>Signature (<code>Vela-0.2.0-arm64.dmg</code>):</strong> <code>ed25519:\(sigBase64)</code></li>
        </ul>
        """

        let atomXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <title>Release notes from native_macos_yt</title>
          <updated>2026-12-15T09:57:19Z</updated>
          <entry>
            <id>tag:github.com,2008:Repository/1/v0.2.0</id>
            <updated>2026-12-15T09:57:19Z</updated>
            <link rel="alternate" type="text/html" href="https://github.com/calebruff/native_macos_yt/releases/tag/v0.2.0"/>
            <title>Vela v0.2.0</title>
            <content type="html">\(xmlEscaped(notesHTML))</content>
          </entry>
          <entry>
            <id>tag:github.com,2008:Repository/1/v0.1.4</id>
            <updated>2026-12-02T19:10:20Z</updated>
            <link rel="alternate" type="text/html" href="https://github.com/calebruff/native_macos_yt/releases/tag/v0.1.4"/>
            <title>Vela v0.1.4</title>
            <content type="html">&lt;p&gt;Older release&lt;/p&gt;</content>
          </entry>
        </feed>
        """

        let expandedAssetsHTML = """
        <div class="Box">
          <ul>
            <li class="Box-row">
              <a href="/calebruff/native_macos_yt/releases/download/v0.2.0/Vela-0.2.0-arm64.dmg"><span>Vela-0.2.0-arm64.dmg</span></a>
              <span class="Truncate-text">sha256:\(dmgHash)</span>
              <span class="color-fg-muted">3.52 MB</span>
            </li>
            <li class="Box-row">
              <a href="/calebruff/native_macos_yt/archive/refs/tags/v0.2.0.zip">Source code (zip)</a>
            </li>
            <li class="Box-row">
              <a href="/calebruff/native_macos_yt/archive/refs/tags/v0.2.0.tar.gz">Source code (tar.gz)</a>
            </li>
          </ul>
        </div>
        """

        StubUpdateURLProtocol.Registry.shared.configure { request in
            let urlString = request.url?.absoluteString ?? ""
            if urlString.contains("api.github.com/") {
                return .response(
                    statusCode: 403,
                    headers: ["Content-Type": "application/json"],
                    data: Data("{\"message\":\"API rate limit exceeded\"}".utf8)
                )
            }
            if urlString == "https://github.com/calebruff/native_macos_yt/releases.atom" {
                return .response(
                    statusCode: 200,
                    headers: ["Content-Type": "application/atom+xml"],
                    data: Data(atomXML.utf8)
                )
            }
            if urlString == "https://github.com/calebruff/native_macos_yt/releases/expanded_assets/v0.2.0" {
                return .response(
                    statusCode: 200,
                    headers: ["Content-Type": "text/html"],
                    data: Data(expandedAssetsHTML.utf8)
                )
            }
            return .response(statusCode: 404, data: Data())
        }

        let client = makeStubClient()
        let lookup = try await client.fetchLatestReleaseLookup(
            includePrereleases: true,
            preferredArchitecture: .arm64
        )

        guard case let .release(info) = lookup else {
            Issue.record("Expected .release from rate-limit fallback, got \(lookup)")
            return
        }

        #expect(info.tagName == "v0.2.0")
        #expect(info.version == SemanticVersion("0.2.0"))
        #expect(info.title == "Vela v0.2.0")
        #expect(info.isPrerelease == false)
        #expect(info.assetName == "Vela-0.2.0-arm64.dmg")
        #expect(info.assetDownloadURL.absoluteString == "https://github.com/calebruff/native_macos_yt/releases/download/v0.2.0/Vela-0.2.0-arm64.dmg")
        #expect(info.expectedSHA256 == dmgHash)
        #expect(info.expectedEd25519Signature == sigBase64)
        #expect(
            GitHubReleaseUpdateClient.verifyEd25519Signature(
                info.expectedEd25519Signature ?? "",
                publicKeyBase64: publicKeyBase64,
                sha256Hex: info.expectedSHA256 ?? ""
            ) == true
        )
        #expect(info.assetSizeBytes > 3_500_000)
        #expect(!info.notes.contains("<h3"))
        #expect(!info.notes.contains("<li"))
        #expect(!info.notes.contains("&lt;"))
        #expect(info.notes.contains("What's Changed"))
        #expect(info.notes.contains("Tabs & session restore."))
        #expect(info.publishedAt != nil)
    }

    @Test("HTTP 429 fallback resolves /releases/latest for stable-only lookups and returns .none when only prereleases exist")
    func rateLimitFallbackRespectsStableOnlyMode() async throws {
        defer { StubUpdateURLProtocol.Registry.shared.clear() }

        let atomXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <entry>
            <updated>2026-12-16T10:00:00Z</updated>
            <link rel="alternate" href="https://github.com/calebruff/native_macos_yt/releases/tag/v0.3.0-beta.1"/>
            <title>Vela v0.3.0 Beta 1</title>
            <content type="html">&lt;p&gt;Beta&lt;/p&gt;</content>
          </entry>
          <entry>
            <updated>2026-12-15T09:57:19Z</updated>
            <link rel="alternate" href="https://github.com/calebruff/native_macos_yt/releases/tag/v0.2.0"/>
            <title>Vela v0.2.0</title>
            <content type="html">&lt;p&gt;Stable notes&lt;/p&gt;</content>
          </entry>
        </feed>
        """

        let expandedAssetsHTML = """
        <ul>
          <li>
            <a href="/calebruff/native_macos_yt/releases/download/v0.2.0/Vela-0.2.0-arm64.dmg">Vela-0.2.0-arm64.dmg</a>
            <span>sha256:\(String(repeating: "c", count: 64))</span>
          </li>
        </ul>
        """

        StubUpdateURLProtocol.Registry.shared.configure { request in
            let urlString = request.url?.absoluteString ?? ""
            if urlString.contains("api.github.com/") {
                return .response(statusCode: 429, data: Data())
            }
            if urlString == "https://github.com/calebruff/native_macos_yt/releases.atom" {
                return .response(statusCode: 200, data: Data(atomXML.utf8))
            }
            if urlString == "https://github.com/calebruff/native_macos_yt/releases/latest" {
                return .redirect(to: URL(string: "https://github.com/calebruff/native_macos_yt/releases/tag/v0.2.0")!)
            }
            if urlString == "https://github.com/calebruff/native_macos_yt/releases/tag/v0.2.0" {
                return .response(statusCode: 200, data: Data("<html>Stable</html>".utf8))
            }
            if urlString == "https://github.com/calebruff/native_macos_yt/releases/expanded_assets/v0.2.0" {
                return .response(statusCode: 200, data: Data(expandedAssetsHTML.utf8))
            }
            return .response(statusCode: 404, data: Data())
        }

        let client = makeStubClient()
        let stableLookup = try await client.fetchLatestReleaseLookup(
            includePrereleases: false,
            preferredArchitecture: .arm64
        )
        guard case let .release(stableInfo) = stableLookup else {
            Issue.record("Expected stable release v0.2.0, got \(stableLookup)")
            return
        }
        #expect(stableInfo.tagName == "v0.2.0")
        #expect(stableInfo.isPrerelease == false)

        // When /releases/latest redirects to /releases (no non-prerelease published), stable-only returns .none.
        StubUpdateURLProtocol.Registry.shared.configure { request in
            let urlString = request.url?.absoluteString ?? ""
            if urlString.contains("api.github.com/") {
                return .response(statusCode: 403, data: Data())
            }
            if urlString == "https://github.com/calebruff/native_macos_yt/releases.atom" {
                return .response(statusCode: 200, data: Data(atomXML.utf8))
            }
            if urlString == "https://github.com/calebruff/native_macos_yt/releases/latest" {
                return .redirect(to: URL(string: "https://github.com/calebruff/native_macos_yt/releases")!)
            }
            if urlString == "https://github.com/calebruff/native_macos_yt/releases" {
                return .response(statusCode: 200, data: Data("<html>All releases</html>".utf8))
            }
            return .response(statusCode: 404, data: Data())
        }

        let noStableLookup = try await client.fetchLatestReleaseLookup(
            includePrereleases: false,
            preferredArchitecture: .arm64
        )
        #expect(noStableLookup == .none)
    }

    @Test("Rate-limit fallback reports .noCompatibleAsset when matching architecture installer is missing")
    func rateLimitFallbackReportsNoCompatibleAssetOnArchMismatch() async throws {
        defer { StubUpdateURLProtocol.Registry.shared.clear() }

        let atomXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <entry>
            <updated>2026-12-15T09:57:19Z</updated>
            <link rel="alternate" href="https://github.com/calebruff/native_macos_yt/releases/tag/v0.2.0"/>
            <title>Vela v0.2.0</title>
            <content type="html">&lt;p&gt;ARM64 build&lt;/p&gt;</content>
          </entry>
        </feed>
        """
        let expandedAssetsHTML = """
        <ul>
          <li><a href="/calebruff/native_macos_yt/releases/download/v0.2.0/Vela-0.2.0-arm64.dmg">Vela-0.2.0-arm64.dmg</a></li>
        </ul>
        """

        StubUpdateURLProtocol.Registry.shared.configure { request in
            let urlString = request.url?.absoluteString ?? ""
            if urlString.contains("api.github.com/") {
                return .response(statusCode: 403, data: Data())
            }
            if urlString == "https://github.com/calebruff/native_macos_yt/releases.atom" {
                return .response(statusCode: 200, data: Data(atomXML.utf8))
            }
            if urlString == "https://github.com/calebruff/native_macos_yt/releases/expanded_assets/v0.2.0" {
                return .response(statusCode: 200, data: Data(expandedAssetsHTML.utf8))
            }
            return .response(statusCode: 404, data: Data())
        }

        let client = makeStubClient()
        let lookup = try await client.fetchLatestReleaseLookup(
            includePrereleases: true,
            preferredArchitecture: .x86_64
        )
        if case let .noCompatibleAsset(tag, version, _) = lookup {
            #expect(tag == "v0.2.0")
            #expect(version == SemanticVersion("0.2.0"))
        } else {
            Issue.record("Expected .noCompatibleAsset on x86_64 for arm64-only fallback release, got \(lookup)")
        }
    }

    @Test("API client sends If-None-Match ETag and serves cached releases on HTTP 304")
    func etagCachingUses304NotModified() async throws {
        defer { StubUpdateURLProtocol.Registry.shared.clear() }

        let json = """
        [
          {
            "tag_name": "v0.2.0",
            "name": "Vela v0.2.0",
            "body": "Cached release",
            "draft": false,
            "prerelease": false,
            "published_at": "2026-12-15T09:57:19Z",
            "html_url": "https://github.com/calebruff/native_macos_yt/releases/tag/v0.2.0",
            "assets": [
              {
                "name": "Vela-0.2.0-arm64.dmg",
                "size": 3687519,
                "browser_download_url": "https://github.com/calebruff/native_macos_yt/releases/download/v0.2.0/Vela-0.2.0-arm64.dmg",
                "digest": "sha256:\(String(repeating: "d", count: 64))"
              }
            ]
          }
        ]
        """

        StubUpdateURLProtocol.Registry.shared.configure { request in
            if request.value(forHTTPHeaderField: "If-None-Match") == "\"v020-etag\"" {
                return .response(statusCode: 304, data: Data())
            }
            return .response(
                statusCode: 200,
                headers: ["Content-Type": "application/json", "ETag": "\"v020-etag\""],
                data: Data(json.utf8)
            )
        }

        let client = makeStubClient()
        let first = try await client.fetchLatestReleaseLookup(includePrereleases: true, preferredArchitecture: .arm64)
        let second = try await client.fetchLatestReleaseLookup(includePrereleases: true, preferredArchitecture: .arm64)

        guard case let .release(firstInfo) = first,
              case let .release(secondInfo) = second else {
            Issue.record("Expected both initial and 304-cached lookups to return .release")
            return
        }
        #expect(firstInfo == secondInfo)
        #expect(secondInfo.tagName == "v0.2.0")

        let recorded = StubUpdateURLProtocol.Registry.shared.requests()
        #expect(recorded.count == 2)
        #expect(recorded[0].value(forHTTPHeaderField: "If-None-Match") == nil)
        #expect(recorded[1].value(forHTTPHeaderField: "If-None-Match") == "\"v020-etag\"")
    }

    @Test("HTTP 403 error is preserved when web fallback also fails")
    func fallbackFailurePreservesRateLimitError() async throws {
        defer { StubUpdateURLProtocol.Registry.shared.clear() }

        StubUpdateURLProtocol.Registry.shared.configure { request in
            let urlString = request.url?.absoluteString ?? ""
            if urlString.contains("api.github.com/") {
                return .response(statusCode: 403, data: Data())
            }
            return .response(statusCode: 503, data: Data())
        }

        let client = makeStubClient()
        do {
            _ = try await client.fetchLatestReleaseLookup(includePrereleases: true, preferredArchitecture: .arm64)
            Issue.record("Expected AppUpdateError.httpError(403)")
        } catch let error as AppUpdateError {
            #expect(error == .httpError(403))
        }
    }

    @Test("DownloadTaskCoordinator delivers cancellation and completed results when cancel or finish races ahead of start")
    func downloadTaskCoordinatorHandlesCancelAndFinishBeforeStart() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-download-coord-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. cancel -> finish -> start must resume immediately with CancellationError without hanging.
        do {
            let coordinator = DownloadTaskCoordinator(
                destinationURL: tempDir.appendingPathComponent("one.dmg"),
                expectedBytes: 100,
                onProgress: { _ in }
            )
            coordinator.cancel()
            coordinator.finish(with: .failure(CancellationError()))
            await #expect(throws: CancellationError.self) {
                _ = try await withCheckedThrowingContinuation { continuation in
                    coordinator.start(with: continuation)
                }
            }
        }

        // 2. cancel -> start without prior delegate finish must resume immediately with CancellationError.
        do {
            let coordinator = DownloadTaskCoordinator(
                destinationURL: tempDir.appendingPathComponent("two.dmg"),
                expectedBytes: 100,
                onProgress: { _ in }
            )
            coordinator.cancel()
            await #expect(throws: CancellationError.self) {
                _ = try await withCheckedThrowingContinuation { continuation in
                    coordinator.start(with: continuation)
                }
            }
        }

        // 3. finish(.success) -> start must deliver the finished file URL immediately.
        do {
            let expectedURL = tempDir.appendingPathComponent("three.dmg")
            let coordinator = DownloadTaskCoordinator(
                destinationURL: expectedURL,
                expectedBytes: 100,
                onProgress: { _ in }
            )
            coordinator.finish(with: .success(expectedURL))
            let delivered = try await withCheckedThrowingContinuation { continuation in
                coordinator.start(with: continuation)
            }
            #expect(delivered == expectedURL)
        }
    }
}
