import Foundation

public actor FeedClient {
  public let host: HostKind
  private let store: SessionStore
  private let stateDirectory: URL
  private let httpClient: URLSession
  private let onUpdate: @Sendable (FeedSnapshot) -> Void

  private var snapshot: FeedSnapshot
  private var activeSocket: URLSessionWebSocketTask?
  private var backoffSleepTask: Task<Bool, Never>?
  private var runTask: Task<Void, Never>?

  private var sequence = 1
  private var pendingRefreshIds = Set<String>()
  private var forceRenew = false
  private var stopped = false

  private let renewalLeadSeconds: TimeInterval = 300
  private let pingIntervalSeconds: TimeInterval = 45
  private let pingTimeoutSeconds: TimeInterval = 15
  private let backgroundRefreshIntervalSeconds: TimeInterval = 300
  private let pairPollIntervalSeconds: TimeInterval = 5

  public init(
    host: HostKind,
    store: SessionStore = SessionStore(),
    stateDirectory: URL = RuntimeDiscovery.defaultStateDirectory(),
    onUpdate: @escaping @Sendable (FeedSnapshot) -> Void
  ) {
    self.host = host
    self.store = store
    self.stateDirectory = stateDirectory
    self.onUpdate = onUpdate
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
    backoffSleepTask?.cancel()
    activeSocket?.cancel(with: .goingAway, reason: nil)
    activeSocket = nil
    runTask?.cancel()
    runTask = nil
  }

  public func wake() {
    backoffSleepTask?.cancel()
    if let ws = activeSocket {
      ws.cancel(with: .goingAway, reason: nil)
    }
  }

  public func refresh() {
    guard let ws = activeSocket, snapshot.state.isLive else {
      snapshot.lastRefreshError = nil
      emit()
      wake()
      return
    }
    snapshot.isRefreshing = true
    snapshot.lastRefreshError = nil
    emit()
    Task { [weak self] in
      await self?.sendRefreshRPC(on: ws)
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
      snapshot.isRefreshing = false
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
          pendingRefreshIds.removeAll()
          emit()
          closeActiveSocket()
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
        pendingRefreshIds.removeAll()
        emit()
        closeActiveSocket()
        await waitUntilPairOrWake()
        retryDelay = 2
        continue
      } catch is CancellationError {
        if stopped || Task.isCancelled { break }
        snapshot.state = .offline("Reconnecting…")
      } catch {
        snapshot.state = .offline(error.localizedDescription)
      }

      closeActiveSocket()
      snapshot.isRefreshing = false
      pendingRefreshIds.removeAll()
      emit()

      if stopped || Task.isCancelled { break }
      if forceRenew && !wasForced {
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

  private func closeActiveSocket() {
    activeSocket?.cancel(with: .goingAway, reason: nil)
    activeSocket = nil
  }

  // MARK: - Connection, Auth & Stream

  private func connectAndStream() async throws {
    let loaded = try store.loadCredential(for: host)
    var session: Session
    let isBootstrap: Bool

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

    case .session(let existing):
      session = existing
      isBootstrap = false
    }

    if let customLabel = session.label, !customLabel.isEmpty {
      snapshot.label = customLabel
    } else {
      snapshot.label = host.displayName
    }

    let (baseURL, envLabel) = try await verifyOrigin(for: session)
    if session.label == nil, let envLabel, !envLabel.isEmpty {
      snapshot.label = envLabel
    }

    let needsExchange = isBootstrap || forceRenew || session.expires.timeIntervalSinceNow <= renewalLeadSeconds
    if needsExchange {
      session = try await exchangeToken(session, isInitialBootstrap: isBootstrap, at: baseURL)
      forceRenew = false
    }

    let ticket = try await fetchWebSocketTicket(session: session, at: baseURL, alreadyRenewed: needsExchange)
    let wsURL = try buildWebSocketURL(baseURL: baseURL, ticket: ticket, session: session)

    let ws = httpClient.webSocketTask(with: wsURL)
    activeSocket = ws
    ws.resume()

    let renewalSeconds = max(1, session.expires.timeIntervalSinceNow - renewalLeadSeconds)
    let renewalTask = Task { [weak self] in
      do {
        try await Task.sleep(for: .seconds(renewalSeconds))
      } catch {
        return
      }
      await self?.triggerScheduledRenewal(for: ws)
    }

    let pingTask = Task { [weak self] in
      await self?.runPingWatchdog(for: ws)
    }

    let periodicRefreshTask = Task { [weak self] in
      await self?.runPeriodicRefresh(for: ws)
    }

    defer {
      renewalTask.cancel()
      pingTask.cancel()
      periodicRefreshTask.cancel()
    }

    sequence = 1
    pendingRefreshIds.removeAll()
    try await sendRPC(
      on: ws,
      tag: "subscribeServerConfig",
      payload: [
        "usageLimitSources": true,
        "omitKeybindings": true,
        "workspaceSnapshotsOnDemand": true,
        "providerCatalogsOnDemand": true,
        "checkStampDeltas": true,
      ]
    )

    while !Task.isCancelled && !stopped {
      let message = try await ws.receive()
      let data: Data
      switch message {
      case .string(let text):
        data = Data(text.utf8)
      case .data(let raw):
        data = raw
      @unknown default:
        continue
      }

      guard let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        continue
      }

      switch dict["_tag"] as? String {
      case "Ping":
        try await sendJSON(["_tag": "Pong"], on: ws)

      case "Chunk":
        if let values = dict["values"] as? [[String: Any]] {
          for item in values {
            handleStreamEvent(item)
          }
        }

      case "Exit":
        let reqId = dict["requestId"] as? String
        if reqId == "1" {
          throw FeedLoopError.retryable("Config stream closed by server.")
        }
        if let reqId, pendingRefreshIds.remove(reqId) != nil {
          if pendingRefreshIds.isEmpty {
            snapshot.isRefreshing = false
          }
          if (dict["exit"] as? [String: Any])?["_tag"] as? String == "Failure" {
            snapshot.lastRefreshError = "Refresh failed"
          } else {
            snapshot.lastRefreshError = nil
          }
          emit()
        }

      default:
        break
      }
    }
  }

  private func handleStreamEvent(_ dict: [String: Any]) {
    let event = ProtocolParser.parseServerConfigEvent(dict)
    switch event {
    case .providersSnapshot(let providers), .providerStatuses(let providers):
      snapshot.providers = providers
      snapshot.lastMessageAt = Date()
      snapshot.state = .live
      emit()

    case .usageLimitSourcesUpdated(let sources):
      snapshot.sources = sources
      snapshot.lastMessageAt = Date()
      snapshot.state = .live
      emit()

    case .checkStampsUpdated(let providerStamps, let sourceStamps):
      ProtocolParser.applyCheckStamps(
        providers: &snapshot.providers,
        sources: &snapshot.sources,
        providerStamps: providerStamps,
        sourceStamps: sourceStamps
      )
      snapshot.lastMessageAt = Date()
      snapshot.state = .live
      emit()

    case .ignored:
      break
    }
  }

  private func triggerScheduledRenewal(for ws: URLSessionWebSocketTask) {
    guard activeSocket === ws else { return }
    forceRenew = true
    ws.cancel(with: .goingAway, reason: nil)
  }

  private func runPingWatchdog(for ws: URLSessionWebSocketTask) async {
    while !Task.isCancelled && !stopped {
      do {
        try await Task.sleep(for: .seconds(pingIntervalSeconds))
      } catch {
        return
      }
      guard activeSocket === ws else { return }
      let alive = await sendPingWithTimeout(ws: ws, timeout: pingTimeoutSeconds)
      if !alive {
        if activeSocket === ws {
          ws.cancel(with: .goingAway, reason: nil)
        }
        return
      }
    }
  }

  private func sendPingWithTimeout(ws: URLSessionWebSocketTask, timeout: TimeInterval) async -> Bool {
    await withTaskGroup(of: Bool.self) { group in
      group.addTask {
        await withCheckedContinuation { continuation in
          ws.sendPing { error in
            continuation.resume(returning: error == nil)
          }
        }
      }
      group.addTask {
        try? await Task.sleep(for: .seconds(timeout))
        return false
      }
      let result = await group.next() ?? false
      group.cancelAll()
      return result
    }
  }

  private func runPeriodicRefresh(for ws: URLSessionWebSocketTask) async {
    while !Task.isCancelled && !stopped {
      do {
        try await Task.sleep(for: .seconds(backgroundRefreshIntervalSeconds))
      } catch {
        return
      }
      guard activeSocket === ws, snapshot.state.isLive else { return }
      await sendRefreshRPC(on: ws, trackUI: false)
    }
  }

  private func sendRefreshRPC(on ws: URLSessionWebSocketTask, trackUI: Bool = true) async {
    guard activeSocket === ws else {
      if trackUI {
        snapshot.isRefreshing = false
        emit()
      }
      return
    }
    do {
      let reqId = try await sendRPC(
        on: ws,
        tag: "server.refreshProviders",
        payload: ["limitsOnly": true, "fresh": true]
      )
      if trackUI {
        pendingRefreshIds.insert(reqId)
        Task { [weak self] in
          try? await Task.sleep(for: .seconds(15))
          await self?.expireRefreshRequest(reqId)
        }
      }
    } catch {
      if trackUI {
        snapshot.isRefreshing = false
        snapshot.lastRefreshError = "Refresh failed"
        emit()
      }
      ws.cancel(with: .goingAway, reason: nil)
    }
  }

  private func expireRefreshRequest(_ reqId: String) {
    if pendingRefreshIds.remove(reqId) != nil, pendingRefreshIds.isEmpty {
      snapshot.isRefreshing = false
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
      fields.append(("scope", "orchestration:read"))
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

    let next = Session(
      key: old.key,
      keyKind: old.effectiveKeyKind,
      token: token,
      expires: requestStart.addingTimeInterval(ttl),
      environmentId: old.environmentId,
      url: old.url,
      label: old.label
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
    on ws: URLSessionWebSocketTask,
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
      on: ws
    )
    return id
  }

  private func sendJSON(_ object: [String: Any], on ws: URLSessionWebSocketTask) async throws {
    let data = try JSONSerialization.data(withJSONObject: object)
    try await ws.send(.string(String(decoding: data, as: UTF8.self)))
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
