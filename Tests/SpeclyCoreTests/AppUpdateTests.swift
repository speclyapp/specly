import Foundation
import SpeclyCore
import Testing

@Suite("AppUpdatePolicy — SemVer, Release Assets, SHA-256 & Bundle Guards")
struct AppUpdateTests {
    @Test("SemVer 2.0.0 parsing and ordering including 2-part macOS versions")
    func semverOrdering() {
        #expect(SemanticVersion.parse("0.1") == SemanticVersion(major: 0, minor: 1, patch: 0))
        #expect(SemanticVersion.parse("v0.2.0")! > SemanticVersion.parse("0.1")!)
        #expect(SemanticVersion.parse("0.2.0")! > SemanticVersion.parse("0.2.0-beta.2")!)
        #expect(SemanticVersion.parse("0.2.0-beta.10")! > SemanticVersion.parse("0.2.0-beta.2")!)
        #expect(SemanticVersion.parse("1.0.0+build.42") == SemanticVersion.parse("1.0.0"))
        #expect(SemanticVersion.parse("not-a-version") == nil)
    }

    @Test("Evaluates GitHub Release JSON, matches architecture DMG and SHA256SUMS")
    func evaluatesGitHubRelease() throws {
        let json = Data("""
        {
          "tag_name": "v0.2.0",
          "draft": false,
          "html_url": "https://github.com/speclyapp/specly/releases/tag/v0.2.0",
          "body": "## Highlights\\n- Added GraphQL introspection\\n- Added SSE & WebSocket",
          "assets": [
            {
              "name": "Specly-0.2.0-arm64.dmg",
              "browser_download_url": "https://github.com/speclyapp/specly/releases/download/v0.2.0/Specly-0.2.0-arm64.dmg"
            },
            {
              "name": "Specly-0.2.0-x86_64.dmg",
              "browser_download_url": "https://github.com/speclyapp/specly/releases/download/v0.2.0/Specly-0.2.0-x86_64.dmg"
            },
            {
              "name": "SHA256SUMS",
              "browser_download_url": "https://github.com/speclyapp/specly/releases/download/v0.2.0/SHA256SUMS"
            }
          ]
        }
        """.utf8)

        let arm = try #require(AppUpdatePolicy.evaluateGitHubRelease(data: json, currentVersion: "0.1", arch: "arm64"))
        #expect(arm.version == "0.2.0")
        #expect(arm.dmgAssetName == "Specly-0.2.0-arm64.dmg")
        #expect(arm.checksumURL?.lastPathComponent == "SHA256SUMS")

        let x64 = try #require(AppUpdatePolicy.evaluateGitHubRelease(data: json, currentVersion: "0.1", arch: "x86_64"))
        #expect(x64.dmgAssetName == "Specly-0.2.0-x86_64.dmg")

        // Same or older version returns nil
        #expect(AppUpdatePolicy.evaluateGitHubRelease(data: json, currentVersion: "0.2.0", arch: "arm64") == nil)
        #expect(AppUpdatePolicy.evaluateGitHubRelease(data: json, currentVersion: "0.3.0", arch: "arm64") == nil)
    }

    @Test("Universal Specly.dmg fallback and non-HTTPS rejection")
    func universalFallbackAndHTTPSOnly() throws {
        let json = Data("""
        {
          "tag_name": "v0.1.5",
          "html_url": "https://github.com/speclyapp/specly/releases/tag/v0.1.5",
          "body": "- Bug fixes",
          "assets": [
            {
              "name": "Specly.dmg",
              "browser_download_url": "https://github.com/speclyapp/specly/releases/download/v0.1.5/Specly.dmg"
            },
            {
              "name": "Specly.dmg.sha256",
              "browser_download_url": "https://github.com/speclyapp/specly/releases/download/v0.1.5/Specly.dmg.sha256"
            }
          ]
        }
        """.utf8)

        let info = try #require(AppUpdatePolicy.evaluateGitHubRelease(data: json, currentVersion: "0.1", arch: "arm64"))
        #expect(info.dmgAssetName == "Specly.dmg")
        #expect(info.checksumURL?.lastPathComponent == "Specly.dmg.sha256")

        let insecureJSON = Data("""
        {
          "tag_name": "v0.9.0",
          "html_url": "https://github.com/speclyapp/specly/releases/tag/v0.9.0",
          "assets": [
            { "name": "Specly.dmg", "browser_download_url": "http://evil.example/Specly.dmg" }
          ]
        }
        """.utf8)
        let insecure = try #require(AppUpdatePolicy.evaluateGitHubRelease(data: insecureJSON, currentVersion: "0.1", arch: "arm64"))
        #expect(insecure.dmgURL == nil)
    }

    @Test("Parses single-file .sha256 and multi-line SHA256SUMS manifests")
    func sha256Parsing() {
        let hashA = String(repeating: "a", count: 64)
        let hashB = String(repeating: "b", count: 64)
        let manifest = """
        \(hashA)  Specly-0.2.0-arm64.dmg
        \(hashB) *Specly-0.2.0-x86_64.dmg
        """
        #expect(AppUpdatePolicy.parseSHA256Digest(from: manifest, assetName: "Specly-0.2.0-arm64.dmg") == hashA)
        #expect(AppUpdatePolicy.parseSHA256Digest(from: manifest, assetName: "Specly-0.2.0-x86_64.dmg") == hashB)
        #expect(AppUpdatePolicy.parseSHA256Digest(from: "\(hashA.uppercased())  Specly.dmg\n", assetName: "Specly.dmg") == hashA)
        #expect(AppUpdatePolicy.parseSHA256Digest(from: "invalid-digest Specly.dmg", assetName: "Specly.dmg") == nil)
    }

    @Test("Bundle path safety guard blocks DMG mounts and AppTranslocation")
    func bundleReplaceabilityGuard() {
        #expect(AppUpdatePolicy.isBundlePathReplaceable("/Applications/Specly.app") == true)
        #expect(AppUpdatePolicy.isBundlePathReplaceable("/Users/me/Applications/Specly.app") == true)
        #expect(AppUpdatePolicy.isBundlePathReplaceable("/Volumes/Specly/Specly.app") == false)
        #expect(AppUpdatePolicy.isBundlePathReplaceable("/private/var/folders/xx/AppTranslocation/1234/d/Specly.app") == false)
        #expect(AppUpdatePolicy.isBundlePathReplaceable("/usr/local/bin/specly") == false)
    }

    @Test("Update feed tries Specly proxy first with GitHub fallback and coarse User-Agent")
    func releaseFeedEndpointsAndUserAgent() {
        #expect(AppUpdatePolicy.releaseCheckEndpoints.count == 2)
        #expect(AppUpdatePolicy.releaseCheckEndpoints[0].host == "account.specly.app")
        #expect(AppUpdatePolicy.releaseCheckEndpoints[1].host == "api.github.com")
        #expect(AppUpdatePolicy.updateUserAgent(currentVersion: "0.7.0", arch: "arm64") == "Specly/0.7.0 (arm64)")
    }

    @Test("Release notes parser splits headings, bullets, and paragraphs")
    func releaseNotesBlocks() {
        let md = """
        ## What's New
        - Live GraphQL introspection
        * SSE token streaming
        Plain summary line.
        """
        let blocks = AppUpdatePolicy.parseReleaseNotes(md)
        #expect(blocks == [
            .heading("What's New"),
            .bullet("Live GraphQL introspection"),
            .bullet("SSE token streaming"),
            .paragraph("Plain summary line."),
        ])
    }
}
