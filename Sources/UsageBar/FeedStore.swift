import Foundation
import ServiceManagement
import SwiftUI
import UsageBarCore

@MainActor
public final class FeedStore: ObservableObject {
  public let store: SessionStore

  @Published public private(set) var snapshots: [HostID: FeedSnapshot] = [
    .local: FeedSnapshot(host: .local, state: .connecting)
  ]
  @Published public private(set) var now = Date()
  @Published public var showFullEmails: Bool {
    didSet { UserDefaults.standard.set(showFullEmails, forKey: "showFullEmails") }
  }
  @Published public var launchAtLogin: Bool = false

  private var clients: [HostID: FeedClient] = [:]
  private var clockTimer: Task<Void, Never>?

  public init(store: SessionStore = SessionStore()) {
    self.store = store
    self.showFullEmails = UserDefaults.standard.bool(forKey: "showFullEmails")
    self.launchAtLogin = SMAppService.mainApp.status == .enabled
  }

  public var activeSnapshots: [FeedSnapshot] {
    snapshots.values.sorted { lhs, rhs in
      if lhs.host.isLocal != rhs.host.isLocal { return lhs.host.isLocal }
      if lhs.label != rhs.label {
        return lhs.label.localizedCaseInsensitiveCompare(rhs.label) == .orderedAscending
      }
      return lhs.host < rhs.host
    }
  }

  public var remoteHosts: [FeedSnapshot] {
    activeSnapshots.filter { $0.host.isRemote }
  }

  public var aggregated: AggregatedUsageState {
    UsageAggregator.aggregate(feeds: activeSnapshots, now: now)
  }

  public var isRefreshing: Bool {
    activeSnapshots.contains { $0.isRefreshing }
  }

  public var anyPairRequired: Bool {
    activeSnapshots.contains {
      if case .pairRequired = $0.state { return true }
      return false
    }
  }

  public var allOffline: Bool {
    activeSnapshots.allSatisfy { !$0.state.isLive && $0.state != .connecting }
  }

  /// Linked machines reported by `peerLinks.names` that are not yet paired on this Mac.
  public var unpairedDiscoveredPeers: [PeerLinkSummary] {
    let knownEnvIds = Set(activeSnapshots.compactMap(\.environmentId))
    var seen = Set<String>()
    var result = [PeerLinkSummary]()
    for snap in activeSnapshots {
      for peer in snap.discoveredPeers {
        if knownEnvIds.contains(peer.environmentId) { continue }
        if store.configuredHost(forEnvironmentId: peer.environmentId) != nil { continue }
        if seen.insert(peer.environmentId).inserted {
          result.append(peer)
        }
      }
    }
    return result
  }

  public var anyHostCanAutoPairPeers: Bool {
    activeSnapshots.contains { $0.canAutoPairPeers }
  }

  public func start() {
    ensureClientsForConfiguredHosts()

    if clockTimer == nil {
      clockTimer = Task { [weak self] in
        while !Task.isCancelled {
          try? await Task.sleep(for: .seconds(30))
          self?.now = Date()
        }
      }
    }
  }

  public func ensureClientsForConfiguredHosts() {
    for host in store.listConfiguredHosts() {
      ensureClient(for: host)
    }
  }

  private func ensureClient(for host: HostID) {
    if snapshots[host] == nil {
      snapshots[host] = FeedSnapshot(host: host, state: .connecting)
    }
    guard clients[host] == nil else { return }
    let client = FeedClient(
      host: host,
      store: store,
      onUpdate: { [weak self] snap in
        Task { @MainActor [weak self] in
          guard let self, self.clients[host] != nil else { return }
          self.snapshots[host] = snap
          self.now = Date()
        }
      },
      onPeerPaired: { [weak self] peerHost in
        Task { @MainActor [weak self] in
          self?.ensureClient(for: peerHost)
          if let peerClient = self?.clients[peerHost] {
            await peerClient.wake()
          }
        }
      }
    )
    clients[host] = client
    Task { await client.start() }
  }

