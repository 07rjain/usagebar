import Foundation

public enum OAuthErrorDisposition: Equatable, Sendable {
  case retryable(String)
  case pairRequired(String)
}

public struct ProviderCheckStamp: Sendable, Equatable {
  public let instanceId: String
  public let checkedAt: Date?
  public let usageLimitsCheckedAt: Date?
}

public struct SourceAccountCheckStamp: Sendable, Equatable {
  public let index: Int?
  public let id: String
  public let checkedAt: Date
}

public struct SourceCheckStamp: Sendable, Equatable {
  public let id: String
  public let checkedAt: Date?
  public let accounts: [SourceAccountCheckStamp]
}

public enum ServerConfigEvent: Sendable, Equatable {
  case providersSnapshot([ProviderRecord])
  case providerStatuses([ProviderRecord])
  case usageLimitSourcesUpdated([UsageLimitSourceRecord])
  case checkStampsUpdated(providers: [ProviderCheckStamp], sources: [SourceCheckStamp])
  case ignored
}

public enum ProtocolParser {
  // MARK: - Auth Error Classification

  public static func classifyOAuthError(statusCode: Int?, body: Data) -> OAuthErrorDisposition {
    let dict = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    let code = dict?["code"] as? String
    let error = dict?["error"] as? String
    let reason = dict?["reason"] as? String
    let credentialReason = dict?["credentialFailureReason"] as? String
    let dpopReason = dict?["dpopFailureReason"] as? String

    if dpopReason == "time_window" {
      return .retryable("Clock skew detected (DPoP time_window); retrying.")
    }

    if let statusCode {
      if statusCode == 401 || statusCode == 403 {
        let detail = credentialReason ?? dpopReason ?? reason ?? code ?? "HTTP \(statusCode)"
        return .pairRequired("Session rejected (\(detail)).")
      }
      if statusCode == 400 && (error == "invalid_grant" || code == "auth_invalid") {
        let detail = credentialReason ?? reason ?? error ?? "invalid_grant"
        return .pairRequired("Session rejected (\(detail)).")
      }
      if statusCode == 429 || statusCode >= 500 {
        return .retryable("Server error (HTTP \(statusCode)).")
      }
      return .retryable("Unexpected response (HTTP \(statusCode)).")
    }

    return .retryable("No HTTP response.")
  }

  // MARK: - Peer Links RPC Parsing

  public static func parsePeerLinksNames(exitDict: [String: Any]) -> [PeerLinkSummary]? {
    guard exitDict["_tag"] as? String == "Success",
      let value = exitDict["value"] as? [String: Any],
      let links = value["links"] as? [[String: Any]]
    else {
      return nil
    }
    return links.compactMap { item -> PeerLinkSummary? in
      guard let envId = trimmedNonEmpty(item["environmentId"] as? String) else { return nil }
      let label = trimmedNonEmpty(item["label"] as? String) ?? envId
      return PeerLinkSummary(environmentId: envId, label: label)
    }
  }

  public static func parsePeerPairClientOutcome(exitDict: [String: Any]) -> PeerPairClientOutcome {
    guard exitDict["_tag"] as? String == "Success" else {
      let msg = extractRpcFailureMessage(exitDict["cause"]) ?? "Peer pairing request failed."
      return .failure(msg)
    }
    guard let value = exitDict["value"] as? [String: Any],
      let type = value["type"] as? String
    else {
      return .failure("Malformed peerLinks.pairClient response.")
    }

    let envId = trimmedNonEmpty(value["environmentId"] as? String) ?? ""
    let label = trimmedNonEmpty(value["label"] as? String) ?? envId

    if type == "credential",
      !envId.isEmpty,
      let credential = trimmedNonEmpty(value["credential"] as? String),
      let urls = value["urls"] as? [String]
    {
      return .credential(environmentId: envId, label: label, urls: urls, credential: credential)
    }

    if type == "unsupported" {
      let reason = trimmedNonEmpty(value["reason"] as? String) ?? "unsupported"
      return .unsupported(environmentId: envId, label: label, reason: reason)
    }

    return .failure("Unexpected peer pairing outcome: \(type)")
  }

  public static func extractRpcFailureMessage(_ cause: Any?) -> String? {
    guard let dict = cause as? [String: Any] else { return nil }
    if let msg = trimmedNonEmpty(dict["message"] as? String) { return msg }
    if let error = dict["error"] as? [String: Any],
      let msg = trimmedNonEmpty(error["message"] as? String)
    {
      return msg
    }
    if let failure = dict["failure"] as? [String: Any],
      let msg = trimmedNonEmpty(failure["message"] as? String)
    {
      return msg
    }
    if let failures = dict["failures"] as? [[String: Any]] {
      for item in failures {
        if let msg = extractRpcFailureMessage(item) { return msg }
      }
    }
    return nil
  }

  // MARK: - Server Config Stream Events

