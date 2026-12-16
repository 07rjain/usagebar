import Foundation
import UsageBarCore

enum ProtocolAndAggregatorTests {
  static func providerStatusesEventParsesAndUpdatesLimits() throws {
    let payload: [String: Any] = [
      "version": 1,
      "type": "providerStatuses",
      "payload": [
        "providers": [
          [
            "instanceId": "claude-1",
            "driver": "claudeAgent",
            "enabled": true,
            "displayName": "Claude",
            "auth": [
              "email": "dev@example.com",
              "label": "Max",
              "workspaceId": "ws-1",
            ],
            "usageLimits": [
              "checkedAt": "2026-12-16T02:00:00.000Z",
              "windows": [
                [
                  "id": "five_hour",
                  "kind": "session",
                  "label": "5-hour",
                  "usedPercent": 42.5,
                  "windowDurationMins": 300,
                  "resetsAt": "2026-12-16T05:00:00Z",
                ]
              ],
            ],
          ]
        ]
      ],
    ]

    let event = ProtocolParser.parseServerConfigEvent(payload)
    guard case .providerStatuses(let providers) = event else {
      throw TestFailure.failed("Expected .providerStatuses, got \(event)")
    }
    try expectEqual(providers.count, 1)
    try expectEqual(providers[0].driver, "claudeAgent")
    try expectEqual(providers[0].plan, "Max")
    try expectEqual(providers[0].usageLimits?.windows.first?.usedPercent, 42.5)
  }

  static func checkStampsUpdatedRefreshesTimestamps() throws {
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    let t1 = Date(timeIntervalSince1970: 1_700_000_600)

    let providers = [
      ProviderRecord(
        instanceId: "p1",
        driver: "codex",
        enabled: true,
        usageLimits: UsageLimits(
          checkedAt: t0,
          windows: [UsageWindow(id: "w1", label: "5h", usedPercent: 10)]
        )
      )
    ]
    let sources = [
      UsageLimitSourceRecord(
        id: "src1",
        kind: "cliproxy",
        label: "CLIProxyAPI",
        checkedAt: t0,
        accounts: [
          SourceAccountRecord(
            id: "acc1.json",
            driver: "codex",
            usageLimits: UsageLimits(
              checkedAt: t0,
              windows: [UsageWindow(id: "w1", label: "5h", usedPercent: 10)]
            )
          )
        ]
      )
    ]

    let stampEvent = ProtocolParser.parseServerConfigEvent([
      "type": "checkStampsUpdated",
      "payload": [
        "providers": [
          ["instanceId": "p1", "usageLimitsCheckedAt": t1.timeIntervalSince1970 * 1000]
        ],
        "usageLimitSources": [
          [
            "id": "src1",
            "checkedAt": t1.timeIntervalSince1970 * 1000,
            "accounts": [
              ["index": 0, "id": "acc1.json", "checkedAt": t1.timeIntervalSince1970 * 1000]
            ],
          ]
        ],
      ],
    ])

    guard case .checkStampsUpdated(let pStamps, let sStamps) = stampEvent else {
      throw TestFailure.failed("Expected checkStampsUpdated")
    }
    final class SnapshotHolder {
      var snapshot: FeedSnapshot
      init(_ snapshot: FeedSnapshot) { self.snapshot = snapshot }
    }
    let holder = SnapshotHolder(
      FeedSnapshot(host: .local, state: .live, providers: providers, sources: sources)
    )
    ProtocolParser.applyCheckStamps(
      to: &holder.snapshot,
      providerStamps: pStamps,
      sourceStamps: sStamps
    )
    try expect(abs((holder.snapshot.providers[0].usageLimits?.checkedAt.timeIntervalSince1970 ?? 0) - t1.timeIntervalSince1970) < 0.01)
    try expect(abs(holder.snapshot.sources[0].accounts[0].usageLimits.checkedAt.timeIntervalSince1970 - t1.timeIntervalSince1970) < 0.01)
  }

