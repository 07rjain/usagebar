import Foundation

enum TestFailure: Error, CustomStringConvertible {
  case failed(String)
  var description: String {
    switch self { case .failed(let msg): return msg }
  }
}

func expect(_ condition: Bool, _ message: String = "Expectation failed", file: StaticString = #filePath, line: UInt = #line) throws {
  if !condition {
    throw TestFailure.failed("\(file):\(line): \(message)")
  }
}

func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) throws {
  if actual != expected {
    let prefix = message.isEmpty ? "" : "\(message) — "
    throw TestFailure.failed("\(file):\(line): \(prefix)expected \(expected), got \(actual)")
  }
}

func unwrap<T>(_ value: T?, _ message: String = "Unexpected nil", file: StaticString = #filePath, line: UInt = #line) throws -> T {
  guard let value else {
    throw TestFailure.failed("\(file):\(line): \(message)")
  }
  return value
}

func expectThrows(_ body: () throws -> Void, _ message: String = "Expected error to be thrown", file: StaticString = #filePath, line: UInt = #line) throws {
  do {
    try body()
  } catch {
    return
  }
  throw TestFailure.failed("\(file):\(line): \(message)")
}

@main
struct TestMain {
  static func main() {
    let cases: [(String, () throws -> Void)] = [
      ("DPoP: raw P-256 signature, JWK, normalized htu, ath", DPoPTests.rawKeyProofSignatureAndClaims),
      ("DPoP: Secure Enclave key proof when available", DPoPTests.secureEnclaveProofWhenAvailable),
      ("Protocol: providerStatuses event parsing", ProtocolAndAggregatorTests.providerStatusesEventParsesAndUpdatesLimits),
      ("Protocol: checkStampsUpdated updates checkedAt", ProtocolAndAggregatorTests.checkStampsUpdatedRefreshesTimestamps),
      ("Protocol: checkStamps duplicate safety & limits-only checkedAt", ProtocolAndAggregatorTests.checkStampsHandlesDuplicatesAndDoesNotFakeLimitsFreshness),
      ("Protocol: peerLinks.names & peerLinks.pairClient RPC parsing", ProtocolAndAggregatorTests.peerLinksRpcParsing),
      ("WebSocket: long-lived resource timeout & liveness policy", ProtocolAndAggregatorTests.webSocketConfigAndLivenessPolicy),
      ("UI: UsageBand 4-tier boundaries (0-25/25-50/50-75/75-100)", ProtocolAndAggregatorTests.usageBandQuarterBoundaries),
      ("Aggregator: asymmetric workspaceId single-workspace inference", ProtocolAndAggregatorTests.deduplicationAsymmetricWorkspaceAndSingleWorkspaceInference),
      ("Aggregator: credentialFingerprint & shared remote endpoint without email", ProtocolAndAggregatorTests.deduplicationByCredentialFingerprintAndRemoteEndpointWithoutEmail),
      ("Aggregator: HTTP quotaAccounts deduplication across hosts", ProtocolAndAggregatorTests.httpQuotaAccountsDeduplication),
      ("Aggregator: Cursor redundant totalPercentUsed cleanup & multi-host scale", ProtocolAndAggregatorTests.cursorWindowCleanupAndMultiHostAggregation),
      ("Aggregator: offline staleness & probeFailed notices", ProtocolAndAggregatorTests.offlineHostMarksAccountsStaleAndProbeFailureProducesNotice),
      ("Auth: OAuth error classifier (clock skew vs revocation)", ProtocolAndAggregatorTests.oAuthErrorClassificationDistinguishesClockSkewFromRevocation),
      ("SessionStore: legacy migration, .pair precedence, multi-host discovery & hardening", SessionStoreAndDiscoveryTests.legacySessionMigrationAndPairPrecedence),
      ("Discovery: server-runtime.json origin, loopback check & PID liveness", SessionStoreAndDiscoveryTests.localRuntimeDiscoveryOriginAndPidValidation),
      ("Discovery: remote HTTPS origin validation", SessionStoreAndDiscoveryTests.remoteOriginValidation),
      ("Updater: SemVer parsing and comparison", UpdaterTests.semVerParsingAndComparison),
      ("Updater: GitHub release parsing and host trust check", UpdaterTests.releaseParsingAndSecurityChecks),
      ("Updater: SHA-256 checksum parsing and verification", UpdaterTests.checksumParsingAndSHA256),
    ]

    var passed = 0
    var failed = 0
    for (name, testFn) in cases {
      do {
        try testFn()
        print("  PASS  \(name)")
        passed += 1
      } catch {
        fputs("  FAIL  \(name)\n        \(error)\n", stderr)
        failed += 1
      }
    }

    print("\n\(passed) passed, \(failed) failed (\(cases.count) total)")
    if failed > 0 { exit(1) }
  }
}
