import CryptoKit
import Foundation

public struct AuthCookie: Sendable, Equatable {
    public let name: String
    public let value: String
    public let domain: String
    public let path: String
    public let isSecure: Bool
    public let expiresDate: Date?
    public let isHostOnly: Bool

    public init(
        name: String,
        value: String,
        domain: String,
        path: String = "/",
        isSecure: Bool = true,
        expiresDate: Date? = nil,
        isHostOnly: Bool = false
    ) {
        self.name = name
        self.value = value
        self.domain = domain
        let trimmedPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        self.path = trimmedPath.isEmpty ? "/" : trimmedPath
        self.isSecure = isSecure
        self.expiresDate = expiresDate
        self.isHostOnly = isHostOnly
    }

    public var normalizedDomain: String {
        let lower = domain.lowercased()
        return lower.hasPrefix(".") ? String(lower.dropFirst()) : lower
    }

    public func matchesDomain(host targetHost: String) -> Bool {
        let host = targetHost.lowercased()
        let cookieDomain = normalizedDomain
        guard !host.isEmpty, !cookieDomain.isEmpty else { return false }
        if isHostOnly {
            return host == cookieDomain
        }
        return host == cookieDomain || host.hasSuffix(".\(cookieDomain)")
    }

    public func matches(url: URL, now: Date = Date()) -> Bool {
        if let expiresDate, expiresDate <= now {
            return false
        }

        let scheme = url.scheme?.lowercased() ?? ""
        guard scheme == "https" || scheme == "http" else { return false }
        if isSecure && scheme != "https" {
            return false
        }

        guard let targetHost = url.host, matchesDomain(host: targetHost) else {
            return false
        }

        let targetPath = url.path.isEmpty ? "/" : url.path
        let cookiePath = path.isEmpty ? "/" : path
        if targetPath == cookiePath {
            return true
        }
        guard targetPath.hasPrefix(cookiePath) else {
            return false
        }
        return cookiePath.hasSuffix("/") || targetPath.dropFirst(cookiePath.count).first == "/"
    }
}

public struct AuthCredentials: Sendable, Equatable {
    public static let defaultInnerTubeURL = URL(string: "https://www.youtube.com/youtubei/v1/")!

    public let cookieHeader: String
    public let cookies: [AuthCookie]
    private let storedSapisid: String?
    private let storedSapisid1p: String?
    private let storedSapisid3p: String?
    public let visitorData: String?

    public init(
        cookieHeader: String,
        sapisid: String? = nil,
        sapisid1p: String? = nil,
        sapisid3p: String? = nil,
        visitorData: String? = nil,
        cookies: [AuthCookie] = []
    ) {
        self.cookieHeader = cookieHeader
        self.cookies = cookies
        self.storedSapisid = sapisid
        self.storedSapisid1p = sapisid1p
        self.storedSapisid3p = sapisid3p
        self.visitorData = visitorData
    }

    public var sapisid: String? {
        activeSapisid(at: Date())
    }

    public var sapisid1p: String? {
        activeSapisid1p(at: Date())
    }

    public var sapisid3p: String? {
        activeSapisid3p(at: Date())
    }

    public var isAuthenticated: Bool {
        isAuthenticated(at: Date())
    }

    public func activeSapisid(at now: Date) -> String? {
        guard !cookies.isEmpty else { return storedSapisid }
        return Self.matchingCookies(cookies, for: Self.defaultInnerTubeURL, now: now)
            .first(where: { $0.name == "SAPISID" })?.value
    }

    public func activeSapisid1p(at now: Date) -> String? {
        guard !cookies.isEmpty else { return storedSapisid1p }
        return Self.matchingCookies(cookies, for: Self.defaultInnerTubeURL, now: now)
            .first(where: { $0.name == "__Secure-1PAPISID" })?.value
    }

    public func activeSapisid3p(at now: Date) -> String? {
        guard !cookies.isEmpty else { return storedSapisid3p }
        return Self.matchingCookies(cookies, for: Self.defaultInnerTubeURL, now: now)
            .first(where: { $0.name == "__Secure-3PAPISID" })?.value
    }

