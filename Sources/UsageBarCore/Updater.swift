import CryptoKit
import Foundation

public struct SemVer: Comparable, Sendable, Equatable, CustomStringConvertible {
  public let major: Int
  public let minor: Int
  public let patch: Int

  public var description: String { "\(major).\(minor).\(patch)" }

  public init(major: Int, minor: Int, patch: Int) {
    self.major = major
    self.minor = minor
    self.patch = patch
  }

  public init?(parsing raw: String) {
    var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
      trimmed.removeFirst()
    }
    if let dash = trimmed.firstIndex(of: "-") {
      trimmed = String(trimmed[..<dash])
    }
    if let plus = trimmed.firstIndex(of: "+") {
      trimmed = String(trimmed[..<plus])
    }
    let parts = trimmed.split(separator: ".")
    guard parts.count >= 2, parts.count <= 3,
      let maj = Int(parts[0]), maj >= 0,
      let min = Int(parts[1]), min >= 0
    else {
      return nil
    }
    let pat: Int
    if parts.count == 3 {
      guard let p = Int(parts[2]), p >= 0 else { return nil }
      pat = p
    } else {
      pat = 0
    }
    self.major = maj
    self.minor = min
    self.patch = pat
  }

  public static func < (lhs: SemVer, rhs: SemVer) -> Bool {
    if lhs.major != rhs.major { return lhs.major < rhs.major }
    if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
    return lhs.patch < rhs.patch
  }
}

public struct ReleaseInfo: Sendable, Equatable {
  public let tagName: String
  public let version: SemVer
  public let htmlURL: URL
  public let zipAssetURL: URL
  public let checksumAssetURL: URL?
  public let notes: String?

  public init(
    tagName: String,
    version: SemVer,
    htmlURL: URL,
    zipAssetURL: URL,
    checksumAssetURL: URL?,
    notes: String?
  ) {
    self.tagName = tagName
    self.version = version
    self.htmlURL = htmlURL
    self.zipAssetURL = zipAssetURL
    self.checksumAssetURL = checksumAssetURL
    self.notes = notes
  }
}

public enum UpdaterError: Error, LocalizedError, Equatable {
  case invalidReleasePayload
  case missingAsset(String)
  case untrustedDownloadURL
  case httpStatus(Int)
  case checksumMissing
  case checksumMismatch(expected: String, actual: String)
  case extractionFailed(String)
  case bundleValidationFailed(String)

  public var errorDescription: String? {
    switch self {
    case .invalidReleasePayload:
      return "Could not parse GitHub release metadata."
    case .missingAsset(let name):
      return "Release is missing \(name)."
    case .untrustedDownloadURL:
      return "Release asset URL failed host verification."
    case .httpStatus(let code):
      return "GitHub returned HTTP \(code)."
    case .checksumMissing:
      return "SHA256SUMS.txt did not contain a checksum for this asset."
    case .checksumMismatch:
      return "Downloaded file failed SHA-256 checksum verification."
    case .extractionFailed(let detail):
      return "Failed to extract update: \(detail)"
    case .bundleValidationFailed(let detail):
      return "Downloaded app failed verification: \(detail)"
    }
  }
}

public enum ReleaseUpdater {
  public static let defaultRepo = "07rjain/usagebar"
  public static let zipAssetName = "UsageBar-macOS-arm64.zip"
  public static let checksumAssetName = "SHA256SUMS.txt"
  public static let expectedBundleId = "wtf.subdomain.usagebar"

