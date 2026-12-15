import Foundation
import ServiceManagement
import SwiftUI
import UsageBarCore

@MainActor
public final class FeedStore: ObservableObject {
  public let store: SessionStore

  @Published public private(set) var localSnapshot = FeedSnapshot(host: .local, state: .connecting)
  @Published public private(set) var remoteSnapshot = FeedSnapshot(host: .remote, state: .connecting)
  @Published public private(set) var hasRemote: Bool
  @Published public private(set) var now = Date()
  @Published public var showFullEmails: Bool {
    didSet { UserDefaults.standard.set(showFullEmails, forKey: "showFullEmails") }
  }
  @Published public var launchAtLogin: Bool = false

  private var localClient: FeedClient?
  private var remoteClient: FeedClient?
  private var clockTimer: Task<Void, Never>?

  public init(store: SessionStore = SessionStore()) {
    self.store = store
    self.hasRemote = store.hasConfiguration(for: .remote)
    self.showFullEmails = UserDefaults.standard.bool(forKey: "showFullEmails")
    self.launchAtLogin = SMAppService.mainApp.status == .enabled
  }

  public var activeSnapshots: [FeedSnapshot] {
    hasRemote ? [localSnapshot, remoteSnapshot] : [localSnapshot]
  }

  public var aggregated: AggregatedUsageState {
    UsageAggregator.aggregate(feeds: activeSnapshots, now: now)
  }

  public var isRefreshing: Bool {
    localSnapshot.isRefreshing || (hasRemote && remoteSnapshot.isRefreshing)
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

  public func start() {
    if localClient == nil {
      let client = FeedClient(host: .local, store: store) { [weak self] snap in
        Task { @MainActor [weak self] in
          self?.localSnapshot = snap
          self?.now = Date()
        }
      }
      localClient = client
      Task { await client.start() }
    }

    ensureRemoteClientIfConfigured()

    if clockTimer == nil {
      clockTimer = Task { [weak self] in
        while !Task.isCancelled {
          try? await Task.sleep(for: .seconds(30))
          self?.now = Date()
        }
      }
    }
  }

  public func ensureRemoteClientIfConfigured() {
    let configured = store.hasConfiguration(for: .remote)
    hasRemote = configured
    if configured && remoteClient == nil {
      let client = FeedClient(host: .remote, store: store) { [weak self] snap in
        Task { @MainActor [weak self] in
          self?.remoteSnapshot = snap
          self?.now = Date()
        }
      }
      remoteClient = client
      Task { await client.start() }
    }
  }

  public func refreshAll() {
    now = Date()
    ensureRemoteClientIfConfigured()
    if let localClient {
      Task { await localClient.refresh() }
    }
    if hasRemote, let remoteClient {
      Task { await remoteClient.refresh() }
    }
  }

  public func popoverOpened() {
    now = Date()
    launchAtLogin = SMAppService.mainApp.status == .enabled
    ensureRemoteClientIfConfigured()

    let refreshThreshold: TimeInterval = 60
    if localSnapshot.state.isLive,
      let last = localSnapshot.lastMessageAt,
      now.timeIntervalSince(last) > refreshThreshold,
      let localClient
    {
      Task { await localClient.refresh() }
    }
    if hasRemote, remoteSnapshot.state.isLive,
      let last = remoteSnapshot.lastMessageAt,
      now.timeIntervalSince(last) > refreshThreshold,
      let remoteClient
    {
      Task { await remoteClient.refresh() }
    }
  }

  public func handleSystemWake() {
    now = Date()
    ensureRemoteClientIfConfigured()
    if let localClient {
      Task { await localClient.wake() }
    }
    if hasRemote, let remoteClient {
      Task { await remoteClient.wake() }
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
    host: HostKind,
    credential: String,
    remoteURLString: String?,
    customLabel: String? = nil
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
    if host.isRemote {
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

    let cleanLabel = customLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
    let bootstrap = BootstrapCredential(
      credential: trimmedCred,
      environmentId: envId,
      url: storedURL,
      label: cleanLabel?.isEmpty == true ? nil : cleanLabel
    )
    try store.saveBootstrap(bootstrap, for: host)

    if host == .remote {
      ensureRemoteClientIfConfigured()
      if let remoteClient {
        await remoteClient.wake()
      }
    } else if let localClient {
      await localClient.wake()
    }
  }
}
