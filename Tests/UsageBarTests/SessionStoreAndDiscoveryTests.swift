import Foundation
import UsageBarCore

enum SessionStoreAndDiscoveryTests {
  static func legacySessionMigrationAndPairPrecedence() throws {
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("usagebar-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let store = SessionStore(directory: tempDir)
    try store.ensureHardenedDirectory()

    let attrs = try FileManager.default.attributesOfItem(atPath: tempDir.path)
    try expectEqual(attrs[.posixPermissions] as? Int, 0o700)
    let resourceVals = try tempDir.resourceValues(forKeys: [.isExcludedFromBackupKey])
    try expectEqual(resourceVals.isExcludedFromBackup, true)

    let rawKey = Data(repeating: 0x11, count: 32)
    let legacyJSON: [String: Any] = [
      "key": rawKey.base64EncodedString(),
      "token": "legacy-token",
      "expires": Date(timeIntervalSince1970: 1_800_000_000).timeIntervalSinceReferenceDate,
      "environmentId": "env-123",
      "url": "https://host.example.com",
    ]
    let legacyData = try JSONSerialization.data(withJSONObject: legacyJSON)
    try legacyData.write(to: store.sessionURL(for: .remote))

    let loaded1 = try store.loadCredential(for: .remote)
    guard case .session(let sess) = loaded1 else {
      throw TestFailure.failed("Expected legacy session to decode")
    }
    try expectEqual(sess.token, "legacy-token")
    try expectEqual(sess.effectiveKeyKind, .raw)
    try expectEqual(sess.environmentId, "env-123")

    try store.saveBootstrap(
      BootstrapCredential(
        credential: "fresh-one-time-token",
        environmentId: "env-456",
        url: URL(string: "https://new.example.com"),
        label: "Ubuntu"
      ),
      for: .remote
    )

    let loaded2 = try store.loadCredential(for: .remote)
    guard case .bootstrap(let boot) = loaded2 else {
      throw TestFailure.failed("Expected .pair to take precedence over stale .session")
    }
    try expectEqual(boot.credential, "fresh-one-time-token")
    try expectEqual(boot.environmentId, "env-456")
    try expectEqual(boot.label, "Ubuntu")

    let pairAttrs = try FileManager.default.attributesOfItem(atPath: store.bootstrapURL(for: .remote).path)
    try expectEqual(pairAttrs[.posixPermissions] as? Int, 0o600)

    store.quarantineSession(for: .remote)
    try expect(!FileManager.default.fileExists(atPath: store.sessionURL(for: .remote).path))
    try expect(FileManager.default.fileExists(atPath: store.revokedSessionURL(for: .remote).path))

    // Multi-host dynamic discovery and lookup by environmentId
    let peerA = HostID.peer(environmentId: "env-alpha")
    let peerB = HostID.peer(environmentId: "env-beta")
    try store.saveBootstrap(
      BootstrapCredential(credential: "tok-a", environmentId: "env-alpha", url: URL(string: "https://a.example.com")),
      for: peerA
    )
    try store.saveBootstrap(
      BootstrapCredential(credential: "tok-b", environmentId: "env-beta", url: URL(string: "https://b.example.com")),
      for: peerB
    )
    let configured = store.listConfiguredHosts()
    try expectEqual(configured.first, .local)
    try expect(configured.contains(peerA))
    try expect(configured.contains(peerB))
    try expectEqual(store.configuredHost(forEnvironmentId: "env-alpha"), peerA)

    store.forgetHost(peerB)
    try expect(!store.listConfiguredHosts().contains(peerB))
  }

  static func localRuntimeDiscoveryOriginAndPidValidation() throws {
    let validJSON = Data(#"{"version":1,"pid":12345,"host":"127.0.0.1","port":3773,"origin":"http://127.0.0.1:3773"}"#.utf8)
    let state = try RuntimeDiscovery.parseLocalRuntimeState(from: validJSON, checkProcessAlive: { $0 == 12345 })
    try expectEqual(state.origin.absoluteString, "http://127.0.0.1:3773")
    try expectEqual(state.pid, 12345)

    try expectThrows({
      _ = try RuntimeDiscovery.parseLocalRuntimeState(from: validJSON, checkProcessAlive: { _ in false })
    }, "Dead PID must throw serverNotRunning")

    let badHost = Data(#"{"pid":1,"origin":"http://192.168.1.50:3773"}"#.utf8)
    try expectThrows({
      _ = try RuntimeDiscovery.parseLocalRuntimeState(from: badHost, checkProcessAlive: { _ in true })
    }, "Non-loopback origin must be rejected")

    let fallbackJSON = Data(#"{"pid":99,"host":"0.0.0.0","port":4545}"#.utf8)
    let fallback = try RuntimeDiscovery.parseLocalRuntimeState(from: fallbackJSON, checkProcessAlive: { _ in true })
    try expectEqual(fallback.origin.absoluteString, "http://127.0.0.1:4545")
  }

  static func remoteOriginValidation() throws {
    let good = try RuntimeDiscovery.validateRemoteOrigin(URL(string: "https://my-host.example.com/"))
    try expectEqual(good.absoluteString, "https://my-host.example.com")

    try expectThrows({ _ = try RuntimeDiscovery.validateRemoteOrigin(URL(string: "http://host.example.com")) })
    try expectThrows({ _ = try RuntimeDiscovery.validateRemoteOrigin(URL(string: "https://host.example.com/subpath")) })
    try expectThrows({ _ = try RuntimeDiscovery.validateRemoteOrigin(URL(string: "https://user:pass@host.example.com")) })
    try expectThrows({ _ = try RuntimeDiscovery.validateRemoteOrigin(URL(string: "https://host.example.com?x=1")) })
  }
}
