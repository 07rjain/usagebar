import Foundation

// MARK: - Host Identifier & Feed State

public struct HostID: RawRepresentable, Codable, Sendable, Hashable, Comparable, Identifiable {
  public let rawValue: String

  public var id: String { rawValue }

  public static let local = HostID(rawValue: "local")
  public static let remote = HostID(rawValue: "remote")

  public init(rawValue: String) {
    let cleaned = rawValue
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: "/", with: "-")
      .replacingOccurrences(of: "..", with: "-")
    self.rawValue = cleaned.isEmpty ? "remote" : cleaned
  }

  public static func peer(environmentId: String) -> HostID {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
    let safe = environmentId.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
    return HostID(rawValue: "peer-\(String(safe))")
  }

  public var isLocal: Bool { rawValue == "local" }
  public var isRemote: Bool { !isLocal }

  public var defaultDisplayName: String {
    isLocal ? "Mac" : "Remote"
  }

  public static func < (lhs: HostID, rhs: HostID) -> Bool {
    if lhs.isLocal != rhs.isLocal { return lhs.isLocal }
    return lhs.rawValue < rhs.rawValue
  }
}

public struct PeerLinkSummary: Codable, Sendable, Equatable, Hashable, Identifiable {
  public let environmentId: String
  public let label: String

  public var id: String { environmentId }

  public init(environmentId: String, label: String) {
    self.environmentId = environmentId
    self.label = label
  }
}

public enum PeerPairClientOutcome: Sendable, Equatable {
  case credential(environmentId: String, label: String, urls: [String], credential: String)
  case unsupported(environmentId: String, label: String, reason: String)
  case failure(String)
}

public enum FeedConnectionState: Equatable, Sendable {
  case connecting
  case live
  case offline(String)
  case idMismatch(String)
  case pairRequired(String)

  public var isLive: Bool {
    if case .live = self { return true }
    return false
  }

  public var shortLabel: String {
    switch self {
    case .connecting: return "Connecting"
    case .live: return "Live"
    case .offline: return "Offline"
    case .idMismatch: return "ID mismatch"
    case .pairRequired: return "Pair again"
    }
  }

  public var detail: String? {
    switch self {
    case .connecting, .live:
      return nil
    case .offline(let msg), .idMismatch(let msg), .pairRequired(let msg):
      return msg
    }
  }
}

public struct FeedSnapshot: Sendable, Equatable {
  public var host: HostID
  public var label: String
  public var environmentId: String?
  public var state: FeedConnectionState
  public var providers: [ProviderRecord]
  public var sources: [UsageLimitSourceRecord]
  public var lastMessageAt: Date?
  public var lastRefreshError: String?
  public var isRefreshing: Bool
  public var discoveredPeers: [PeerLinkSummary]
  public var canAutoPairPeers: Bool
  public var peerIssues: [String: String]

  public init(
    host: HostID,
    label: String? = nil,
    environmentId: String? = nil,
    state: FeedConnectionState = .connecting,
    providers: [ProviderRecord] = [],
    sources: [UsageLimitSourceRecord] = [],
    lastMessageAt: Date? = nil,
    lastRefreshError: String? = nil,
    isRefreshing: Bool = false,
    discoveredPeers: [PeerLinkSummary] = [],
    canAutoPairPeers: Bool = false,
    peerIssues: [String: String] = [:]
  ) {
    self.host = host
    self.label = label ?? host.defaultDisplayName
    self.environmentId = environmentId
    self.state = state
    self.providers = providers
    self.sources = sources
    self.lastMessageAt = lastMessageAt
    self.lastRefreshError = lastRefreshError
    self.isRefreshing = isRefreshing
    self.discoveredPeers = discoveredPeers
    self.canAutoPairPeers = canAutoPairPeers
    self.peerIssues = peerIssues
  }
}

// MARK: - Session & Bootstrap

public enum KeyStorageKind: String, Codable, Sendable, Equatable {
  case raw
  case secureEnclave
}

public struct Session: Codable, Sendable, Equatable {
  public let key: Data
  public let keyKind: KeyStorageKind?
  public let token: String
  public let expires: Date
  public let environmentId: String
  public let url: URL?
  public let label: String?
  public let scopes: [String]?

  public var effectiveKeyKind: KeyStorageKind {
    keyKind ?? .raw
  }

  public var hasPeerAutoPairScope: Bool {
    scopes?.contains("access:write") == true
  }

  public init(
    key: Data,
    keyKind: KeyStorageKind? = nil,
    token: String,
    expires: Date,
    environmentId: String,
    url: URL?,
    label: String? = nil,
    scopes: [String]? = nil
  ) {
    self.key = key
    self.keyKind = keyKind
    self.token = token
    self.expires = expires
    self.environmentId = environmentId
    self.url = url
    self.label = label
    self.scopes = scopes
  }
}

