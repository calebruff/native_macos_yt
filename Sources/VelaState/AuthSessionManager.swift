import Foundation
import Observation
import VelaCore
import WebKit

@MainActor
public protocol CookieStoreProviding: AnyObject {
    func allCookies() async -> [HTTPCookie]
    func deleteCookie(_ cookie: HTTPCookie) async
}

@MainActor
public final class WKHTTPCookieStoreAdapter: CookieStoreProviding {
    private let store: WKHTTPCookieStore

    public init(store: WKHTTPCookieStore = WKWebsiteDataStore.default().httpCookieStore) {
        self.store = store
    }

    public func allCookies() async -> [HTTPCookie] {
        await store.allCookies()
    }

    public func deleteCookie(_ cookie: HTTPCookie) async {
        await store.deleteCookie(cookie)
    }
}

public enum SessionCookieSyncResult: Sendable, Equatable {
    case unchanged
    case cookiesRefreshed
    case accountChanged
    case sessionExpired
}

@MainActor
public protocol AuthSessionProviding: AnyObject, Observable {
    var credentials: AuthCredentials { get }
    var isCheckingSession: Bool { get }
    var isShowingLoginSheet: Bool { get set }
    var isAuthenticated: Bool { get }

    func restoreSession() async
    func syncSessionCookies() async -> SessionCookieSyncResult
    @discardableResult
    func expireSession(expectedNamespace: String?) async -> Bool
    func signOut() async
}

public extension AuthSessionProviding {
    func syncSessionCookies() async -> SessionCookieSyncResult {
        .unchanged
    }

    @discardableResult
    func expireSession(expectedNamespace: String?) async -> Bool {
        false
    }

    @discardableResult
    func expireSession() async -> Bool {
        await expireSession(expectedNamespace: nil)
    }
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

    @ObservationIgnored private let innerTube: any InnerTubeService
    @ObservationIgnored private let snapshotCache: SnapshotCache
    @ObservationIgnored private let thumbnailPipeline: ThumbnailPipeline
    @ObservationIgnored private let cookieStore: any CookieStoreProviding

    @ObservationIgnored private static let revokedNamespacesKey = "revoked_session_namespaces"
    @ObservationIgnored private static let maxStoredRevokedNamespaces = 32

    @ObservationIgnored private var sessionEpoch: UInt64 = 0
    @ObservationIgnored private var isSigningOut = false
    @ObservationIgnored private var signOutTask: Task<Void, Never>?
    @ObservationIgnored public var onAccountWillChange: (@MainActor () -> Void)?

    public init(
        innerTube: any InnerTubeService,
        snapshotCache: SnapshotCache = .shared,
        thumbnailPipeline: ThumbnailPipeline = .shared,
        cookieStore: (any CookieStoreProviding)? = nil
    ) {
        self.innerTube = innerTube
        self.snapshotCache = snapshotCache
        self.thumbnailPipeline = thumbnailPipeline
        self.cookieStore = cookieStore ?? WKHTTPCookieStoreAdapter()
    }

    public func restoreSession() async {
        guard !isSigningOut else { return }

        sessionEpoch &+= 1
        let epoch = sessionEpoch
        isCheckingSession = true
        defer {
            if sessionEpoch == epoch {
                isCheckingSession = false
            }
        }

        let allCookies = await cookieStore.allCookies()
        let revokedNamespaces = await loadRevokedSessionNamespaces()
        guard sessionEpoch == epoch, !isSigningOut, !Task.isCancelled else {
            return
        }

        let previousWasAuthenticated = self.credentials.isAuthenticated
        let previousNamespace = self.credentials.cacheNamespace
        let parsed = Self.extractCredentials(from: allCookies)
        let isRevokedSession: Bool = if parsed.isAuthenticated, let namespace = parsed.cacheNamespace {
            revokedNamespaces.contains(namespace)
        } else {
            false
        }
        let nextCredentials = isRevokedSession ? AuthCredentials(cookieHeader: "") : parsed
        let lostOrSwitchedAccount = previousWasAuthenticated && previousNamespace != nextCredentials.cacheNamespace

        self.credentials = nextCredentials
        if lostOrSwitchedAccount {
            onAccountWillChange?()
        }
        await innerTube.updateCredentials(nextCredentials)

        if isRevokedSession, let namespace = parsed.cacheNamespace {
            await deleteAuthCookiesIfMatching(namespace: namespace, epoch: epoch)
        }

        if sessionEpoch != epoch || isSigningOut {
            await innerTube.updateCredentials(self.credentials)
        }
    }

