import Foundation

public actor FeedClient {
  public let host: HostID
  private let store: SessionStore
  private let stateDirectory: URL
  private let httpClient: URLSession
  private let onUpdate: @Sendable (FeedSnapshot) -> Void
  private let onPeerPaired: @Sendable (HostID) -> Void

  private var snapshot: FeedSnapshot
  private var activeConnection: WebSocketConnection?
  private var backoffSleepTask: Task<Bool, Never>?
  private var runTask: Task<Void, Never>?

  private var sequence = 1
  private var pendingRefreshIds = Set<String>()
  private var pendingPeerNamesIds = Set<String>()
  private var pendingPeerPairRequests = [String: String]() // requestId -> environmentId
  private var inFlightPeerAutoPairs = Set<String>()
  private var lastWireActivityAt = Date.distantPast
  private var forceRenew = false
  private var immediateReconnect = false
  private var pendingRefreshAfterConnect = false
  private var stopped = false

  private let renewalLeadSeconds: TimeInterval = FeedLivenessPolicy.defaultRenewalLeadSeconds
  private let livenessCheckIntervalSeconds: TimeInterval = 15
  private let refreshTimeoutSeconds: TimeInterval = 25
  private let backgroundRefreshIntervalSeconds: TimeInterval = 300
  private let pairPollIntervalSeconds: TimeInterval = 5

  public init(
    host: HostID,
    store: SessionStore = SessionStore(),
    stateDirectory: URL = RuntimeDiscovery.defaultStateDirectory(),
    onUpdate: @escaping @Sendable (FeedSnapshot) -> Void,
    onPeerPaired: @escaping @Sendable (HostID) -> Void = { _ in }
  ) {
    self.host = host
    self.store = store
    self.stateDirectory = stateDirectory
    self.onUpdate = onUpdate
    self.onPeerPaired = onPeerPaired
    self.snapshot = FeedSnapshot(host: host, state: .connecting)

    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 15
    config.timeoutIntervalForResource = 30
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    self.httpClient = URLSession(configuration: config, delegate: NoRedirectDelegate(), delegateQueue: nil)
  }

  public func start() {
    guard runTask == nil else { return }
    stopped = false
    runTask = Task { [weak self] in
      await self?.runLoop()
    }
  }

  public func stop() {
    stopped = true
    immediateReconnect = false
    pendingRefreshAfterConnect = false
    backoffSleepTask?.cancel()
    closeActiveConnection()
    runTask?.cancel()
    runTask = nil
  }

  public func wake() {
    immediateReconnect = true
    backoffSleepTask?.cancel()
    if let conn = activeConnection {
      conn.close(with: FeedLoopError.retryable("Reconnecting…"))
    }
  }

  public func refresh() {
    guard let conn = activeConnection, snapshot.state.isLive else {
      pendingRefreshAfterConnect = true
      immediateReconnect = true
      snapshot.isRefreshing = true
      snapshot.lastRefreshError = nil
      emit()
      wake()
      return
    }
    snapshot.isRefreshing = true
    snapshot.lastRefreshError = nil
    emit()
    Task { [weak self] in
      await self?.sendRefreshRPC(on: conn)
      await self?.sendPeerLinksNamesRPC(on: conn)
    }
  }

  public func syncLinkedPeers() {
    guard let conn = activeConnection, snapshot.state.isLive else { return }
    snapshot.peerIssues.removeAll()
    emit()
    Task { [weak self] in
      await self?.sendPeerLinksNamesRPC(on: conn)
    }
  }

  public func currentSnapshot() -> FeedSnapshot {
    snapshot
  }

  // MARK: - Main Loop

  private func runLoop() async {
    var retryDelay: TimeInterval = 2

    while !Task.isCancelled && !stopped {
      snapshot.state = .connecting
      snapshot.isRefreshing = pendingRefreshAfterConnect
      emit()

      let previousMessageAt = snapshot.lastMessageAt
      let wasForced = forceRenew

      do {
        try await connectAndStream()
      } catch let err as FeedLoopError {
        switch err {
        case .pairRequired(let msg):
          snapshot.state = .pairRequired(msg)
          snapshot.isRefreshing = false
          pendingRefreshAfterConnect = false
          immediateReconnect = false
          clearPendingRPCs()
          emit()
          closeActiveConnection()
          await waitUntilPairOrWake()
          retryDelay = 2
          continue

        case .identityMismatch(let msg):
          snapshot.state = .idMismatch(msg)

        case .retryable(let msg):
          snapshot.state = .offline(msg)
        }
      } catch let err as OriginDiscoveryError {
        switch err {
        case .environmentIdMismatch, .invalidRemoteOrigin:
          snapshot.state = .idMismatch(err.localizedDescription)
        default:
          snapshot.state = .offline(err.localizedDescription)
        }
      } catch let err as SessionStoreError {
        snapshot.state = .pairRequired(err.localizedDescription)
        snapshot.isRefreshing = false
        pendingRefreshAfterConnect = false
        immediateReconnect = false
        clearPendingRPCs()
        emit()
        closeActiveConnection()
        await waitUntilPairOrWake()
        retryDelay = 2
        continue
      } catch is CancellationError {
        if stopped || Task.isCancelled { break }
        snapshot.state = .offline("Reconnecting…")
      } catch {
        snapshot.state = .offline(error.localizedDescription)
      }

      closeActiveConnection()
      let retryImmediately = immediateReconnect || (forceRenew && !wasForced)
      immediateReconnect = false
      if !retryImmediately {
        pendingRefreshAfterConnect = false
      }
      snapshot.isRefreshing = retryImmediately && pendingRefreshAfterConnect
      clearPendingRPCs()
      emit()

      if stopped || Task.isCancelled { break }
      if retryImmediately {
        retryDelay = 2
        continue
      }
      if snapshot.lastMessageAt != previousMessageAt {
        retryDelay = 2
      }

      await sleepInterruptible(seconds: retryDelay)
      retryDelay = min(120, retryDelay * 2)
    }
  }

  private func clearPendingRPCs() {
    pendingRefreshIds.removeAll()
    pendingPeerNamesIds.removeAll()
    pendingPeerPairRequests.removeAll()
    inFlightPeerAutoPairs.removeAll()
  }

  private func waitUntilPairOrWake() async {
    while !Task.isCancelled && !stopped {
      if FileManager.default.fileExists(atPath: store.bootstrapURL(for: host).path) {
        return
      }
      let sleptNormally = await sleepInterruptible(seconds: pairPollIntervalSeconds)
      if !sleptNormally {
        return
      }
    }
  }

  @discardableResult
  private func sleepInterruptible(seconds: TimeInterval) async -> Bool {
    let task = Task<Bool, Never> {
      do {
        try await Task.sleep(for: .seconds(seconds))
        return true
      } catch {
        return false
      }
    }
    backoffSleepTask = task
    let completed = await task.value
    if backoffSleepTask == task {
      backoffSleepTask = nil
    }
    return completed
  }

  private func closeActiveConnection() {
    activeConnection?.close()
    activeConnection = nil
  }

  // MARK: - Connection, Auth & Stream

  private func connectAndStream() async throws {
    let loaded = try store.loadCredential(for: host)
    var session: Session
    let isBootstrap: Bool
    let requestPeerAutoPairScope: Bool

    switch loaded {
    case .bootstrap(let bootstrap):
      let signer = try DPoPSigner.generate(preferSecureEnclave: true)
      session = Session(
        key: signer.keyData,
        keyKind: signer.keyKind,
        token: bootstrap.credential,
        expires: .distantPast,
        environmentId: bootstrap.environmentId,
        url: bootstrap.url,
        label: bootstrap.label
      )
      isBootstrap = true
      requestPeerAutoPairScope = bootstrap.allowPeerAutoPair ?? false

    case .session(let existing):
      session = existing
      isBootstrap = false
      requestPeerAutoPairScope = existing.hasPeerAutoPairScope
    }

    snapshot.environmentId = session.environmentId
    if let customLabel = session.label, !customLabel.isEmpty {
      snapshot.label = customLabel
    } else {
      snapshot.label = host.defaultDisplayName
    }

    let (baseURL, envLabel) = try await verifyOrigin(for: session)
    if session.label == nil, let envLabel, !envLabel.isEmpty {
      snapshot.label = envLabel
    }

    let needsExchange = isBootstrap || forceRenew || session.expires.timeIntervalSinceNow <= renewalLeadSeconds
    if needsExchange {
      session = try await exchangeToken(
        session,
        isInitialBootstrap: isBootstrap,
        requestPeerAutoPairScope: requestPeerAutoPairScope,
        at: baseURL
      )
      forceRenew = false
    }

    snapshot.canAutoPairPeers = session.hasPeerAutoPairScope

    let ticket = try await fetchWebSocketTicket(session: session, at: baseURL, alreadyRenewed: needsExchange)
    let wsURL = try buildWebSocketURL(baseURL: baseURL, ticket: ticket, session: session)

    let conn = WebSocketConnection(url: wsURL)
    activeConnection = conn
    lastWireActivityAt = Date()
    conn.start()

    let sessionExpiresAt = session.expires
    let watchdogTask = Task { [weak self] in
      await self?.runLivenessWatchdog(for: conn, expiresAt: sessionExpiresAt)
    }

    let periodicRefreshTask = Task { [weak self] in
      await self?.runPeriodicRefresh(for: conn)
    }

    defer {
      watchdogTask.cancel()
      periodicRefreshTask.cancel()
      conn.close()
    }

    sequence = 1
    clearPendingRPCs()
    try await sendRPC(
      on: conn,
      tag: "subscribeServerConfig",
      payload: [
        "usageLimitSources": true,
        "omitKeybindings": true,
        "workspaceSnapshotsOnDemand": true,
        "providerCatalogsOnDemand": true,
        "checkStampDeltas": true,
      ]
    )

    // Discover all interconnected peer environments on this host
    await sendPeerLinksNamesRPC(on: conn)

    for try await data in conn.messages {
      if Task.isCancelled || stopped { break }
      lastWireActivityAt = Date()

      guard let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        continue
      }

      switch dict["_tag"] as? String {
      case "Ping":
        try await sendJSON(["_tag": "Pong"], on: conn)

      case "Pong":
        break

      case "Chunk":
        if let values = dict["values"] as? [[String: Any]] {
          for item in values {
            handleStreamEvent(item, on: conn)
          }
        }

      case "Exit":
        let reqId = dict["requestId"] as? String
        let exitDict = dict["exit"] as? [String: Any] ?? [:]

        if reqId == "1" {
          throw FeedLoopError.retryable("Config stream closed by server.")
        }

        if let reqId, pendingRefreshIds.remove(reqId) != nil {
          if pendingRefreshIds.isEmpty {
            snapshot.isRefreshing = false
          }
          if exitDict["_tag"] as? String == "Failure" {
            snapshot.lastRefreshError = "Refresh failed"
          } else {
            snapshot.lastRefreshError = nil
          }
          emit()
        } else if let reqId, pendingPeerNamesIds.remove(reqId) != nil {
          if let peers = ProtocolParser.parsePeerLinksNames(exitDict: exitDict) {
            await handleDiscoveredPeers(peers, on: conn)
          }
        } else if let reqId, let peerEnvId = pendingPeerPairRequests.removeValue(forKey: reqId) {
          let outcome = ProtocolParser.parsePeerPairClientOutcome(exitDict: exitDict)
          await handlePeerPairOutcome(outcome, requestedEnvId: peerEnvId)
        }

      default:
        break
      }
    }

    if !Task.isCancelled && !stopped {
      throw FeedLoopError.retryable("Connection closed by server.")
    }
  }

  private func handleStreamEvent(_ dict: [String: Any], on conn: WebSocketConnection) {
    let event = ProtocolParser.parseServerConfigEvent(dict)
    switch event {
    case .providersSnapshot(let providers), .providerStatuses(let providers):
      snapshot.providers = providers
      snapshot.lastMessageAt = Date()
      snapshot.state = .live
      snapshot.lastRefreshError = nil
      emit()
      triggerPendingRefreshIfNeeded(on: conn)

    case .usageLimitSourcesUpdated(let sources):
      snapshot.sources = sources
      snapshot.lastMessageAt = Date()
      snapshot.state = .live
      snapshot.lastRefreshError = nil
      emit()
      triggerPendingRefreshIfNeeded(on: conn)

    case .checkStampsUpdated(let providerStamps, let sourceStamps):
      ProtocolParser.applyCheckStamps(
        to: &snapshot,
        providerStamps: providerStamps,
        sourceStamps: sourceStamps
      )
      snapshot.lastMessageAt = Date()
      snapshot.state = .live
      snapshot.lastRefreshError = nil
      emit()
      triggerPendingRefreshIfNeeded(on: conn)

    case .ignored:
      break
    }
  }

  private func triggerPendingRefreshIfNeeded(on conn: WebSocketConnection) {
    guard pendingRefreshAfterConnect, activeConnection === conn else { return }
    pendingRefreshAfterConnect = false
    snapshot.isRefreshing = true
    emit()
    Task { [weak self] in
      await self?.sendRefreshRPC(on: conn, trackUI: true)
      await self?.sendPeerLinksNamesRPC(on: conn)
    }
  }

  // MARK: - Transitive Peer Discovery & Auto-Pairing

  private func sendPeerLinksNamesRPC(on conn: WebSocketConnection) async {
    guard activeConnection === conn else { return }
    if let reqId = try? await sendRPC(on: conn, tag: "peerLinks.names", payload: [:]) {
      pendingPeerNamesIds.insert(reqId)
    }
  }

  private func handleDiscoveredPeers(_ peers: [PeerLinkSummary], on conn: WebSocketConnection) async {
    snapshot.discoveredPeers = peers
    emit()

    guard snapshot.canAutoPairPeers, activeConnection === conn else { return }

    for peer in peers {
      if peer.environmentId == snapshot.environmentId { continue }
      if store.configuredHost(forEnvironmentId: peer.environmentId) != nil { continue }
      if inFlightPeerAutoPairs.contains(peer.environmentId) { continue }

      inFlightPeerAutoPairs.insert(peer.environmentId)
      if let reqId = try? await sendRPC(
        on: conn,
        tag: "peerLinks.pairClient",
        payload: ["environmentId": peer.environmentId]
      ) {
        pendingPeerPairRequests[reqId] = peer.environmentId
      } else {
        inFlightPeerAutoPairs.remove(peer.environmentId)
      }
    }
  }

  private func handlePeerPairOutcome(_ outcome: PeerPairClientOutcome, requestedEnvId: String) async {
    defer { inFlightPeerAutoPairs.remove(requestedEnvId) }

    switch outcome {
    case .credential(let envId, let label, let urls, let credential):
      guard let verifiedURL = await resolveReachablePeerOrigin(urls: urls, expectedEnvironmentId: envId) else {
        snapshot.peerIssues[envId] = "Could not reach \(label) over HTTPS to finish auto-pairing."
        emit()
        return
      }
      let peerHost = HostID.peer(environmentId: envId)
      // Auto-paired peer sessions are strictly read-only (`orchestration:read`).
      let bootstrap = BootstrapCredential(
        credential: credential,
        environmentId: envId,
        url: verifiedURL,
        label: label,
        allowPeerAutoPair: false
      )
      do {
        try store.saveBootstrap(bootstrap, for: peerHost)
        snapshot.peerIssues.removeValue(forKey: envId)
        emit()
        onPeerPaired(peerHost)
      } catch {
        snapshot.peerIssues[envId] = "Failed to save session for \(label): \(error.localizedDescription)"
        emit()
      }

    case .unsupported(let envId, _, let reason):
      let targetId = envId.isEmpty ? requestedEnvId : envId
      let explanation: String
      switch reason {
      case "link_access":
        explanation = "Peer link needs full-access to auto-pair; pair it manually instead."
      case "version":
        explanation = "Remote server version does not support auto-pairing; pair it manually."
      case "refused":
        explanation = "Remote server refused auto-pairing (link may have been revoked there — re-link in T3 Code)."
      case "unreachable":
        explanation = "Linked machine is currently unreachable."
      default:
        explanation = "Auto-pairing unsupported (\(reason))."
      }
      snapshot.peerIssues[targetId] = explanation
      emit()

    case .failure(let msg):
      snapshot.peerIssues[requestedEnvId] = msg
      emit()
    }
  }

  private func resolveReachablePeerOrigin(urls: [String], expectedEnvironmentId: String) async -> URL? {
    for raw in urls {
      guard let parsed = URL(string: raw) else { continue }
      let candidate: URL
      if let validRemote = try? RuntimeDiscovery.validateRemoteOrigin(parsed) {
        candidate = validRemote
      } else if RuntimeDiscovery.isValidLoopbackOrigin(parsed) {
        candidate = parsed
      } else {
        continue
      }

      let endpoint = candidate.appendingPathComponent(".well-known/t3/environment")
      var req = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
      req.httpMethod = "GET"
      guard let (data, response) = try? await httpClient.data(for: req),
        (response as? HTTPURLResponse)?.statusCode == 200,
        response.url == endpoint,
        let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        dict["environmentId"] as? String == expectedEnvironmentId
      else {
        continue
      }
      return candidate
    }
    return nil
  }

  // MARK: - Timers & Watchdog

  /// Monitors both wall-clock token expiry and application-level WebSocket heartbeats
  /// without calling `URLSessionWebSocketTask.sendPing` (which can deadlock or SIGSEGV in CFNetwork).
  private func runLivenessWatchdog(for conn: WebSocketConnection, expiresAt: Date) async {
    while !Task.isCancelled && !stopped {
      do {
        try await Task.sleep(for: .seconds(livenessCheckIntervalSeconds))
      } catch {
        return
      }
      guard activeConnection === conn else { return }

      switch FeedLivenessPolicy.evaluate(
        now: Date(),
        lastWireActivityAt: lastWireActivityAt,
        tokenExpiresAt: expiresAt,
        renewalLeadSeconds: renewalLeadSeconds
      ) {
      case .healthy:
        continue

      case .sendPing:
        try? await sendJSON(["_tag": "Ping"], on: conn)

      case .disconnectStale:
        conn.close(with: FeedLoopError.retryable("Connection timed out (no server heartbeat)."))
        return

      case .renewToken:
        forceRenew = true
        immediateReconnect = true
        conn.close(with: FeedLoopError.retryable("Renewing session token."))
        return
      }
    }
  }

  private func runPeriodicRefresh(for conn: WebSocketConnection) async {
    while !Task.isCancelled && !stopped {
      do {
        try await Task.sleep(for: .seconds(backgroundRefreshIntervalSeconds))
      } catch {
        return
      }
      guard activeConnection === conn, snapshot.state.isLive else { return }
      await sendRefreshRPC(on: conn, trackUI: false)
      await sendPeerLinksNamesRPC(on: conn)
    }
  }

  private func sendRefreshRPC(on conn: WebSocketConnection, trackUI: Bool = true) async {
    guard activeConnection === conn else {
      if trackUI {
        snapshot.isRefreshing = false
        emit()
      }
      return
    }
    do {
      let reqId = try await sendRPC(
        on: conn,
        tag: "server.refreshProviders",
        payload: ["limitsOnly": true, "fresh": true]
      )
      if trackUI {
        pendingRefreshIds.insert(reqId)
        let timeout = refreshTimeoutSeconds
        Task { [weak self] in
          try? await Task.sleep(for: .seconds(timeout))
          await self?.expireRefreshRequest(reqId, on: conn)
        }
      }
    } catch {
      if trackUI {
        snapshot.isRefreshing = false
        snapshot.lastRefreshError = "Refresh failed — reconnecting…"
        pendingRefreshAfterConnect = true
        immediateReconnect = true
        emit()
      }
      conn.close(with: error)
    }
  }

  private func expireRefreshRequest(_ reqId: String, on conn: WebSocketConnection) {
    guard pendingRefreshIds.remove(reqId) != nil, pendingRefreshIds.isEmpty else { return }
    snapshot.isRefreshing = false
    if activeConnection === conn {
      snapshot.lastRefreshError = "Refresh timed out — reconnecting…"
      immediateReconnect = true
      emit()
      conn.close(with: FeedLoopError.retryable("Refresh timed out."))
    } else {
      emit()
    }
  }

  // MARK: - HTTP & Auth Primitives

  private func verifyOrigin(for session: Session) async throws -> (URL, String?) {
    let base: URL
    if host.isRemote {
      base = try RuntimeDiscovery.validateRemoteOrigin(session.url)
    } else {
      base = try RuntimeDiscovery.discoverLocalOrigin(stateDirectory: stateDirectory)
    }

    let endpoint = base.appendingPathComponent(".well-known/t3/environment")
    var req = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
    req.httpMethod = "GET"

    let (data, response) = try await httpClient.data(for: req)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard status == 200 else {
      throw OriginDiscoveryError.unexpectedResponse(status)
    }
    guard response.url == endpoint else {
      throw OriginDiscoveryError.environmentIdMismatch(expected: session.environmentId, actual: "redirected")
    }
    let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    let actualEnvId = dict?["environmentId"] as? String
    guard actualEnvId == session.environmentId else {
      throw OriginDiscoveryError.environmentIdMismatch(expected: session.environmentId, actual: actualEnvId)
    }
    let label = (dict?["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    return (base, label?.isEmpty == true ? nil : label)
  }

  private func exchangeToken(
    _ old: Session,
    isInitialBootstrap: Bool,
    requestPeerAutoPairScope: Bool,
    at base: URL
  ) async throws -> Session {
    let endpoint = base.appendingPathComponent("oauth/token")
    let signer = DPoPSigner(session: old)
    var req = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
    req.httpMethod = "POST"
    req.setValue(try signer.proof(for: endpoint, method: "POST"), forHTTPHeaderField: "DPoP")
    req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

    let accessType = "urn:ietf:params:oauth:token-type:access_token"
    var fields: [(String, String)] = [
      ("grant_type", "urn:ietf:params:oauth:grant-type:token-exchange"),
      (
        "subject_token_type",
        isInitialBootstrap ? "urn:t3:params:oauth:token-type:environment-bootstrap" : accessType
      ),
      ("subject_token", old.token),
      ("requested_token_type", accessType),
      ("client_label", "UsageBar"),
    ]
    if isInitialBootstrap {
      let scope = requestPeerAutoPairScope ? "orchestration:read access:write" : "orchestration:read"
      fields.append(("scope", scope))
    }

    let allowed = CharacterSet(
      charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~"
    )
    let bodyString = fields.map { key, value in
      let encoded = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
      return "\(key)=\(encoded)"
    }.joined(separator: "&")
    req.httpBody = Data(bodyString.utf8)

    let requestStart = Date()
    let (data, response) = try await httpClient.data(for: req)
    let status = (response as? HTTPURLResponse)?.statusCode

    if status != 200 {
      switch ProtocolParser.classifyOAuthError(statusCode: status, body: data) {
      case .pairRequired(let msg):
        if !isInitialBootstrap {
          store.quarantineSession(for: host)
        }
        throw FeedLoopError.pairRequired(msg)
      case .retryable(let msg):
        throw FeedLoopError.retryable(msg)
      }
    }

    guard let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let token = dict["access_token"] as? String, !token.isEmpty,
      let ttl = dict["expires_in"] as? Double, ttl > 0
    else {
      throw FeedLoopError.retryable("Malformed OAuth token response.")
    }

    let grantedScopes: [String]?
    if let scopeStr = dict["scope"] as? String {
      grantedScopes = scopeStr.split(separator: " ").map(String.init)
    } else {
      grantedScopes = old.scopes
    }

    let next = Session(
      key: old.key,
      keyKind: old.effectiveKeyKind,
      token: token,
      expires: requestStart.addingTimeInterval(ttl),
      environmentId: old.environmentId,
      url: old.url,
      label: old.label,
      scopes: grantedScopes
    )
    try store.saveSession(next, for: host)
    if isInitialBootstrap {
      try? store.removeBootstrap(for: host)
    }
    return next
  }

  private func fetchWebSocketTicket(
    session: Session,
    at base: URL,
    alreadyRenewed: Bool
  ) async throws -> String {
    let endpoint = base.appendingPathComponent("api/auth/websocket-ticket/rpc")
    let signer = DPoPSigner(session: session)
    var req = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
    req.httpMethod = "POST"
    req.setValue("DPoP \(session.token)", forHTTPHeaderField: "Authorization")
    req.setValue(
      try signer.proof(for: endpoint, method: "POST", accessTokenBinding: session.token),
      forHTTPHeaderField: "DPoP"
    )

    let (data, response) = try await httpClient.data(for: req)
    let status = (response as? HTTPURLResponse)?.statusCode

    if status == 401 || status == 403 {
      switch ProtocolParser.classifyOAuthError(statusCode: status, body: data) {
      case .retryable(let msg):
        throw FeedLoopError.retryable(msg)
      case .pairRequired(let msg):
        if alreadyRenewed {
          store.quarantineSession(for: host)
          throw FeedLoopError.pairRequired(msg)
        }
        forceRenew = true
        throw FeedLoopError.retryable("Access token expired; renewing.")
      }
    }

    guard status == 200 else {
      throw FeedLoopError.retryable("WebSocket ticket failed (HTTP \(status ?? 0)).")
    }
    guard let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let ticket = dict["ticket"] as? String, !ticket.isEmpty
    else {
      throw FeedLoopError.retryable("Missing ticket in response.")
    }
    return ticket
  }

  private func buildWebSocketURL(baseURL: URL, ticket: String, session: Session) throws -> URL {
    let wsHTTPURL = baseURL.appendingPathComponent("ws")
    guard var components = URLComponents(url: wsHTTPURL, resolvingAgainstBaseURL: false) else {
      throw FeedLoopError.retryable("Invalid WebSocket URL.")
    }
    components.scheme = baseURL.scheme?.lowercased() == "https" ? "wss" : "ws"
    let signer = DPoPSigner(session: session)
    let proof = try signer.proof(for: wsHTTPURL, method: "GET", accessTokenBinding: ticket)
    components.queryItems = [
      URLQueryItem(name: "orchestrationProtocol", value: "2"),
      URLQueryItem(name: "wsTicket", value: ticket),
      URLQueryItem(name: "dpop", value: proof),
    ]
    guard let url = components.url else {
      throw FeedLoopError.retryable("Could not build WebSocket URL.")
    }
    return url
  }

  @discardableResult
  private func sendRPC(
    on conn: WebSocketConnection,
    tag: String,
    payload: [String: Any]
  ) async throws -> String {
    let id = String(sequence)
    sequence += 1
    try await sendJSON(
      [
        "_tag": "Request",
        "id": id,
        "tag": tag,
        "payload": payload,
        "headers": [],
      ],
      on: conn
    )
    return id
  }

  private func sendJSON(_ object: [String: Any], on conn: WebSocketConnection) async throws {
    let data = try JSONSerialization.data(withJSONObject: object)
    try await conn.sendText(String(decoding: data, as: UTF8.self))
  }

  private func emit() {
    onUpdate(snapshot)
  }
}

private enum FeedLoopError: Error {
  case pairRequired(String)
  case identityMismatch(String)
  case retryable(String)
}
