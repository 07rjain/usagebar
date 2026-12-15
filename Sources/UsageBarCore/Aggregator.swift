import Foundation

public enum UsageAggregator {
  public static let defaultStaleThreshold: TimeInterval = 30 * 60

  private struct IdentityInput {
    let driver: String
    let email: String?
    let workspaceId: String?
    let credentialFingerprint: String?
  }

  private struct MergeEntry {
    var key: String
    var driver: String
    var displayName: String?
    var email: String?
    var plan: String?
    var hostLabels: [String]
    var liveHosts: Set<HostID>
    var sourceLabels: [String]
    var limits: UsageLimits
  }

  public static func aggregate(
    feeds: [FeedSnapshot],
    now: Date = Date(),
    staleThreshold: TimeInterval = defaultStaleThreshold
  ) -> AggregatedUsageState {
    let orderedFeeds = feeds.sorted { lhs, rhs in
      if lhs.host.isLocal != rhs.host.isLocal { return lhs.host.isLocal }
      if lhs.label != rhs.label {
        return lhs.label.localizedCaseInsensitiveCompare(rhs.label) == .orderedAscending
      }
      return lhs.host < rhs.host
    }

    var workspacesByBaseKey = [String: Set<String>]()
    for feed in orderedFeeds {
      for provider in feed.providers where provider.enabled {
        let input = IdentityInput(
          driver: provider.driver,
          email: provider.email,
          workspaceId: provider.workspaceId,
          credentialFingerprint: provider.usageLimits?.credentialFingerprint
        )
        if let base = baseIdentityKey(input), let ws = normalizedNonEmpty(input.workspaceId) {
          workspacesByBaseKey[base, default: []].insert(ws)
        }
      }
      for source in feed.sources {
        for account in source.accounts {
          let input = IdentityInput(
            driver: account.driver,
            email: account.email,
            workspaceId: account.workspaceId,
            credentialFingerprint: account.usageLimits.credentialFingerprint
          )
          if let base = baseIdentityKey(input), let ws = normalizedNonEmpty(input.workspaceId) {
            workspacesByBaseKey[base, default: []].insert(ws)
          }
        }
      }
    }

    func canonicalKey(for input: IdentityInput) -> String? {
      guard let base = baseIdentityKey(input) else { return nil }
      if let ws = normalizedNonEmpty(input.workspaceId) {
        return "\(base):\(ws)"
      }
      if let workspaces = workspacesByBaseKey[base] {
        if workspaces.count == 1, let single = workspaces.first {
          return "\(base):\(single)"
        }
        return nil
      }
      return base
    }

    var merged = [String: MergeEntry]()
    var insertionOrder = [String]()

    func upsert(
      key: String,
      driver: String,
      displayName: String?,
      email: String?,
      plan: String?,
      host: HostID,
      hostLabel: String,
      hostIsLive: Bool,
      sourceLabel: String?,
      limits: UsageLimits
    ) {
      if var existing = merged[key] {
        let incomingNewer = limits.checkedAt > existing.limits.checkedAt
        if !existing.hostLabels.contains(hostLabel) {
          existing.hostLabels.append(hostLabel)
        }
        if hostIsLive {
          existing.liveHosts.insert(host)
        }
        if let sourceLabel, !existing.sourceLabels.contains(sourceLabel) {
          existing.sourceLabels.append(sourceLabel)
        }
        if existing.email == nil, let email {
          existing.email = email
        }
        if existing.displayName == nil, let displayName {
          existing.displayName = displayName
        }
        if incomingNewer {
          existing.limits = limits
          if let plan { existing.plan = plan }
        } else if existing.plan == nil, let plan {
          existing.plan = plan
        }
        merged[key] = existing
      } else {
        insertionOrder.append(key)
        merged[key] = MergeEntry(
          key: key,
          driver: driver,
          displayName: displayName,
          email: email,
          plan: plan,
          hostLabels: [hostLabel],
          liveHosts: hostIsLive ? [host] : [],
          sourceLabels: sourceLabel.map { [$0] } ?? [],
          limits: limits
        )
      }
    }

    for feed in orderedFeeds {
      let hostLive = feed.state.isLive
      for provider in feed.providers where provider.enabled {
        guard let limits = provider.usageLimits, limits.unavailabilityReason == nil else {
          continue
        }
        let input = IdentityInput(
          driver: provider.driver,
          email: provider.email,
          workspaceId: provider.workspaceId,
          credentialFingerprint: limits.credentialFingerprint
        )
        let key = canonicalKey(for: input) ?? "provider:\(feed.host.rawValue):\(provider.instanceId)"
        upsert(
          key: key,
          driver: provider.driver,
          displayName: provider.displayName,
          email: provider.email,
          plan: provider.plan,
          host: feed.host,
          hostLabel: feed.label,
          hostIsLive: hostLive,
          sourceLabel: nil,
          limits: limits
        )
      }
    }

    for feed in orderedFeeds {
      let hostLive = feed.state.isLive
      for source in feed.sources {
        let scopeKey = sourceScopeKey(host: feed.host, source: source)

        for account in source.accounts {
          guard account.usageLimits.unavailabilityReason == nil else { continue }
          let input = IdentityInput(
            driver: account.driver,
            email: account.email,
            workspaceId: account.workspaceId,
            credentialFingerprint: account.usageLimits.credentialFingerprint
          )
          let fallbackKey =
            "source:\(scopeKey):\(account.id)\(normalizedNonEmpty(account.workspaceId).map { ":\($0)" } ?? "")"
          let key = canonicalKey(for: input) ?? fallbackKey
          let fallbackName = stripJSONSuffix(account.id)
          upsert(
            key: key,
            driver: account.driver,
            displayName: account.email == nil ? fallbackName : nil,
            email: account.email,
            plan: account.plan,
            host: feed.host,
            hostLabel: feed.label,
            hostIsLive: hostLive,
            sourceLabel: source.label,
            limits: account.usageLimits
          )
        }

        if source.kind == "http" {
          for quota in source.quotaAccounts where !quota.windows.isEmpty {
            let key = "quota:\(scopeKey):\(quota.id)"
            let limits = UsageLimits(checkedAt: source.checkedAt, windows: quota.windows)
            upsert(
              key: key,
              driver: source.label,
              displayName: quota.label,
              email: nil,
              plan: nil,
              host: feed.host,
              hostLabel: feed.label,
              hostIsLive: hostLive,
              sourceLabel: source.label,
              limits: limits
            )
          }
        }
      }
    }

    var noticesByKey = [String: AggregatedNotice]()
    var noticeOrder = [String]()
    func addNotice(id: String, title: String, message: String, hostLabel: String) {
      if let existing = noticesByKey[id] {
        var labels = existing.hostLabels
        if !labels.contains(hostLabel) { labels.append(hostLabel) }
        noticesByKey[id] = AggregatedNotice(
          id: id, title: existing.title, message: existing.message, hostLabels: labels)
      } else {
        noticeOrder.append(id)
        noticesByKey[id] = AggregatedNotice(
          id: id, title: title, message: message, hostLabels: [hostLabel])
      }
    }

    let workingKeys = Set(merged.keys)
    let connectedEnvIds = Set(orderedFeeds.compactMap(\.environmentId))

    for feed in orderedFeeds {
      for (envId, issue) in feed.peerIssues.sorted(by: { $0.key < $1.key }) {
        guard !connectedEnvIds.contains(envId) else { continue }
        let peerName = feed.discoveredPeers.first(where: { $0.environmentId == envId })?.label ?? envId
        addNotice(id: "peer:\(envId)", title: peerName, message: issue, hostLabel: feed.label)
      }

      for source in feed.sources {
        let scopeKey = sourceScopeKey(host: feed.host, source: source)
        if let err = source.error {
          addNotice(id: "srcerr:\(scopeKey)", title: source.label, message: err, hostLabel: feed.label)
        }
        if !source.unreadProviders.isEmpty {
          let list = source.unreadProviders.map(DriverNames.displayName).joined(separator: ", ")
          addNotice(
            id: "unread:\(scopeKey)",
            title: source.label,
            message: "Could not read limits for \(list).",
            hostLabel: feed.label
          )
        }
        for account in source.accounts {
          guard account.usageLimits.unavailable?.reason == "probeFailed" else { continue }
          let input = IdentityInput(
            driver: account.driver,
            email: account.email,
            workspaceId: account.workspaceId,
            credentialFingerprint: account.usageLimits.credentialFingerprint
          )
          let fallbackKey =
            "source:\(scopeKey):\(account.id)\(normalizedNonEmpty(account.workspaceId).map { ":\($0)" } ?? "")"
          let key = canonicalKey(for: input) ?? fallbackKey
          if !workingKeys.contains(key) {
            let label = account.email ?? stripJSONSuffix(account.id)
            let msg = account.usageLimits.unavailable?.message ?? "Could not read limits."
            addNotice(
              id: "probe:\(key)",
              title: "\(DriverNames.displayName(for: account.driver)) · \(label)",
              message: msg,
              hostLabel: feed.label
            )
          }
        }
      }
      for provider in feed.providers where provider.enabled {
        guard provider.usageLimits?.unavailable?.reason == "probeFailed" else { continue }
        let input = IdentityInput(
          driver: provider.driver,
          email: provider.email,
          workspaceId: provider.workspaceId,
          credentialFingerprint: provider.usageLimits?.credentialFingerprint
        )
        let key = canonicalKey(for: input) ?? "provider:\(feed.host.rawValue):\(provider.instanceId)"
        if !workingKeys.contains(key) {
          let title = provider.displayName ?? DriverNames.displayName(for: provider.driver)
          let msg = provider.usageLimits?.unavailable?.message ?? "Could not read limits."
          addNotice(id: "probe:\(key)", title: title, message: msg, hostLabel: feed.label)
        }
      }
    }

    let accounts: [AggregatedAccount] = insertionOrder.compactMap { key in
      guard let entry = merged[key] else { return nil }
      let cleanedWindows = normalizeWindows(for: entry.driver, windows: entry.limits.windows)
      let checkedAt = entry.limits.checkedAt
      let ageStale =
        checkedAt == .distantPast
        || now.timeIntervalSince(checkedAt) > staleThreshold
      let allHostsOffline = entry.liveHosts.isEmpty
      let driverName = DriverNames.displayName(for: entry.driver)

      let cleanDisplayName: String?
      if let dn = entry.displayName,
        !(entry.email != nil && dn.caseInsensitiveCompare(driverName) == .orderedSame)
      {
        cleanDisplayName = dn
      } else {
        cleanDisplayName = nil
      }

      return AggregatedAccount(
        id: entry.key,
        driver: entry.driver,
        driverDisplayName: driverName,
        displayName: cleanDisplayName,
        email: entry.email,
        plan: entry.plan,
        hostLabels: entry.hostLabels,
        sourceLabels: entry.sourceLabels,
        limits: cleanedWindows,
        updatedAt: checkedAt,
        isStale: allHostsOffline || ageStale
      )
    }.sorted { lhs, rhs in
      if lhs.driverDisplayName != rhs.driverDisplayName {
        return lhs.driverDisplayName.localizedCaseInsensitiveCompare(rhs.driverDisplayName)
          == .orderedAscending
      }
      let lhsSort = lhs.email ?? lhs.displayName ?? lhs.id
      let rhsSort = rhs.email ?? rhs.displayName ?? rhs.id
      if lhsSort != rhsSort {
        return lhsSort.localizedCaseInsensitiveCompare(rhsSort) == .orderedAscending
      }
      return lhs.id < rhs.id
    }

    let freshPercents = accounts.filter { !$0.isStale }.flatMap { $0.limits.map(\.usedPercent) }
    let allPercents = accounts.flatMap { $0.limits.map(\.usedPercent) }
    let peak = (freshPercents.isEmpty ? allPercents : freshPercents).max()

    let notices = noticeOrder.compactMap { noticesByKey[$0] }
    return AggregatedUsageState(accounts: accounts, notices: notices, peakUsedPercent: peak)
  }