  static func deduplicationAsymmetricWorkspaceAndSingleWorkspaceInference() throws {
    let now = Date(timeIntervalSince1970: 1_700_001_000)
    let older = now.addingTimeInterval(-120)

    let macFeed = FeedSnapshot(
      host: .local,
      label: "Mac",
      state: .live,
      providers: [
        ProviderRecord(
          instanceId: "codex-mac",
          driver: "codex",
          enabled: true,
          email: "user@example.com",
          plan: "Pro",
          workspaceId: "ws-abc",
          usageLimits: UsageLimits(
            checkedAt: older,
            windows: [UsageWindow(id: "5h", kind: .session, label: "5-hour", usedPercent: 30)]
          )
        )
      ]
    )

    let remoteFeed = FeedSnapshot(
      host: .remote,
      label: "Ubuntu",
      state: .live,
      sources: [
        UsageLimitSourceRecord(
          id: "cliproxy-1",
          kind: "cliproxy",
          label: "CLIProxyAPI",
          endpoint: "http://127.0.0.1:8317",
          checkedAt: now,
          accounts: [
            SourceAccountRecord(
              id: "codex-auth.json",
              driver: "codex",
              email: "USER@EXAMPLE.COM",
              plan: "Pro",
              workspaceId: nil,
              usageLimits: UsageLimits(
                checkedAt: now,
                windows: [UsageWindow(id: "5h", kind: .session, label: "5-hour", usedPercent: 55)]
              )
            )
          ]
        )
      ]
    )

    let agg = UsageAggregator.aggregate(feeds: [macFeed, remoteFeed], now: now)
    try expectEqual(agg.accounts.count, 1, "Must deduplicate asymmetric workspaceId into single account")
    try expectEqual(agg.accounts[0].limits.first?.usedPercent, 55, "Newer checkedAt must win")
    try expectEqual(agg.accounts[0].hostLabels, ["Mac", "Ubuntu"])
    try expectEqual(agg.accounts[0].sourceLabels, ["CLIProxyAPI"])
    try expectEqual(agg.accounts[0].isStale, false)
  }

  static func deduplicationByCredentialFingerprintAndRemoteEndpointWithoutEmail() throws {
    let now = Date(timeIntervalSince1970: 1_700_002_000)

    let macFeed = FeedSnapshot(
      host: .local,
      state: .live,
      providers: [
        ProviderRecord(
          instanceId: "claude-mac",
          driver: "claudeAgent",
          enabled: true,
          email: nil,
          usageLimits: UsageLimits(
            checkedAt: now.addingTimeInterval(-30),
            windows: [UsageWindow(id: "w", label: "5h", usedPercent: 20)],
            credentialFingerprint: "fp-xyz-999"
          )
        )
      ],
      sources: [
        UsageLimitSourceRecord(
          id: "remote-proxy",
          kind: "cliproxy",
          label: "Shared CLIProxy",
          endpoint: "https://proxy.example.com",
          checkedAt: now,
          accounts: [
            SourceAccountRecord(
              id: "acct-no-email.json",
              driver: "antigravity",
              email: nil,
              usageLimits: UsageLimits(
                checkedAt: now.addingTimeInterval(-10),
                windows: [UsageWindow(id: "w", label: "Daily", usedPercent: 40)]
              )
            )
          ]
        )
      ]
    )

    let remoteFeed = FeedSnapshot(
      host: .remote,
      state: .live,
      sources: [
        UsageLimitSourceRecord(
          id: "cliproxy-remote",
          kind: "cliproxy",
          label: "Shared CLIProxy",
          endpoint: "https://proxy.example.com",
          checkedAt: now,
          accounts: [
            SourceAccountRecord(
              id: "claude-no-email.json",
              driver: "claudeAgent",
              email: nil,
              usageLimits: UsageLimits(
                checkedAt: now,
                windows: [UsageWindow(id: "w", label: "5h", usedPercent: 25)],
                credentialFingerprint: "fp-xyz-999"
              )
            ),
            SourceAccountRecord(
              id: "acct-no-email.json",
              driver: "antigravity",
              email: nil,
              usageLimits: UsageLimits(
                checkedAt: now,
                windows: [UsageWindow(id: "w", label: "Daily", usedPercent: 48)]
              )
            ),
          ]
        )
      ]
    )

    let agg = UsageAggregator.aggregate(feeds: [macFeed, remoteFeed], now: now)
    try expectEqual(agg.accounts.count, 2)
    let claude = agg.accounts.first { $0.driver == "claudeAgent" }
    let ag = agg.accounts.first { $0.driver == "antigravity" }
    try expectEqual(claude?.limits.first?.usedPercent, 25)
    try expectEqual(ag?.limits.first?.usedPercent, 48)
  }

