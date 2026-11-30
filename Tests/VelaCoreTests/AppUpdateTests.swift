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