  private static func normalizeWindows(for driver: String, windows: [UsageWindow]) -> [UsageWindow] {
    var result = windows
    if driver == "cursor" {
      let hasAuto = result.contains(where: { $0.id == "autoPercentUsed" })
      let hasApi = result.contains(where: { $0.id == "apiPercentUsed" })
      if hasAuto && hasApi {
        result.removeAll(where: { $0.id == "totalPercentUsed" })
      }
    }
    return result.sorted { lhs, rhs in
      if lhs.kind.sortRank != rhs.kind.sortRank {
        return lhs.kind.sortRank < rhs.kind.sortRank
      }
      if let lm = lhs.windowDurationMins, let rm = rhs.windowDurationMins, lm != rm {
        return lm < rm
      }
      return lhs.label.localizedCaseInsensitiveCompare(rhs.label) == .orderedAscending
    }
  }

  private static func baseIdentityKey(_ input: IdentityInput) -> String? {
    if let email = normalizedNonEmpty(input.email)?.lowercased() {
      return "\(input.driver):\(email)"
    }
    if let fp = normalizedNonEmpty(input.credentialFingerprint) {
      return "\(input.driver):credential:\(fp)"
    }
    return nil
  }

  public static func sourceScopeKey(host: HostID, source: UsageLimitSourceRecord) -> String {
    if let endpoint = normalizedNonEmpty(source.endpoint), !isLoopbackEndpoint(endpoint) {
      return endpoint
    }
    return "\(host.rawValue):\(source.id)"
  }

  public static func isLoopbackEndpoint(_ endpoint: String) -> Bool {
    guard let url = URL(string: endpoint), let rawHost = url.host?.lowercased() else {
      return true
    }
    let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    if host == "localhost" || host == "::1" || host.hasSuffix(".localhost") {
      return true
    }
    if host.hasPrefix("127.") || host.hasPrefix("::ffff:127.") {
      return true
    }
    return false
  }

  private static func stripJSONSuffix(_ id: String) -> String {
    if id.lowercased().hasSuffix(".json") {
      return String(id.dropLast(5))
    }
    return id
  }

  private static func normalizedNonEmpty(_ s: String?) -> String? {
    guard let s else { return nil }
    let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }
}