  static func httpQuotaAccountsDeduplication() throws {
    let now = Date(timeIntervalSince1970: 1_700_002_500)
    let mac = FeedSnapshot(
      host: .local,
      state: .live,
      sources: [
        UsageLimitSourceRecord(
          id: "http-1",
          kind: "http",
          label: "Team Quota",
          endpoint: "https://quota.example.com/v1/limits",
          checkedAt: now.addingTimeInterval(-60),
          quotaAccounts: [
            QuotaAccountRecord(
              id: "team-a",
              label: "Engineering Pool",
              windows: [UsageWindow(id: "monthly", kind: .monthly, label: "Monthly", usedPercent: 60)]
            )
          ]
        )
      ]
    )
    let remote = FeedSnapshot(
      host: .remote,
      state: .live,
      sources: [
        UsageLimitSourceRecord(
          id: "http-2",
          kind: "http",
          label: "Team Quota",
          endpoint: "https://quota.example.com/v1/limits",
          checkedAt: now,
          quotaAccounts: [
            QuotaAccountRecord(
              id: "team-a",
              label: "Engineering Pool",
              windows: [UsageWindow(id: "monthly", kind: .monthly, label: "Monthly", usedPercent: 64)]
            )
          ]
        )
      ]
    )
    let agg = UsageAggregator.aggregate(feeds: [mac, remote], now: now)
    try expectEqual(agg.accounts.count, 1)
    try expectEqual(agg.accounts[0].limits.first?.usedPercent, 64)
  }

  static func offlineHostMarksAccountsStaleAndProbeFailureProducesNotice() throws {
    let now = Date(timeIntervalSince1970: 1_700_003_000)

    let remoteOffline = FeedSnapshot(
      host: .remote,
      label: "Ubuntu",
      state: .offline("Network unreachable"),
      sources: [
        UsageLimitSourceRecord(
          id: "cliproxy",
          kind: "cliproxy",
          label: "CLIProxyAPI",
          checkedAt: now,
          accounts: [
            SourceAccountRecord(
              id: "good.json",
              driver: "codex",
              email: "ok@example.com",
              usageLimits: UsageLimits(
                checkedAt: now,
                windows: [UsageWindow(id: "5h", label: "5h", usedPercent: 80)]
              )
            ),
            SourceAccountRecord(
              id: "broken.json",
              driver: "claudeAgent",
              email: "broken@example.com",
              usageLimits: UsageLimits(
                checkedAt: now,
                windows: [],
                unavailable: UsageUnavailable(reason: "probeFailed", message: "Upstream 502")
              )
            ),
          ]
        )
      ]
    )

    let agg = UsageAggregator.aggregate(feeds: [remoteOffline], now: now)
    try expectEqual(agg.accounts.count, 1)
    try expectEqual(agg.accounts[0].isStale, true)
    try expectEqual(agg.notices.count, 1)
    try expect(agg.notices[0].message.contains("Upstream 502"))
  }