public struct BootstrapCredential: Codable, Sendable, Equatable {
  public let credential: String
  public let environmentId: String
  public let url: URL?
  public let label: String?
  public let allowPeerAutoPair: Bool?

  public init(
    credential: String,
    environmentId: String,
    url: URL? = nil,
    label: String? = nil,
    allowPeerAutoPair: Bool? = nil
  ) {
    self.credential = credential
    self.environmentId = environmentId
    self.url = url
    self.label = label
    self.allowPeerAutoPair = allowPeerAutoPair
  }
}

// MARK: - Protocol Records

public enum WindowKind: String, Codable, Sendable, Equatable {
  case session
  case weekly
  case monthly
  case other

  public var sortRank: Int {
    switch self {
    case .session: return 0
    case .weekly: return 1
    case .monthly: return 2
    case .other: return 3
    }
  }
}

public struct UsageWindow: Sendable, Equatable, Hashable {
  public let id: String
  public let kind: WindowKind
  public let label: String
  public let usedPercent: Double
  public let resetsAt: Date?
  public let windowDurationMins: Int?
  public let modelIds: [String]

  public init(
    id: String,
    kind: WindowKind = .other,
    label: String,
    usedPercent: Double,
    resetsAt: Date? = nil,
    windowDurationMins: Int? = nil,
    modelIds: [String] = []
  ) {
    self.id = id
    self.kind = kind
    self.label = label
    self.usedPercent = usedPercent
    self.resetsAt = resetsAt
    self.windowDurationMins = windowDurationMins
    self.modelIds = modelIds
  }
}

public struct UsageUnavailable: Sendable, Equatable {
  public let reason: String
  public let message: String?

  public init(reason: String, message: String?) {
    self.reason = reason
    self.message = message
  }
}

public struct UsageLimits: Sendable, Equatable {
  public var checkedAt: Date
  public var windows: [UsageWindow]
  public var credentialFingerprint: String?
  public var unavailable: UsageUnavailable?

  public init(
    checkedAt: Date,
    windows: [UsageWindow],
    credentialFingerprint: String? = nil,
    unavailable: UsageUnavailable? = nil
  ) {
    self.checkedAt = checkedAt
    self.windows = windows
    self.credentialFingerprint = credentialFingerprint
    self.unavailable = unavailable
  }

  public var unavailabilityReason: String? {
    if let unavailable {
      if unavailable.reason == "unsupported" {
        return unavailable.message ?? "This account has no subscription limits."
      }
      if unavailable.reason == "probeFailed" {
        return unavailable.message ?? "Could not read limits."
      }
    }
    if windows.isEmpty {
      return "No limits reported."
    }
    return nil
  }
}

public struct ProviderRecord: Sendable, Equatable {
  public let instanceId: String
  public let driver: String
  public let enabled: Bool
  public let displayName: String?
  public let email: String?
  public let plan: String?
  public let workspaceId: String?
  public var usageLimits: UsageLimits?

  public init(
    instanceId: String,
    driver: String,
    enabled: Bool,
    displayName: String? = nil,
    email: String? = nil,
    plan: String? = nil,
    workspaceId: String? = nil,
    usageLimits: UsageLimits? = nil
  ) {
    self.instanceId = instanceId
    self.driver = driver
    self.enabled = enabled
    self.displayName = displayName
    self.email = email
    self.plan = plan
    self.workspaceId = workspaceId
    self.usageLimits = usageLimits
  }
}

public struct SourceAccountRecord: Sendable, Equatable {
  public let id: String
  public let driver: String
  public let email: String?
  public let plan: String?
  public let workspaceId: String?
  public var usageLimits: UsageLimits

  public init(
    id: String,
    driver: String,
    email: String? = nil,
    plan: String? = nil,
    workspaceId: String? = nil,
    usageLimits: UsageLimits
  ) {
    self.id = id
    self.driver = driver
    self.email = email
    self.plan = plan
    self.workspaceId = workspaceId
    self.usageLimits = usageLimits
  }
}

public struct QuotaAccountRecord: Sendable, Equatable {
  public let id: String
  public let label: String
  public let providerInstanceId: String?
  public let windows: [UsageWindow]

  public init(
    id: String,
    label: String,
    providerInstanceId: String? = nil,
    windows: [UsageWindow]
  ) {
    self.id = id
    self.label = label
    self.providerInstanceId = providerInstanceId
    self.windows = windows
  }
}

public struct UsageLimitSourceRecord: Sendable, Equatable {
  public let id: String
  public let kind: String
  public let label: String
  public let endpoint: String?
  public var checkedAt: Date
  public var accounts: [SourceAccountRecord]
  public var quotaAccounts: [QuotaAccountRecord]
  public var unreadProviders: [String]
  public var error: String?

