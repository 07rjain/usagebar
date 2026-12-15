import Darwin
import Foundation

public enum OriginDiscoveryError: Error, LocalizedError, Equatable {
  case runtimeFileMissing
  case serverNotRunning(pid: Int32)
  case invalidLocalOrigin
  case invalidRemoteOrigin(String)
  case environmentIdMismatch(expected: String, actual: String?)
  case unexpectedResponse(Int)

  public var errorDescription: String? {
    switch self {
    case .runtimeFileMissing:
      return "Local orchestration server is not running (server-runtime.json not found)."
    case .serverNotRunning(let pid):
      return "Local server (pid \(pid)) is not running."
    case .invalidLocalOrigin:
      return "Local server-runtime.json has an invalid or non-loopback origin."
    case .invalidRemoteOrigin(let detail):
      return "Invalid remote origin: \(detail)"
    case .environmentIdMismatch(let expected, let actual):
      return "Environment ID mismatch (expected \(expected), got \(actual ?? "none"))."
    case .unexpectedResponse(let status):
      return "Origin verification failed (HTTP \(status))."
    }
  }
}

public struct LocalRuntimeState: Sendable, Equatable {
  public let pid: Int32?
  public let origin: URL

  public init(pid: Int32?, origin: URL) {
    self.pid = pid
    self.origin = origin
  }
}

public enum RuntimeDiscovery {
  public static func defaultStateDirectory() -> URL {
    if let envDir = ProcessInfo.processInfo.environment["T3_STATE_DIR"],
      !envDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      return URL(fileURLWithPath: envDir, isDirectory: true)
    }
    return FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".t3/userdata", isDirectory: true)
  }

  public static func parseLocalRuntimeState(
    from data: Data,
    checkProcessAlive: ((Int32) -> Bool)? = nil
  ) throws -> LocalRuntimeState {
    guard let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw OriginDiscoveryError.invalidLocalOrigin
    }

    let pid: Int32?
    if let p = dict["pid"] as? Int, p > 0, p <= Int(Int32.max) {
      pid = Int32(p)
    } else if let p = dict["pid"] as? Double, p > 0, p <= Double(Int32.max) {
      pid = Int32(p)
    } else {
      pid = nil
    }

    if let pid {
      let alive = checkProcessAlive?(pid) ?? isProcessAlive(pid)
      if !alive {
        throw OriginDiscoveryError.serverNotRunning(pid: pid)
      }
    }

    let candidateURL: URL?
    if let originStr = dict["origin"] as? String, let parsed = URL(string: originStr) {
      candidateURL = parsed
    } else if let port = dict["port"] as? Int, port > 0, port <= 65535 {
      let host = normalizeLocalHost(dict["host"] as? String)
      candidateURL = URL(string: "http://\(host):\(port)")
    } else {
      candidateURL = nil
    }

    guard let url = candidateURL, isValidLoopbackOrigin(url) else {
      throw OriginDiscoveryError.invalidLocalOrigin
    }

    return LocalRuntimeState(pid: pid, origin: stripTrailingSlash(url))
  }

  public static func discoverLocalOrigin(
    stateDirectory: URL = defaultStateDirectory(),
    checkProcessAlive: ((Int32) -> Bool)? = nil
  ) throws -> URL {
    let runtimeFile = stateDirectory.appendingPathComponent("server-runtime.json")
    guard FileManager.default.fileExists(atPath: runtimeFile.path) else {
      throw OriginDiscoveryError.runtimeFileMissing
    }
    let data = try Data(contentsOf: runtimeFile)
    return try parseLocalRuntimeState(from: data, checkProcessAlive: checkProcessAlive).origin
  }

  public static func validateRemoteOrigin(_ url: URL?) throws -> URL {
    guard let url else {
      throw OriginDiscoveryError.invalidRemoteOrigin("Missing remote URL.")
    }
    guard url.scheme?.lowercased() == "https" else {
      throw OriginDiscoveryError.invalidRemoteOrigin("Remote URL must use https.")
    }
    guard let host = url.host, !host.isEmpty else {
      throw OriginDiscoveryError.invalidRemoteOrigin("Missing host.")
    }
    guard url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
      throw OriginDiscoveryError.invalidRemoteOrigin("URL must not contain credentials, query, or fragment.")
    }
    guard url.path.isEmpty || url.path == "/" else {
      throw OriginDiscoveryError.invalidRemoteOrigin("URL must be an origin without a path.")
    }
    return stripTrailingSlash(url)
  }

  public static func isValidLoopbackOrigin(_ url: URL) -> Bool {
    guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
      return false
    }
    guard let host = url.host?.lowercased() else { return false }
    let allowedHosts: Set<String> = ["127.0.0.1", "localhost", "::1", "[::1]"]
    guard allowedHosts.contains(host) else { return false }
    guard url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
      return false
    }
    return url.path.isEmpty || url.path == "/"
  }

  public static func isProcessAlive(_ pid: Int32) -> Bool {
    if kill(pid, 0) == 0 { return true }
    return errno == EPERM
  }

  private static func normalizeLocalHost(_ host: String?) -> String {
    guard let raw = host?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
      return "127.0.0.1"
    }
    if raw == "0.0.0.0" || raw == "::" || raw == "[::]" {
      return "127.0.0.1"
    }
    if raw == "::1" {
      return "[::1]"
    }
    return raw
  }

  private static func stripTrailingSlash(_ url: URL) -> URL {
    guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
    if comps.path == "/" { comps.path = "" }
    return comps.url ?? url
  }
}

public final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
  public override init() { super.init() }

  public func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}