  static func oAuthErrorClassificationDistinguishesClockSkewFromRevocation() throws {
    let skewBody = Data(#"{"code":"auth_invalid","reason":"invalid_credential","dpopFailureReason":"time_window"}"#.utf8)
    let skew = ProtocolParser.classifyOAuthError(statusCode: 401, body: skewBody)
    if case .retryable = skew {
      // ok
    } else {
      throw TestFailure.failed("DPoP time_window must be retryable: \(skew)")
    }

    let revokedBody = Data(#"{"code":"auth_invalid","reason":"invalid_credential","credentialFailureReason":"revoked"}"#.utf8)
    let revoked = ProtocolParser.classifyOAuthError(statusCode: 401, body: revokedBody)
    if case .pairRequired = revoked {
      // ok
    } else {
      throw TestFailure.failed("Revoked token must trigger pairRequired: \(revoked)")
    }

    let serverErr = ProtocolParser.classifyOAuthError(statusCode: 503, body: Data())
    if case .retryable = serverErr {
      // ok
    } else {
      throw TestFailure.failed("HTTP 503 must be retryable")
    }
  }

  static func peerLinksRpcParsing() throws {
    let namesExit: [String: Any] = [
      "_tag": "Success",
      "value": [
        "links": [
          ["environmentId": "env-ubuntu-1", "label": "ubuntu-1"],
          ["environmentId": "env-gpu-2", "label": "gpu-box"],
        ]
      ],
    ]
    let peers = try unwrap(ProtocolParser.parsePeerLinksNames(exitDict: namesExit))
    try expectEqual(peers.count, 2)
    try expectEqual(peers[0].environmentId, "env-ubuntu-1")
    try expectEqual(peers[1].label, "gpu-box")

    let pairCredExit: [String: Any] = [
      "_tag": "Success",
      "value": [
        "type": "credential",
        "environmentId": "env-ubuntu-1",
        "label": "ubuntu-1",
        "urls": ["https://ubuntu.example.com"],
        "credential": "one-time-secret",
        "expiresAt": "2026-12-16T05:00:00Z",
      ],
    ]
    let outcome = ProtocolParser.parsePeerPairClientOutcome(exitDict: pairCredExit)
    try expectEqual(
      outcome,
      .credential(
        environmentId: "env-ubuntu-1",
        label: "ubuntu-1",
        urls: ["https://ubuntu.example.com"],
        credential: "one-time-secret"
      )
    )

    let unsupportedExit: [String: Any] = [
      "_tag": "Success",
      "value": [
        "type": "unsupported",
        "environmentId": "env-gpu-2",
        "label": "gpu-box",
        "urls": [],
        "reason": "refused",
      ],
    ]
    try expectEqual(
      ProtocolParser.parsePeerPairClientOutcome(exitDict: unsupportedExit),
      .unsupported(environmentId: "env-gpu-2", label: "gpu-box", reason: "refused")
    )
  }

  static func cursorWindowCleanupAndMultiHostAggregation() throws {
    let now = Date(timeIntervalSince1970: 1_700_005_000)
    let feeds = [
      FeedSnapshot(
        host: .local,
        label: "Mac",
        state: .live,
        providers: [
          ProviderRecord(
            instanceId: "cursor",
            driver: "cursor",
            enabled: true,
            email: "dev@example.com",
            usageLimits: UsageLimits(
              checkedAt: now,
              windows: [
                UsageWindow(id: "totalPercentUsed", kind: .monthly, label: "Overall", usedPercent: 50),
                UsageWindow(id: "autoPercentUsed", kind: .monthly, label: "Cursor Models", usedPercent: 40),
                UsageWindow(id: "apiPercentUsed", kind: .monthly, label: "Other Models", usedPercent: 60),
              ]
            )
          )
        ]
      ),
      FeedSnapshot(
        host: HostID.peer(environmentId: "env-2"),
        label: "Ubuntu-2",
        state: .live,
        providers: [
          ProviderRecord(
            instanceId: "claude-2",
            driver: "claudeAgent",
            enabled: true,
            email: "dev@example.com",
            usageLimits: UsageLimits(
              checkedAt: now,
              windows: [UsageWindow(id: "5h", kind: .session, label: "5h", usedPercent: 15)]
            )
          )
        ]
      ),
      FeedSnapshot(
        host: HostID.peer(environmentId: "env-3"),
        label: "Ubuntu-3",
        state: .live,
        providers: [
          ProviderRecord(
            instanceId: "codex-3",
            driver: "codex",
            enabled: true,
            email: "dev@example.com",
            usageLimits: UsageLimits(
              checkedAt: now,
              windows: [UsageWindow(id: "5h", kind: .session, label: "5h", usedPercent: 70)]
            )
          )
        ]
      ),
    ]

    let agg = UsageAggregator.aggregate(feeds: feeds, now: now)
    try expectEqual(agg.accounts.count, 3)
    let cursor = try unwrap(agg.accounts.first { $0.driver == "cursor" })
    try expectEqual(cursor.limits.count, 2, "Redundant totalPercentUsed should be omitted when auto+api exist")
    try expectEqual(agg.peakUsedPercent, 70)
  }

  static func webSocketConfigAndLivenessPolicy() throws {
    let config = WebSocketSessionConfig.makeConfiguration()
    try expect(
      config.timeoutIntervalForResource >= 24 * 60 * 60,
      "WebSocket URLSession must not use a short resource timeout (got \(config.timeoutIntervalForResource)s)"
    )
    try expect(
      WebSocketSessionConfig.maximumMessageSize >= 16 * 1024 * 1024,
      "WebSocket maximumMessageSize should exceed the 1 MiB default"
    )

    let base = Date(timeIntervalSince1970: 1_700_010_000)
    let farExpiry = base.addingTimeInterval(3600)
    let nearExpiry = base.addingTimeInterval(240)

    try expectEqual(
      FeedLivenessPolicy.evaluate(now: base.addingTimeInterval(20), lastWireActivityAt: base, tokenExpiresAt: farExpiry),
      .healthy
    )
    try expectEqual(
      FeedLivenessPolicy.evaluate(now: base.addingTimeInterval(40), lastWireActivityAt: base, tokenExpiresAt: farExpiry),
      .sendPing
    )
    try expectEqual(
      FeedLivenessPolicy.evaluate(now: base.addingTimeInterval(80), lastWireActivityAt: base, tokenExpiresAt: farExpiry),
      .disconnectStale
    )
    try expectEqual(
      FeedLivenessPolicy.evaluate(now: base.addingTimeInterval(10), lastWireActivityAt: base, tokenExpiresAt: nearExpiry),
      .renewToken
    )
  }

  static func checkStampsHandlesDuplicatesAndDoesNotFakeLimitsFreshness() throws {
    let t0 = Date(timeIntervalSince1970: 1_700_020_000)
    let t1 = Date(timeIntervalSince1970: 1_700_020_600)
    let t2 = Date(timeIntervalSince1970: 1_700_021_200)

    var snap = FeedSnapshot(
      host: .local,
      state: .live,
      providers: [
        ProviderRecord(
          instanceId: "p1",
          driver: "codex",
          enabled: true,
          usageLimits: UsageLimits(
            checkedAt: t0,
            windows: [UsageWindow(id: "w1", label: "5h", usedPercent: 20)]
          )
        )
      ],
      sources: [
        UsageLimitSourceRecord(
          id: "src1",
          kind: "http",
          label: "Quota",
          checkedAt: t0
        )
      ]
    )

    // Provider stamp with only general `checkedAt` (no `usageLimitsCheckedAt`) must not bump limits checkedAt.
    let statusOnlyEvent = ProtocolParser.parseServerConfigEvent([
      "type": "checkStampsUpdated",
      "payload": [
        "providers": [
          ["instanceId": "p1", "checkedAt": t1.timeIntervalSince1970 * 1000]
        ],
        "usageLimitSources": [
          ["id": "src1", "checkedAt": t1.timeIntervalSince1970 * 1000],
          ["id": "src1", "checkedAt": t2.timeIntervalSince1970 * 1000],
        ],
      ],
    ])

    guard case .checkStampsUpdated(let pStamps, let sStamps) = statusOnlyEvent else {
      throw TestFailure.failed("Expected checkStampsUpdated")
    }
    ProtocolParser.applyCheckStamps(to: &snap, providerStamps: pStamps, sourceStamps: sStamps)
    try expect(abs((snap.providers[0].usageLimits?.checkedAt.timeIntervalSince1970 ?? 0) - t0.timeIntervalSince1970) < 0.01)
    try expect(abs(snap.sources[0].checkedAt.timeIntervalSince1970 - t2.timeIntervalSince1970) < 0.01)
  }

  static func usageBandQuarterBoundaries() throws {
    try expectEqual(UsageBand(usedPercent: -5), .low)
    try expectEqual(UsageBand(usedPercent: 0), .low)
    try expectEqual(UsageBand(usedPercent: 24.9), .low)
    try expectEqual(UsageBand(usedPercent: 25), .moderate)
    try expectEqual(UsageBand(usedPercent: 49.9), .moderate)
    try expectEqual(UsageBand(usedPercent: 50), .high)
    try expectEqual(UsageBand(usedPercent: 74.9), .high)
    try expectEqual(UsageBand(usedPercent: 75), .critical)
    try expectEqual(UsageBand(usedPercent: 100), .critical)
    try expectEqual(UsageBand(usedPercent: 140), .critical)
    try expectEqual(UsageBand(usedPercent: .nan), .low)
    try expectEqual(UsageBand.low.rangeLabel, "0–25%")
    try expectEqual(UsageBand.moderate.rangeLabel, "25–50%")
    try expectEqual(UsageBand.high.rangeLabel, "50–75%")
    try expectEqual(UsageBand.critical.rangeLabel, "75–100%")
  }
}
