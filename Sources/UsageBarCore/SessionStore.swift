import Foundation

public enum SessionStoreError: Error, LocalizedError {
  case missingCredential
  case malformedBootstrap(String)

  public var errorDescription: String? {
    switch self {
    case .missingCredential:
      return "Not paired."
    case .malformedBootstrap(let reason):
      return "Invalid pairing file: \(reason)"
    }
  }
}

public enum LoadedCredential: Sendable, Equatable {
  case session(Session)
  case bootstrap(BootstrapCredential)

  public var environmentId: String {
    switch self {
    case .session(let s): return s.environmentId
    case .bootstrap(let b): return b.environmentId
    }
  }
}

public struct SessionStore: Sendable {
  public let directory: URL

  public init(directory: URL? = nil) {
    if let directory {
      self.directory = directory
    } else {
      self.directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/usagebar", isDirectory: true)
    }
  }

  public func sessionURL(for host: HostID) -> URL {
    directory.appendingPathComponent("\(host.rawValue).session")
  }

  public func bootstrapURL(for host: HostID) -> URL {
    directory.appendingPathComponent("\(host.rawValue).pair")
  }

  public func revokedSessionURL(for host: HostID) -> URL {
    directory.appendingPathComponent("\(host.rawValue).session.revoked")
  }

  public func lockURL() -> URL {
    directory.appendingPathComponent("app.lock")
  }

  public func ensureHardenedDirectory() throws {
    let fm = FileManager.default
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    excludeFromBackup(directory)
  }

  public func hasConfiguration(for host: HostID) -> Bool {
    let fm = FileManager.default
    return fm.fileExists(atPath: bootstrapURL(for: host).path)
      || fm.fileExists(atPath: sessionURL(for: host).path)
  }

  /// Discovers all configured hosts in `~/.config/usagebar` (always putting `.local` first).
  public func listConfiguredHosts() -> [HostID] {
    var hosts = Set<HostID>([.local])
    let fm = FileManager.default
    if let items = try? fm.contentsOfDirectory(atPath: directory.path) {
      for name in items {
        if name.hasPrefix(".") { continue }
        if name.hasSuffix(".session") {
          let raw = String(name.dropLast(".session".count))
          if !raw.isEmpty { hosts.insert(HostID(rawValue: raw)) }
        } else if name.hasSuffix(".pair") {
          let raw = String(name.dropLast(".pair".count))
          if !raw.isEmpty { hosts.insert(HostID(rawValue: raw)) }
        }
      }
    }
    return hosts.sorted()
  }

  /// Returns an existing configured HostID whose credential matches `environmentId`, if any.
  public func configuredHost(forEnvironmentId environmentId: String) -> HostID? {
    for host in listConfiguredHosts() {
      if let loaded = try? loadCredential(for: host), loaded.environmentId == environmentId {
        return host
      }
    }
    return nil
  }

  /// Checks `*.pair` FIRST so dropping a new pairing file always overrides a stale/revoked session.
  public func loadCredential(for host: HostID) throws -> LoadedCredential {
    let fm = FileManager.default
    let pairPath = bootstrapURL(for: host)
    if fm.fileExists(atPath: pairPath.path) {
      hardenFilePermissions(pairPath)
      let data = try Data(contentsOf: pairPath)
      let bootstrap = try decodeBootstrap(data)
      return .bootstrap(bootstrap)
    }

    let sessionPath = sessionURL(for: host)
    if fm.fileExists(atPath: sessionPath.path) {
      hardenFilePermissions(sessionPath)
      let data = try Data(contentsOf: sessionPath)
      let session = try JSONDecoder().decode(Session.self, from: data)
      return .session(session)
    }

    throw SessionStoreError.missingCredential
  }

  public func saveSession(_ session: Session, for host: HostID) throws {
    try ensureHardenedDirectory()
    let data = try JSONEncoder().encode(session)
    let dest = sessionURL(for: host)
    try writePrivateFile(data, to: dest)
  }

  public func saveBootstrap(_ bootstrap: BootstrapCredential, for host: HostID) throws {
    try ensureHardenedDirectory()
    let data = try JSONEncoder().encode(bootstrap)
    let dest = bootstrapURL(for: host)
    try writePrivateFile(data, to: dest)
  }

  public func removeBootstrap(for host: HostID) throws {
    let path = bootstrapURL(for: host)
    if FileManager.default.fileExists(atPath: path.path) {
      try FileManager.default.removeItem(at: path)
    }
  }

  public func forgetHost(_ host: HostID) {
    let fm = FileManager.default
    for url in [sessionURL(for: host), bootstrapURL(for: host), revokedSessionURL(for: host)] {
      if fm.fileExists(atPath: url.path) {
        try? fm.removeItem(at: url)
      }
    }
  }

  public func quarantineSession(for host: HostID) {
    let fm = FileManager.default
    let src = sessionURL(for: host)
    guard fm.fileExists(atPath: src.path) else { return }
    let dst = revokedSessionURL(for: host)
    try? fm.removeItem(at: dst)
    if (try? fm.moveItem(at: src, to: dst)) != nil {
      hardenFilePermissions(dst)
    } else {
      try? fm.removeItem(at: src)
    }
  }

  private func decodeBootstrap(_ data: Data) throws -> BootstrapCredential {
    guard let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw SessionStoreError.malformedBootstrap("Expected JSON object.")
    }
    guard let rawCred = dict["credential"] as? String else {
      throw SessionStoreError.malformedBootstrap("Missing credential.")
    }
    let credential = rawCred.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !credential.isEmpty else {
      throw SessionStoreError.malformedBootstrap("Empty credential.")
    }
    guard let rawEnvId = dict["environmentId"] as? String else {
      throw SessionStoreError.malformedBootstrap("Missing environmentId.")
    }
    let envId = rawEnvId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !envId.isEmpty else {
      throw SessionStoreError.malformedBootstrap("Empty environmentId.")
    }
    let url: URL?
    if let urlString = dict["url"] as? String,
      !urlString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      guard let parsed = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)) else {
        throw SessionStoreError.malformedBootstrap("Invalid url.")
      }
      url = parsed
    } else {
      url = nil
    }
    let label = (dict["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let allowAuto = dict["allowPeerAutoPair"] as? Bool
    return BootstrapCredential(
      credential: credential,
      environmentId: envId,
      url: url,
      label: label?.isEmpty == true ? nil : label,
      allowPeerAutoPair: allowAuto
    )
  }

  private func writePrivateFile(_ data: Data, to destination: URL) throws {
    let tmp = directory.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
    let fm = FileManager.default
    let fd = open(tmp.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
    guard fd >= 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    var writeError: Error?
    data.withUnsafeBytes { rawBuffer in
      guard let base = rawBuffer.baseAddress else { return }
      var offset = 0
      while offset < rawBuffer.count {
        let written = write(fd, base.advanced(by: offset), rawBuffer.count - offset)
        if written < 0 {
          if errno == EINTR { continue }
          writeError = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
          break
        }
        offset += written
      }
    }
    _ = fchmod(fd, 0o600)
    close(fd)
    if let writeError {
      try? fm.removeItem(at: tmp)
      throw writeError
    }
    excludeFromBackup(tmp)
    _ = try fm.replaceItemAt(destination, withItemAt: tmp)
    hardenFilePermissions(destination)
  }

  private func hardenFilePermissions(_ url: URL) {
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    excludeFromBackup(url)
  }

  private func excludeFromBackup(_ url: URL) {
    var mutableURL = url
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? mutableURL.setResourceValues(values)
  }
}