  public func refreshAll() {
    now = Date()
    ensureClientsForConfiguredHosts()
    for client in clients.values {
      Task { await client.refresh() }
    }
  }

  public func syncLinkedPeers() {
    now = Date()
    ensureClientsForConfiguredHosts()
    for client in clients.values {
      Task { await client.syncLinkedPeers() }
    }
  }

  public func forgetHost(_ host: HostID) {
    guard host.isRemote else { return }
    if let client = clients.removeValue(forKey: host) {
      Task { await client.stop() }
    }
    snapshots.removeValue(forKey: host)
    store.forgetHost(host)
    now = Date()
  }

  public func popoverOpened() {
    now = Date()
    launchAtLogin = SMAppService.mainApp.status == .enabled
    ensureClientsForConfiguredHosts()

    let refreshThreshold: TimeInterval = 60
    for (host, snap) in snapshots {
      if snap.state.isLive,
        let last = snap.lastMessageAt,
        now.timeIntervalSince(last) > refreshThreshold,
        let client = clients[host]
      {
        Task { await client.refresh() }
      }
    }
  }

  public func handleSystemWake() {
    now = Date()
    ensureClientsForConfiguredHosts()
    for client in clients.values {
      Task { await client.wake() }
    }
  }

  public func setLaunchAtLogin(_ enabled: Bool) {
    do {
      if enabled {
        try SMAppService.mainApp.register()
      } else {
        try SMAppService.mainApp.unregister()
      }
    } catch {
      // Revert toggle to actual OS state
    }
    launchAtLogin = SMAppService.mainApp.status == .enabled
  }

  public func pairHost(
    isRemote: Bool,
    credential: String,
    remoteURLString: String?,
    customLabel: String? = nil,
    allowPeerAutoPair: Bool = true
  ) async throws {
    let trimmedCred = credential.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedCred.isEmpty else {
      throw NSError(
        domain: "UsageBar",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Pairing token cannot be empty."]
      )
    }

    let baseURL: URL
    let storedURL: URL?
    if isRemote {
      guard let rawURL = remoteURLString?.trimmingCharacters(in: .whitespacesAndNewlines),
        let parsed = URL(string: rawURL)
      else {
        throw OriginDiscoveryError.invalidRemoteOrigin("Enter a valid https:// origin.")
      }
      baseURL = try RuntimeDiscovery.validateRemoteOrigin(parsed)
      storedURL = baseURL
    } else {
      baseURL = try RuntimeDiscovery.discoverLocalOrigin()
      storedURL = nil
    }

    let endpoint = baseURL.appendingPathComponent(".well-known/t3/environment")
    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = 15
    let session = URLSession(configuration: cfg, delegate: NoRedirectDelegate(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }

    let (data, response) = try await session.data(
      for: URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData)
    )
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard status == 200, response.url == endpoint,
      let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let envId = dict["environmentId"] as? String, !envId.isEmpty
    else {
      throw OriginDiscoveryError.unexpectedResponse(status)
    }

    let serverLabel = (dict["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanCustom = customLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
    let finalLabel: String?
    if let cleanCustom, !cleanCustom.isEmpty {
      finalLabel = cleanCustom
    } else if let serverLabel, !serverLabel.isEmpty {
      finalLabel = serverLabel
    } else {
      finalLabel = nil
    }

    let targetHost: HostID
    if isRemote {
      targetHost = store.configuredHost(forEnvironmentId: envId) ?? HostID.peer(environmentId: envId)
    } else {
      targetHost = .local
    }

    let bootstrap = BootstrapCredential(
      credential: trimmedCred,
      environmentId: envId,
      url: storedURL,
      label: finalLabel,
      allowPeerAutoPair: allowPeerAutoPair
    )
    try store.saveBootstrap(bootstrap, for: targetHost)

    ensureClient(for: targetHost)
    if let client = clients[targetHost] {
      await client.wake()
    }
  }
}