  public static func parseServerConfigEvent(_ dict: [String: Any]) -> ServerConfigEvent {
    guard let type = dict["type"] as? String else { return .ignored }

    switch type {
    case "snapshot", "compactSnapshot":
      guard let config = dict["config"] as? [String: Any],
        let providersJSON = config["providers"] as? [[String: Any]]
      else {
        return .ignored
      }
      return .providersSnapshot(providersJSON.compactMap(parseProvider))

    case "providerStatuses":
      guard let payload = dict["payload"] as? [String: Any],
        let providersJSON = payload["providers"] as? [[String: Any]]
      else {
        return .ignored
      }
      return .providerStatuses(providersJSON.compactMap(parseProvider))

    case "usageLimitSourcesUpdated":
      guard let payload = dict["payload"] as? [String: Any],
        let sourcesJSON = payload["sources"] as? [[String: Any]]
      else {
        return .ignored
      }
      return .usageLimitSourcesUpdated(sourcesJSON.compactMap(parseSource))

    case "checkStampsUpdated":
      guard let payload = dict["payload"] as? [String: Any] else { return .ignored }
      let providerStamps = (payload["providers"] as? [[String: Any]] ?? []).compactMap(parseProviderStamp)
      let sourceStamps = (payload["usageLimitSources"] as? [[String: Any]] ?? []).compactMap(parseSourceStamp)
      return .checkStampsUpdated(providers: providerStamps, sources: sourceStamps)

    default:
      return .ignored
    }
  }

  // MARK: - Applying Check Stamps

  public static func applyCheckStamps(
    to snapshot: inout FeedSnapshot,
    providerStamps: [ProviderCheckStamp],
    sourceStamps: [SourceCheckStamp]
  ) {
    if !providerStamps.isEmpty {
      let byId = Dictionary(
        providerStamps.map { ($0.instanceId, $0) },
        uniquingKeysWith: { _, latest in latest }
      )
      for idx in snapshot.providers.indices {
        guard let stamp = byId[snapshot.providers[idx].instanceId] else { continue }
        if let limitsChecked = stamp.usageLimitsCheckedAt,
          snapshot.providers[idx].usageLimits != nil
        {
          snapshot.providers[idx].usageLimits?.checkedAt = limitsChecked
        }
      }
    }

    if !sourceStamps.isEmpty {
      let byId = Dictionary(
        sourceStamps.map { ($0.id, $0) },
        uniquingKeysWith: { _, latest in latest }
      )
      for sIdx in snapshot.sources.indices {
        guard let stamp = byId[snapshot.sources[sIdx].id] else { continue }
        if let sourceChecked = stamp.checkedAt {
          snapshot.sources[sIdx].checkedAt = sourceChecked
        }
        for accStamp in stamp.accounts {
          if let i = accStamp.index,
            i >= 0,
            i < snapshot.sources[sIdx].accounts.count,
            snapshot.sources[sIdx].accounts[i].id == accStamp.id
          {
            snapshot.sources[sIdx].accounts[i].usageLimits.checkedAt = accStamp.checkedAt
          } else if let matchIdx = snapshot.sources[sIdx].accounts.firstIndex(where: { $0.id == accStamp.id }) {
            snapshot.sources[sIdx].accounts[matchIdx].usageLimits.checkedAt = accStamp.checkedAt
          }
        }
      }
    }
  }

  // MARK: - Record Parsers

  public static func parseProvider(_ dict: [String: Any]) -> ProviderRecord? {
    guard let driver = dict["driver"] as? String, !driver.isEmpty else { return nil }
    let instanceId =
      (dict["instanceId"] as? String)
      ?? (dict["id"] as? String)
      ?? driver
    let enabled = dict["enabled"] as? Bool ?? true
    let displayName = trimmedNonEmpty(dict["displayName"] as? String)
    let auth = dict["auth"] as? [String: Any]
    let email = trimmedNonEmpty(auth?["email"] as? String)
    let plan = trimmedNonEmpty(auth?["label"] as? String)
    let workspaceId = trimmedNonEmpty(auth?["workspaceId"] as? String)
    let usageLimits = (dict["usageLimits"] as? [String: Any]).flatMap(parseUsageLimits)

    return ProviderRecord(
      instanceId: instanceId,
      driver: driver,
      enabled: enabled,
      displayName: displayName,
      email: email,
      plan: plan,
      workspaceId: workspaceId,
      usageLimits: usageLimits
    )
  }

  public static func parseSource(_ dict: [String: Any]) -> UsageLimitSourceRecord? {
    guard let id = dict["id"] as? String, !id.isEmpty else { return nil }
    let kind = dict["kind"] as? String ?? "cliproxy"
    let label = trimmedNonEmpty(dict["label"] as? String) ?? id
    let endpoint = trimmedNonEmpty(dict["endpoint"] as? String)
    let checkedAt = TimestampParser.parse(dict["checkedAt"]) ?? .distantPast
    let accounts = (dict["accounts"] as? [[String: Any]] ?? []).compactMap(parseSourceAccount)
    let quotaAccounts = (dict["quotaAccounts"] as? [[String: Any]] ?? []).compactMap(parseQuotaAccount)
    let unreadProviders = dict["unreadProviders"] as? [String] ?? []
    let error = trimmedNonEmpty(dict["error"] as? String)

    return UsageLimitSourceRecord(
      id: id,
      kind: kind,
      label: label,
      endpoint: endpoint,
      checkedAt: checkedAt,
      accounts: accounts,
      quotaAccounts: quotaAccounts,
      unreadProviders: unreadProviders,
      error: error
    )
  }

