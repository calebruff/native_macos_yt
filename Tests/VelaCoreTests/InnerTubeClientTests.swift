import Foundation
import Testing
@testable import VelaCore

private final class StubInnerTubeURLProtocol: URLProtocol {
    final class Registry: @unchecked Sendable {
        static let shared = Registry()
        private let lock = NSLock()
        private var handler: ((URLRequest) -> (statusCode: Int, data: Data))?
        private var recordedRequests: [URLRequest] = []

        func configure(_ handler: @escaping (URLRequest) -> (statusCode: Int, data: Data)) {
            lock.lock()
            defer { lock.unlock() }
            self.handler = handler
            self.recordedRequests = []
        }

        func clear() {
            lock.lock()
            defer { lock.unlock() }
            self.handler = nil
            self.recordedRequests = []
        }

        func handle(_ request: URLRequest) -> (statusCode: Int, data: Data)? {
            lock.lock()
            defer { lock.unlock() }
            recordedRequests.append(request)
            return handler?(request)
        }

        func requests() -> [URLRequest] {
            lock.lock()
            defer { lock.unlock() }
            return recordedRequests
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "www.youtube.com"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, let result = Registry.shared.handle(request) else {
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

    override func stopLoading() {}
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
}