    public func syncSessionCookies() async -> SessionCookieSyncResult {
        guard !isSigningOut, isAuthenticated else { return .unchanged }

        let epoch = sessionEpoch
        let previousCredentials = self.credentials
        let previousNamespace = previousCredentials.cacheNamespace

        let allCookies = await cookieStore.allCookies()
        let revokedNamespaces = await loadRevokedSessionNamespaces()
        guard sessionEpoch == epoch,
              !isSigningOut,
              !Task.isCancelled,
              self.credentials.cacheNamespace == previousNamespace else {
            return .unchanged
        }

        let parsed = Self.extractCredentials(from: allCookies)
        guard parsed.isAuthenticated else {
            let expired = await transitionToExpiredSession(revokingNamespace: nil)
            return expired ? .sessionExpired : .unchanged
        }

        if let parsedNamespace = parsed.cacheNamespace,
           revokedNamespaces.contains(parsedNamespace) {
            let expired = await transitionToExpiredSession(revokingNamespace: parsedNamespace)
            return expired ? .sessionExpired : .unchanged
        }

        if parsed.cacheNamespace != previousNamespace {
            sessionEpoch &+= 1
            let switchEpoch = sessionEpoch
            self.credentials = parsed
            onAccountWillChange?()
            await innerTube.updateCredentials(parsed)
            if sessionEpoch != switchEpoch || isSigningOut {
                await innerTube.updateCredentials(self.credentials)
                return .unchanged
            }
            return .accountChanged
        }

        if parsed != previousCredentials {
            self.credentials = parsed
            await innerTube.updateCredentials(parsed)
            if sessionEpoch != epoch || isSigningOut {
                await innerTube.updateCredentials(self.credentials)
                return .unchanged
            }
            return .cookiesRefreshed
        }

        return .unchanged
    }

    @discardableResult
    public func expireSession(expectedNamespace: String? = nil) async -> Bool {
        guard !isSigningOut else { return false }
        if let expectedNamespace, !expectedNamespace.isEmpty {
            await recordRevokedSessionNamespace(expectedNamespace)
            guard !isSigningOut, isAuthenticated, credentials.cacheNamespace == expectedNamespace else {
                return false
            }
            return await transitionToExpiredSession(revokingNamespace: expectedNamespace, recordRevocation: false)
        }
        let targetNamespace = credentials.cacheNamespace
        return await transitionToExpiredSession(revokingNamespace: targetNamespace)
    }

    @discardableResult
    private func transitionToExpiredSession(
        revokingNamespace: String?,
        recordRevocation: Bool = true
    ) async -> Bool {
        let wasAuthenticated = self.credentials.isAuthenticated
        sessionEpoch &+= 1
        let epoch = sessionEpoch
        isCheckingSession = false
        let empty = AuthCredentials(cookieHeader: "")
        self.credentials = empty
        if wasAuthenticated {
            onAccountWillChange?()
        }

        if let revokingNamespace, !revokingNamespace.isEmpty {
            if recordRevocation {
                await recordRevokedSessionNamespace(revokingNamespace)
            }
            await deleteAuthCookiesIfMatching(namespace: revokingNamespace, epoch: epoch)
        }

        guard sessionEpoch == epoch, !isSigningOut else {
            await innerTube.updateCredentials(self.credentials)
            return false
        }

        await innerTube.updateCredentials(empty)
        if sessionEpoch != epoch || isSigningOut {
            await innerTube.updateCredentials(self.credentials)
            return false
        }
        return true
    }