  public static func parseSourceAccount(_ dict: [String: Any]) -> SourceAccountRecord? {
    guard let id = dict["id"] as? String, !id.isEmpty,
      let driver = dict["driver"] as? String, !driver.isEmpty,
      let limitsJSON = dict["usageLimits"] as? [String: Any],
      let limits = parseUsageLimits(limitsJSON)
    else {
      return nil
    }
    return SourceAccountRecord(
      id: id,
      driver: driver,
      email: trimmedNonEmpty(dict["email"] as? String),
      plan: trimmedNonEmpty(dict["plan"] as? String),
      workspaceId: trimmedNonEmpty(dict["workspaceId"] as? String),
      usageLimits: limits
    )
  }

  public static func parseQuotaAccount(_ dict: [String: Any]) -> QuotaAccountRecord? {
    guard let id = dict["id"] as? String, !id.isEmpty else { return nil }
    let label = trimmedNonEmpty(dict["label"] as? String) ?? id
    let providerInstanceId = trimmedNonEmpty(dict["providerInstanceId"] as? String)
    let windows = (dict["windows"] as? [[String: Any]] ?? []).compactMap(parseWindow)
    guard !windows.isEmpty else { return nil }
    return QuotaAccountRecord(
      id: id,
      label: label,
      providerInstanceId: providerInstanceId,
      windows: windows
    )
  }

  public static func parseUsageLimits(_ dict: [String: Any]) -> UsageLimits? {
    let checkedAt = TimestampParser.parse(dict["checkedAt"]) ?? .distantPast
    let windows = (dict["windows"] as? [[String: Any]] ?? []).compactMap(parseWindow)
    let fingerprint = trimmedNonEmpty(dict["credentialFingerprint"] as? String)
    let unavailable: UsageUnavailable?
    if let unavailDict = dict["unavailable"] as? [String: Any],
      let reason = unavailDict["reason"] as? String
    {
      unavailable = UsageUnavailable(
        reason: reason,
        message: trimmedNonEmpty(unavailDict["message"] as? String)
      )
    } else {
      unavailable = nil
    }
    return UsageLimits(
      checkedAt: checkedAt,
      windows: windows,
      credentialFingerprint: fingerprint,
      unavailable: unavailable
    )
  }

  public static func parseWindow(_ dict: [String: Any]) -> UsageWindow? {
    let usedPercent: Double
    if let d = dict["usedPercent"] as? Double {
      usedPercent = d
    } else if let i = dict["usedPercent"] as? Int {
      usedPercent = Double(i)
    } else {
      return nil
    }
    guard usedPercent.isFinite else { return nil }

    let mins = dict["windowDurationMins"] as? Int
    let rawId = trimmedNonEmpty(dict["id"] as? String)
    let rawLabel = trimmedNonEmpty(dict["label"] as? String)
    let label = rawLabel ?? mins.map { "\($0) min" } ?? rawId ?? "Usage"
    let id = rawId ?? label
    let kind = (dict["kind"] as? String).flatMap(WindowKind.init(rawValue:)) ?? .other
    let resetsAt = TimestampParser.parse(dict["resetsAt"])
    let modelIds = dict["modelIds"] as? [String] ?? []

    return UsageWindow(
      id: id,
      kind: kind,
      label: label,
      usedPercent: min(100, max(0, usedPercent)),
      resetsAt: resetsAt,
      windowDurationMins: mins,
      modelIds: modelIds
    )
  }

  private static func parseProviderStamp(_ dict: [String: Any]) -> ProviderCheckStamp? {
    guard let instanceId = dict["instanceId"] as? String else { return nil }
    return ProviderCheckStamp(
      instanceId: instanceId,
      checkedAt: TimestampParser.parse(dict["checkedAt"]),
      usageLimitsCheckedAt: TimestampParser.parse(dict["usageLimitsCheckedAt"])
    )
  }

  private static func parseSourceStamp(_ dict: [String: Any]) -> SourceCheckStamp? {
    guard let id = dict["id"] as? String else { return nil }
    let accounts = (dict["accounts"] as? [[String: Any]] ?? []).compactMap { acc -> SourceAccountCheckStamp? in
      guard let accId = acc["id"] as? String,
        let checkedAt = TimestampParser.parse(acc["checkedAt"])
      else {
        return nil
      }
      return SourceAccountCheckStamp(index: acc["index"] as? Int, id: accId, checkedAt: checkedAt)
    }
    return SourceCheckStamp(
      id: id,
      checkedAt: TimestampParser.parse(dict["checkedAt"]),
      accounts: accounts
    )
  }

  private static func trimmedNonEmpty(_ s: String?) -> String? {
    guard let s else { return nil }
    let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }
}
