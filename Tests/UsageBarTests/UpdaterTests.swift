import Foundation
import UsageBarCore

enum UpdaterTests {
  static func semVerParsingAndComparison() throws {
    let v110 = try unwrap(SemVer(parsing: "v1.1.0"))
    let v120 = try unwrap(SemVer(parsing: "1.2.0"))
    let v121 = try unwrap(SemVer(parsing: "v1.2.1-rc.1"))
    let v200 = try unwrap(SemVer(parsing: "v2.0"))

    try expect(v110 < v120)
    try expect(v120 < v121)
    try expect(v121 < v200)
    try expectEqual(v200.description, "2.0.0")
    try expect(SemVer(parsing: "not-a-version") == nil)
  }

  static func releaseParsingAndSecurityChecks() throws {
    let validJSON = Data(
      #"""
      {
        "tag_name": "v1.3.0",
        "html_url": "https://github.com/07rjain/usagebar/releases/tag/v1.3.0",
        "body": "Faster refresh",
        "assets": [
          {
            "name": "UsageBar-macOS-arm64.zip",
            "browser_download_url": "https://github.com/07rjain/usagebar/releases/download/v1.3.0/UsageBar-macOS-arm64.zip"
          },
          {
            "name": "SHA256SUMS.txt",
            "browser_download_url": "https://github.com/07rjain/usagebar/releases/download/v1.3.0/SHA256SUMS.txt"
          }
        ]
      }
      """#.utf8
    )

    let release = try ReleaseUpdater.parseLatestRelease(from: validJSON)
    try expectEqual(release.tagName, "v1.3.0")
    try expectEqual(release.version, SemVer(major: 1, minor: 3, patch: 0))
    try expectEqual(release.notes, "Faster refresh")
    try expect(release.checksumAssetURL != nil)

    // Untrusted download host must be rejected
    let evilJSON = Data(
      #"""
      {
        "tag_name": "v9.9.9",
        "html_url": "https://github.com/07rjain/usagebar/releases/tag/v9.9.9",
        "assets": [
          {
            "name": "UsageBar-macOS-arm64.zip",
            "browser_download_url": "https://evil.example.com/UsageBar-macOS-arm64.zip"
          }
        ]
      }
      """#.utf8
    )
    try expectThrows({ _ = try ReleaseUpdater.parseLatestRelease(from: evilJSON) }, "Untrusted host must fail")
  }

  static func checksumParsingAndSHA256() throws {
    let payload = Data("usagebar-release-bytes".utf8)
    let digest = ReleaseUpdater.sha256Hex(of: payload)
    let sumsText = """
      0000000000000000000000000000000000000000000000000000000000000000  UsageBar-macOS-arm64.dmg
      \(digest)  UsageBar-macOS-arm64.zip
      """
    let parsed = ReleaseUpdater.parseChecksum(for: "UsageBar-macOS-arm64.zip", from: sumsText)
    try expectEqual(parsed, digest)
    try expect(ReleaseUpdater.parseChecksum(for: "missing.zip", from: sumsText) == nil)
  }
}