    private func loadRevokedSessionNamespaces() async -> [String] {
        await snapshotCache.load([String].self, key: Self.revokedNamespacesKey) ?? []
    }

    private func recordRevokedSessionNamespace(_ namespace: String) async {
        let maxStored = Self.maxStoredRevokedNamespaces
        await snapshotCache.update([String].self, key: Self.revokedNamespacesKey) { existing in
            var namespaces = existing ?? []
            namespaces.removeAll { $0 == namespace }
            namespaces.append(namespace)
            if namespaces.count > maxStored {
                namespaces.removeFirst(namespaces.count - maxStored)
            }
            return namespaces
        }
    }

    private func deleteAuthCookiesIfMatching(namespace: String, epoch: UInt64) async {
        let currentCookies = await cookieStore.allCookies()
        guard sessionEpoch == epoch, !isSigningOut else { return }
        let currentCredentials = Self.extractCredentials(from: currentCookies)
        guard currentCredentials.cacheNamespace == namespace else { return }
        for cookie in currentCookies {
            guard sessionEpoch == epoch, !isSigningOut else { return }
            if Self.isAuthSessionCookieDomain(cookie.domain),
               Self.isAuthSessionCookieName(cookie.name) {
                await cookieStore.deleteCookie(cookie)
            }
        }
    }

    public func signOut() async {
        if let existingTask = signOutTask {
            await existingTask.value
            return
        }

        sessionEpoch &+= 1
        isSigningOut = true
        isCheckingSession = false
        let empty = AuthCredentials(cookieHeader: "")
        self.credentials = empty

        let task = Task { @MainActor in
            defer {
                self.isSigningOut = false
                self.signOutTask = nil
            }

            await self.innerTube.updateCredentials(empty)

            let allCookies = await self.cookieStore.allCookies()
            for cookie in allCookies {
                if Self.isAuthSessionCookieDomain(cookie.domain) {
                    await self.cookieStore.deleteCookie(cookie)
                }
            }

            await self.snapshotCache.clearAll()
            await self.thumbnailPipeline.clearAll()
            if self.credentials == empty {
                await self.innerTube.updateCredentials(empty)
            }
        }
        signOutTask = task
        await task.value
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

    public static func isAuthSessionCookieDomain(_ rawDomain: String) -> Bool {
        var normalized = rawDomain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while normalized.hasPrefix(".") {
            normalized.removeFirst()
        }
        while normalized.hasSuffix(".") {
            normalized.removeLast()
        }
        guard !normalized.isEmpty else { return false }
        let authBaseDomains = ["youtube.com", "google.com", "youtu.be"]
        return authBaseDomains.contains { base in
            normalized == base || normalized.hasSuffix(".\(base)")
        }
    }

    private static let authSessionCookieNames: Set<String> = [
        "SAPISID",
        "APISID",
        "HSID",
        "SSID",
        "SID",
        "SIDCC",
        "LSID",
        "OSID",
        "LOGIN_INFO",
        "ACCOUNT_CHOOSER",
        "__Secure-OSID",
        "__Host-GAPS"
    ]

    public static func isAuthSessionCookieName(_ rawName: String) -> Bool {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return false }
        if authSessionCookieNames.contains(name) {
            return true
        }
        if name.hasPrefix("__Secure-1P") || name.hasPrefix("__Secure-3P") {
            let suffix = String(name.dropFirst("__Secure-1P".count))
            return suffix == "APISID"
                || suffix == "SID"
                || suffix == "SIDCC"
                || suffix == "SIDTS"
                || suffix == "SIDRTS"
                || suffix == "LSID"
        }
        if name.hasPrefix("__Host-1P") || name.hasPrefix("__Host-3P") {
            let suffix = String(name.dropFirst("__Host-1P".count))
            return suffix == "LSID" || suffix == "SID"
        }
        return false
    }
}
