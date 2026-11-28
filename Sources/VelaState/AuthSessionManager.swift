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
        let store = WKWebsiteDataStore.default().httpCookieStore
        let allCookies = await store.allCookies()
        for cookie in allCookies {
            let domain = cookie.domain.lowercased()
            if domain.contains("youtube.com") || domain.contains("google.com") || domain.contains("youtu.be") {
                await store.deleteCookie(cookie)
            }
        }

        let empty = AuthCredentials(cookieHeader: "")
        self.credentials = empty
        await innerTube.updateCredentials(empty)
        await snapshotCache.clearAll()
        await thumbnailPipeline.clearAll()
    }

    public static func extractCredentials(from cookies: [HTTPCookie]) -> AuthCredentials {
        var byName: [String: HTTPCookie] = [:]
        for cookie in cookies {
            let domain = cookie.domain.lowercased()
            guard domain == "youtube.com" || domain.hasSuffix(".youtube.com") else {
                continue
            }
            if let expiry = cookie.expiresDate, expiry < Date() {
                continue
            }
            byName[cookie.name] = cookie
        }

        let cookieHeader = byName
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.value)" }
            .joined(separator: "; ")

        return AuthCredentials(
            cookieHeader: cookieHeader,
            sapisid: byName["SAPISID"]?.value,
            sapisid1p: byName["__Secure-1PAPISID"]?.value,
            sapisid3p: byName["__Secure-3PAPISID"]?.value,
            visitorData: byName["VISITOR_INFO1_LIVE"]?.value
        )
    }
}
