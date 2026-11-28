import Foundation
import Observation
import VelaCore
import WebKit

@MainActor
public protocol AuthSessionProviding: AnyObject, Observable {
    var credentials: AuthCredentials { get }
    var isCheckingSession: Bool { get }
    var isShowingLoginSheet: Bool { get set }
    var isAuthenticated: Bool { get }

    func restoreSession() async
    func signOut() async
}

@MainActor
@Observable
public final class AuthSessionManager: AuthSessionProviding {
    public private(set) var credentials = AuthCredentials(cookieHeader: "")
    public private(set) var isCheckingSession = true
    public var isShowingLoginSheet = false

    public var isAuthenticated: Bool {
        credentials.isAuthenticated
    }

    private let innerTube: any InnerTubeService
    private let snapshotCache: SnapshotCache
    private let thumbnailPipeline: ThumbnailPipeline

    public init(
        innerTube: any InnerTubeService,
        snapshotCache: SnapshotCache = .shared,
        thumbnailPipeline: ThumbnailPipeline = .shared
    ) {
        self.innerTube = innerTube
        self.snapshotCache = snapshotCache
        self.thumbnailPipeline = thumbnailPipeline
    }

    public func restoreSession() async {
        isCheckingSession = true
        defer { isCheckingSession = false }

        let allCookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        let parsed = Self.extractCredentials(from: allCookies)
        self.credentials = parsed
        await innerTube.updateCredentials(parsed)
    }

    public func signOut() async {
        let empty = AuthCredentials(cookieHeader: "")
        self.credentials = empty
        await innerTube.updateCredentials(empty)

        let store = WKWebsiteDataStore.default().httpCookieStore
        let allCookies = await store.allCookies()
        for cookie in allCookies {
            let domain = cookie.domain.lowercased()
            if domain.contains("youtube.com") || domain.contains("google.com") || domain.contains("youtu.be") {
                await store.deleteCookie(cookie)
            }
        }

        await snapshotCache.clearAll()
        await thumbnailPipeline.clearAll()
    }

    public static func extractCredentials(
        from cookies: [HTTPCookie],
        for targetURL: URL = AuthCredentials.defaultInnerTubeURL,
        now: Date = Date()
    ) -> AuthCredentials {
        var authCookies: [AuthCookie] = []
        authCookies.reserveCapacity(cookies.count)

        for cookie in cookies {
            let authCookie = AuthCookie(
                name: cookie.name,
                value: cookie.value,
                domain: cookie.domain,
                path: cookie.path,
                isSecure: cookie.isSecure,
                expiresDate: cookie.expiresDate,
                isHostOnly: !cookie.domain.hasPrefix(".")
            )
            if let expiry = authCookie.expiresDate, expiry <= now {
                continue
            }
            if let host = targetURL.host, authCookie.matchesDomain(host: host) {
                authCookies.append(authCookie)
            }
        }

        let matched = AuthCredentials.matchingCookies(authCookies, for: targetURL, now: now)
        let cookieHeader = matched
            .map { "\($0.name)=\($0.value)" }
            .joined(separator: "; ")

        return AuthCredentials(
            cookieHeader: cookieHeader,
            sapisid: matched.first(where: { $0.name == "SAPISID" })?.value,
            sapisid1p: matched.first(where: { $0.name == "__Secure-1PAPISID" })?.value,
            sapisid3p: matched.first(where: { $0.name == "__Secure-3PAPISID" })?.value,
            visitorData: matched.first(where: { $0.name == "VISITOR_INFO1_LIVE" })?.value,
            cookies: authCookies
        )
    }
}