  public init(
    id: String,
    kind: String,
    label: String,
    endpoint: String? = nil,
    checkedAt: Date,
    accounts: [SourceAccountRecord] = [],
    quotaAccounts: [QuotaAccountRecord] = [],
    unreadProviders: [String] = [],
    error: String? = nil
  ) {
    self.id = id
    self.kind = kind
    self.label = label
    self.endpoint = endpoint
    self.checkedAt = checkedAt
    self.accounts = accounts
    self.quotaAccounts = quotaAccounts
    self.unreadProviders = unreadProviders
    self.error = error
  }
}

// MARK: - Aggregated View Models

public enum UsageBand: String, Sendable, Equatable {
  /// 0–25% used (75–100% remaining)
  case low
  /// 25–50% used (50–75% remaining)
  case moderate
  /// 50–75% used (25–50% remaining)
  case high
  /// 75–100% used (0–25% remaining)
  case critical

  public init(usedPercent: Double) {
    let clamped = min(100, max(0, usedPercent.isFinite ? usedPercent : 0))
    if clamped >= 75 {
      self = .critical
    } else if clamped >= 50 {
      self = .high
    } else if clamped >= 25 {
      self = .moderate
    } else {
      self = .low
    }
  }

  public var rangeLabel: String {
    switch self {
    case .low: return "0–25%"
    case .moderate: return "25–50%"
    case .high: return "50–75%"
    case .critical: return "75–100%"
    }
  }
}

public struct AggregatedAccount: Sendable, Equatable, Identifiable {
  public let id: String
  public let driver: String
  public let driverDisplayName: String
  public let displayName: String?
  public let email: String?
  public let plan: String?
  public let hostLabels: [String]
  public let sourceLabels: [String]
  public let limits: [UsageWindow]
  public let updatedAt: Date
  public let isStale: Bool

  public init(
    id: String,
    driver: String,
    driverDisplayName: String,
    displayName: String?,
    email: String?,
    plan: String?,
    hostLabels: [String],
    sourceLabels: [String],
    limits: [UsageWindow],
    updatedAt: Date,
    isStale: Bool
  ) {
    self.id = id
    self.driver = driver
    self.driverDisplayName = driverDisplayName
    self.displayName = displayName
    self.email = email
    self.plan = plan
    self.hostLabels = hostLabels
    self.sourceLabels = sourceLabels
    self.limits = limits
    self.updatedAt = updatedAt
    self.isStale = isStale
  }
}

public struct AggregatedNotice: Sendable, Equatable, Identifiable {
  public let id: String
  public let title: String
  public let message: String
  public let hostLabels: [String]

  public init(id: String, title: String, message: String, hostLabels: [String]) {
    self.id = id
    self.title = title
    self.message = message
    self.hostLabels = hostLabels
  }
}

public struct AggregatedUsageState: Sendable, Equatable {
  public let accounts: [AggregatedAccount]
  public let notices: [AggregatedNotice]
  public let peakUsedPercent: Double?

  public init(
    accounts: [AggregatedAccount],
    notices: [AggregatedNotice],
    peakUsedPercent: Double?
  ) {
    self.accounts = accounts
    self.notices = notices
    self.peakUsedPercent = peakUsedPercent
  }
}

// MARK: - Helpers

public enum DriverNames {
  private static let map: [String: String] = [
    "antigravity": "Antigravity",
    "codex": "Codex",
    "claudeAgent": "Claude",
    "claude": "Claude",
    "cursor": "Cursor",
    "grok": "Grok Build",
    "grokBuild": "Grok Build",
    "grokBuildLegacy": "Grok Build (legacy ACP)",
    "fx": "fx",
    "kiro": "Kiro",
    "muse": "Muse Code",
    "museCode": "Muse Code",
    "acpRegistry": "ACP Registry",
    "pi": "Pi",
    "opencode": "OpenCode",
    "gemini": "Gemini",
  ]

  public static func displayName(for driver: String) -> String {
    if let mapped = map[driver] { return mapped }
    guard let first = driver.first else { return "Provider" }
    return first.uppercased() + driver.dropFirst()
  }
}

public enum TimestampParser {
  private static let lock = NSLock()
  nonisolated(unsafe) private static let isoFractional: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
  }()
  nonisolated(unsafe) private static let isoBasic: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f
  }()

  public static func parse(_ value: Any?) -> Date? {
    if let num = value as? Double {
      guard num.isFinite else { return nil }
      return Date(timeIntervalSince1970: num > 1e11 ? num / 1000.0 : num)
    }
    if let num = value as? Int {
      let d = Double(num)
      return Date(timeIntervalSince1970: d > 1e11 ? d / 1000.0 : d)
    }
    guard let str = value as? String, !str.isEmpty else { return nil }
    lock.lock()
    defer { lock.unlock() }
    return isoFractional.date(from: str) ?? isoBasic.date(from: str)
  }
}
