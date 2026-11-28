import CryptoKit
import Foundation

public struct AuthCredentials: Sendable, Equatable {
    public let cookieHeader: String
    public let sapisid: String?
    public let sapisid1p: String?
    public let sapisid3p: String?
    public let visitorData: String?

    public init(
        cookieHeader: String,
        sapisid: String? = nil,
        sapisid1p: String? = nil,
        sapisid3p: String? = nil,
        visitorData: String? = nil
    ) {
        self.cookieHeader = cookieHeader
        self.sapisid = sapisid
        self.sapisid1p = sapisid1p
        self.sapisid3p = sapisid3p
        self.visitorData = visitorData
    }

    public var isAuthenticated: Bool {
        (sapisid?.isEmpty == false) || (sapisid3p?.isEmpty == false)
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