    public func isAuthenticated(at now: Date) -> Bool {
        (activeSapisid(at: now)?.isEmpty == false) || (activeSapisid3p(at: now)?.isEmpty == false)
    }

    public var cacheNamespace: String? {
        cacheNamespace(at: Date())
    }

    public func cacheNamespace(at now: Date) -> String? {
        guard isAuthenticated(at: now) else { return nil }
        let raw = "\(activeSapisid(at: now) ?? "")|\(activeSapisid3p(at: now) ?? "")|\(activeSapisid1p(at: now) ?? "")"
        let digest = SHA256.hash(data: Data(raw.utf8))
        let prefix = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return "acct_\(prefix)"
    }

    public func cookieHeader(for url: URL, now: Date = Date()) -> String {
        guard !cookies.isEmpty else { return cookieHeader }
        let matched = Self.matchingCookies(cookies, for: url, now: now)
        return matched
            .map { "\($0.name)=\($0.value)" }
            .joined(separator: "; ")
    }

    private func seededBaseCookies(for targetURL: URL) -> [AuthCookie] {
        guard cookies.isEmpty else { return cookies }
        let defaultDomain = ".youtube.com"
        var parsed: [AuthCookie] = []
        var seenNames: Set<String> = []
        for pair in cookieHeader.split(separator: ";") {
            let trimmed = pair.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let eqIdx = trimmed.firstIndex(of: "=") else { continue }
            let name = String(trimmed[..<eqIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let value = String(trimmed[trimmed.index(after: eqIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !value.isEmpty, seenNames.insert(name).inserted else { continue }
            parsed.append(
                AuthCookie(
                    name: name,
                    value: value,
                    domain: defaultDomain,
                    path: "/",
                    isSecure: true,
                    expiresDate: nil,
                    isHostOnly: false
                )
            )
        }
        let fallbackSecrets: [(String, String?)] = [
            ("SAPISID", storedSapisid),
            ("__Secure-1PAPISID", storedSapisid1p),
            ("__Secure-3PAPISID", storedSapisid3p)
        ]
        for (name, value) in fallbackSecrets {
            if let value, !value.isEmpty, seenNames.insert(name).inserted {
                parsed.append(
                    AuthCookie(
                        name: name,
                        value: value,
                        domain: defaultDomain,
                        path: "/",
                        isSecure: true,
                        expiresDate: nil,
                        isHostOnly: false
                    )
                )
            }
        }
        _ = targetURL
        return parsed
    }

    public func mergingResponseCookies(
        _ responseCookies: [HTTPCookie],
        for responseURL: URL,
        targetURL: URL = AuthCredentials.defaultInnerTubeURL,
        now: Date = Date()
    ) -> AuthCredentials {
        guard !responseCookies.isEmpty,
              let responseHost = responseURL.host, !responseHost.isEmpty,
              let targetHost = targetURL.host, !targetHost.isEmpty else {
            return self
        }

        let isHTTPSResponse = responseURL.scheme?.lowercased() == "https"
        let lowerResponseHost = responseHost.lowercased()

        // Prune expired cookies from existing store first.
        var merged = seededBaseCookies(for: targetURL).filter { cookie in
            cookie.expiresDate.map { $0 > now } ?? true
        }

        for cookie in responseCookies {
            if cookie.isSecure && !isHTTPSResponse {
                continue
            }
            if cookie.name.hasPrefix("__Secure-") {
                guard cookie.isSecure && isHTTPSResponse else {
                    continue
                }
            }

            let isHostOnly = !cookie.domain.hasPrefix(".")
            let authCookie = AuthCookie(
                name: cookie.name,
                value: cookie.value,
                domain: cookie.domain,
                path: cookie.path,
                isSecure: cookie.isSecure,
                expiresDate: cookie.expiresDate,
                isHostOnly: isHostOnly
            )

            if cookie.name.hasPrefix("__Host-") {
                let rawPath = cookie.path.trimmingCharacters(in: .whitespacesAndNewlines)
                guard cookie.isSecure,
                      isHTTPSResponse,
                      isHostOnly,
                      authCookie.normalizedDomain == lowerResponseHost,
                      rawPath == "/" else {
                    continue
                }
            }

            guard authCookie.matchesDomain(host: responseHost),
                  authCookie.matchesDomain(host: targetHost) else {
                continue
            }

            merged.removeAll { existing in
                existing.name == authCookie.name
                    && existing.normalizedDomain == authCookie.normalizedDomain
                    && existing.path == authCookie.path
                    && existing.isHostOnly == authCookie.isHostOnly
            }

            let isUnexpired = authCookie.expiresDate.map { $0 > now } ?? true
            if isUnexpired && !authCookie.value.isEmpty {
                merged.append(authCookie)
            }
        }

        let matched = Self.matchingCookies(merged, for: targetURL, now: now)
        let header = matched
            .map { "\($0.name)=\($0.value)" }
            .joined(separator: "; ")

        return AuthCredentials(
            cookieHeader: header,
            sapisid: matched.first(where: { $0.name == "SAPISID" })?.value,
            sapisid1p: matched.first(where: { $0.name == "__Secure-1PAPISID" })?.value,
            sapisid3p: matched.first(where: { $0.name == "__Secure-3PAPISID" })?.value,
            visitorData: matched.first(where: { $0.name == "VISITOR_INFO1_LIVE" })?.value ?? visitorData,
            cookies: merged
        )
    }

    public static func matchingCookies(
        _ cookies: [AuthCookie],
        for url: URL,
        now: Date = Date()
    ) -> [AuthCookie] {
        cookies
            .filter { $0.matches(url: url, now: now) }
            .sorted { lhs, rhs in
                let lhsPathLen = lhs.path.isEmpty ? 1 : lhs.path.count
                let rhsPathLen = rhs.path.isEmpty ? 1 : rhs.path.count
                if lhsPathLen != rhsPathLen {
                    return lhsPathLen > rhsPathLen
                }
                if lhs.isHostOnly != rhs.isHostOnly {
                    return lhs.isHostOnly && !rhs.isHostOnly
                }
                let lhsDomLen = lhs.normalizedDomain.count
                let rhsDomLen = rhs.normalizedDomain.count
                if lhsDomLen != rhsDomLen {
                    return lhsDomLen > rhsDomLen
                }
                if lhs.name != rhs.name {
                    return lhs.name < rhs.name
                }
                return lhs.value < rhs.value
            }
    }
}

public enum SAPISIDHasher {
    public static func authorizationHeader(
        credentials: AuthCredentials,
        origin: String = "https://www.youtube.com",
        timestamp: Int = Int(Date().timeIntervalSince1970)
    ) -> String? {
        let now = Date()
        guard credentials.isAuthenticated(at: now) else { return nil }
        var components: [String] = []

        let sapisid = nonEmpty(credentials.activeSapisid(at: now))
        let oneP = nonEmpty(credentials.activeSapisid1p(at: now))
        let threeP = nonEmpty(credentials.activeSapisid3p(at: now))

        if let primary = sapisid ?? threeP {
            let hash = sha1Hex(timestamp: timestamp, secret: primary, origin: origin)
            components.append("SAPISIDHASH \(timestamp)_\(hash)")
        }
        if let oneP {
            let hash = sha1Hex(timestamp: timestamp, secret: oneP, origin: origin)
            components.append("SAPISID1PHASH \(timestamp)_\(hash)")
        }
        if let threeP {
            let hash = sha1Hex(timestamp: timestamp, secret: threeP, origin: origin)
            components.append("SAPISID3PHASH \(timestamp)_\(hash)")
        }

        return components.isEmpty ? nil : components.joined(separator: " ")
    }

    public static func sha1Hex(timestamp: Int, secret: String, origin: String) -> String {
        let payload = "\(timestamp) \(secret) \(origin)"
        let digest = Insecure.SHA1.hash(data: Data(payload.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}