  public static func currentAppVersion(bundle: Bundle = .main) -> String {
    (bundle.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.0.0"
  }

  public static func parseLatestRelease(from data: Data) throws -> ReleaseInfo {
    guard let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let tag = dict["tag_name"] as? String,
      let version = SemVer(parsing: tag),
      let htmlStr = dict["html_url"] as? String,
      let htmlURL = URL(string: htmlStr),
      let assets = dict["assets"] as? [[String: Any]]
    else {
      throw UpdaterError.invalidReleasePayload
    }

    var zipURL: URL?
    var sumURL: URL?
    for asset in assets {
      guard let name = asset["name"] as? String,
        let dl = asset["browser_download_url"] as? String,
        let url = URL(string: dl)
      else { continue }
      if name == zipAssetName { zipURL = url }
      if name == checksumAssetName { sumURL = url }
    }

    guard let validZip = zipURL else {
      throw UpdaterError.missingAsset(zipAssetName)
    }
    guard isTrustedGitHubDownloadURL(validZip) else {
      throw UpdaterError.untrustedDownloadURL
    }
    if let sumURL, !isTrustedGitHubDownloadURL(sumURL) {
      throw UpdaterError.untrustedDownloadURL
    }

    let notes = (dict["body"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    return ReleaseInfo(
      tagName: tag,
      version: version,
      htmlURL: htmlURL,
      zipAssetURL: validZip,
      checksumAssetURL: sumURL,
      notes: notes?.isEmpty == true ? nil : notes
    )
  }

  public static func isTrustedGitHubDownloadURL(_ url: URL) -> Bool {
    guard url.scheme?.lowercased() == "https",
      let host = url.host?.lowercased()
    else {
      return false
    }
    return host == "github.com"
      || host == "objects.githubusercontent.com"
      || host == "release-assets.githubusercontent.com"
  }

  public static func parseChecksum(for assetName: String, from text: String) -> String? {
    for rawLine in text.split(whereSeparator: \.isNewline) {
      let line = rawLine.trimmingCharacters(in: .whitespaces)
      if line.isEmpty { continue }
      let parts = line.split(whereSeparator: \.isWhitespace)
      guard parts.count >= 2 else { continue }
      let digest = String(parts[0]).lowercased()
      let file = String(parts[1]).trimmingCharacters(in: CharacterSet(charactersIn: "*"))
      if file == assetName, digest.count == 64, digest.allSatisfy({ $0.isHexDigit }) {
        return digest
      }
    }
    return nil
  }

  public static func sha256Hex(of data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  public static func fetchLatestRelease(
    repo: String = defaultRepo,
    currentVersion: String = currentAppVersion()
  ) async throws -> ReleaseInfo {
    guard let url = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") else {
      throw UpdaterError.invalidReleasePayload
    }
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 15
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }

    var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
    req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    req.setValue("UsageBar/\(currentVersion)", forHTTPHeaderField: "User-Agent")

    let (data, response) = try await session.data(for: req)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard status == 200 else {
      throw UpdaterError.httpStatus(status)
    }
    return try parseLatestRelease(from: data)
  }

  /// Downloads, verifies SHA-256 + codesign + bundle ID, and returns the path to the staged `.app`.
  public static func downloadAndStageUpdate(
    release: ReleaseInfo,
    currentVersion: String = currentAppVersion()
  ) async throws -> (stagingDir: URL, stagedApp: URL) {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 30
    config.timeoutIntervalForResource = 120
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }

    func fetchBytes(_ url: URL) async throws -> Data {
      var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
      req.setValue("UsageBar/\(currentVersion)", forHTTPHeaderField: "User-Agent")
      let (data, response) = try await session.data(for: req)
      let status = (response as? HTTPURLResponse)?.statusCode ?? 0
      guard status == 200 else { throw UpdaterError.httpStatus(status) }
      return data
    }

    let zipData = try await fetchBytes(release.zipAssetURL)

    if let sumURL = release.checksumAssetURL {
      let sumData = try await fetchBytes(sumURL)
      let sumText = String(decoding: sumData, as: UTF8.self)
      guard let expected = parseChecksum(for: zipAssetName, from: sumText) else {
        throw UpdaterError.checksumMissing
      }
      let actual = sha256Hex(of: zipData)
      guard actual == expected else {
        throw UpdaterError.checksumMismatch(expected: expected, actual: actual)
      }
    }

    let fm = FileManager.default
    let stagingDir = fm.temporaryDirectory
      .appendingPathComponent("usagebar-update-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)

    let zipPath = stagingDir.appendingPathComponent(zipAssetName)
    let extractDir = stagingDir.appendingPathComponent("extracted", isDirectory: true)
    try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
    try zipData.write(to: zipPath, options: .atomic)

    try runProcess("/usr/bin/ditto", ["-x", "-k", zipPath.path, extractDir.path])

    let stagedApp = extractDir.appendingPathComponent("UsageBar.app", isDirectory: true)
    let plistURL = stagedApp.appendingPathComponent("Contents/Info.plist")
    let execURL = stagedApp.appendingPathComponent("Contents/MacOS/UsageBar")
    guard fm.fileExists(atPath: plistURL.path), fm.isExecutableFile(atPath: execURL.path) else {
      try? fm.removeItem(at: stagingDir)
      throw UpdaterError.bundleValidationFailed("UsageBar.app bundle is incomplete.")
    }

    guard let plistData = try? Data(contentsOf: plistURL),
      let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
      plist["CFBundleIdentifier"] as? String == expectedBundleId
    else {
      try? fm.removeItem(at: stagingDir)
      throw UpdaterError.bundleValidationFailed("Bundle identifier mismatch.")
    }

    // Clear any quarantine flag and verify code signature strictly
    _ = try? runProcess("/usr/bin/xattr", ["-dr", "com.apple.quarantine", stagedApp.path])
    do {
      try runProcess("/usr/bin/codesign", ["--verify", "--deep", "--strict", stagedApp.path])
    } catch {
      try? fm.removeItem(at: stagingDir)
      throw UpdaterError.bundleValidationFailed("Code signature verification failed.")
    }

    return (stagingDir, stagedApp)
  }

  /// Launches a detached helper that waits for this process to exit, atomically swaps the `.app`, and relaunches it.
  public static func scheduleSwapAndRelaunch(
    stagedApp: URL,
    stagingDir: URL,
    destinationApp: URL,
    currentPID: Int32 = ProcessInfo.processInfo.processIdentifier
  ) throws {
    let script = """
      pid="$1"
      src="$2"
      dst="$3"
      tmp="$4"
      i=0
      while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 100 ]; do
        sleep 0.1
        i=$((i + 1))
      done
      mkdir -p "$(dirname "$dst")"
      backup="${dst}.old.$$"
      if [ -e "$dst" ]; then
        mv "$dst" "$backup" || exit 1
      fi
      if mv "$src" "$dst"; then
        [ -e "$backup" ] && rm -rf "$backup"
      else
        [ -e "$backup" ] && mv "$backup" "$dst"
        exit 1
      fi
      rm -rf "$tmp"
      /usr/bin/open "$dst"
      """

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/bin/sh")
    proc.arguments = ["-c", script, "usagebar-updater", String(currentPID), stagedApp.path, destinationApp.path, stagingDir.path]
    proc.standardInput = FileHandle.nullDevice
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    try proc.run()
  }

  private static func runProcess(_ path: String, _ args: [String]) throws {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: path)
    proc.arguments = args
    let errPipe = Pipe()
    proc.standardError = errPipe
    proc.standardOutput = FileHandle.nullDevice
    try proc.run()
    proc.waitUntilExit()
    if proc.terminationStatus != 0 {
      let msg = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      throw UpdaterError.extractionFailed(msg.isEmpty ? "exit \(proc.terminationStatus)" : msg)
    }
  }
}
