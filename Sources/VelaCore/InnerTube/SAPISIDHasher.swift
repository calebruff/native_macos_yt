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
        self.path = path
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
    public let sapisid: String?
    public let sapisid1p: String?
    public let sapisid3p: String?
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
        self.sapisid = sapisid
        self.sapisid1p = sapisid1p
        self.sapisid3p = sapisid3p
        self.visitorData = visitorData
    }

    public var isAuthenticated: Bool {
        (sapisid?.isEmpty == false) || (sapisid3p?.isEmpty == false)
    }

    public var cacheNamespace: String? {
        guard isAuthenticated else { return nil }
        let raw = "\(sapisid ?? "")|\(sapisid3p ?? "")|\(sapisid1p ?? "")"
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
        var components: [String] = []

        if let primary = nonEmpty(credentials.sapisid) ?? nonEmpty(credentials.sapisid3p) {
            let hash = sha1Hex(timestamp: timestamp, secret: primary, origin: origin)
            components.append("SAPISIDHASH \(timestamp)_\(hash)")
        }
        if let oneP = nonEmpty(credentials.sapisid1p) {
            let hash = sha1Hex(timestamp: timestamp, secret: oneP, origin: origin)
            components.append("SAPISID1PHASH \(timestamp)_\(hash)")
        }
        if let threeP = nonEmpty(credentials.sapisid3p) {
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
