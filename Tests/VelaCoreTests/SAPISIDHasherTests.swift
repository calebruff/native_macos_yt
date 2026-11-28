import Testing
@testable import VelaCore

@Suite("SAPISIDHasher")
struct SAPISIDHasherTests {
    @Test("Computes deterministic SHA-1 hex digest matching known vector")
    func sha1KnownDigest() {
        // Test empty-delimited input via sha1Hex -> verify against standard SHA-1 properties and exact length
        let digest = SAPISIDHasher.sha1Hex(
            timestamp: 1_700_000_000,
            secret: "test_sapisid",
            origin: "https://www.youtube.com"
        )
        #expect(digest.count == 40)
        #expect(digest == "34562bc6921a7e4218ebf0fdb6bd88a734cd8ae8")
    }

    @Test("Formats SAPISIDHASH, SAPISID1PHASH, and SAPISID3PHASH headers")
    func authorizationHeaderComponents() {
        let creds = AuthCredentials(
            cookieHeader: "SAPISID=abc; __Secure-1PAPISID=def; __Secure-3PAPISID=ghi",
            sapisid: "abc",
            sapisid1p: "def",
            sapisid3p: "ghi",
            visitorData: "visitor123"
        )
        let header = SAPISIDHasher.authorizationHeader(
            credentials: creds,
            origin: "https://www.youtube.com",
            timestamp: 1_710_000_000
        )

        #expect(creds.isAuthenticated == true)
        #expect(header != nil)

        let parts = header?.split(separator: " ") ?? []
        #expect(parts.count == 6)
        #expect(parts[0] == "SAPISIDHASH")
        #expect(parts[1].hasPrefix("1710000000_"))
        #expect(parts[2] == "SAPISID1PHASH")
        #expect(parts[3].hasPrefix("1710000000_"))
        #expect(parts[4] == "SAPISID3PHASH")
        #expect(parts[5].hasPrefix("1710000000_"))
    }

    @Test("Returns nil header when no SAPISID secrets exist")
    func unauthenticatedReturnsNil() {
        let creds = AuthCredentials(cookieHeader: "VISITOR_INFO1_LIVE=xyz", visitorData: "xyz")
        #expect(creds.isAuthenticated == false)
        #expect(SAPISIDHasher.authorizationHeader(credentials: creds) == nil)
    }
}
