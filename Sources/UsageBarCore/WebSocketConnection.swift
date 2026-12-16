import Foundation

public enum WebSocketSessionConfig {
  /// Handshake/connect timeout for establishing a WebSocket upgrade.
  public static let requestTimeoutSeconds: TimeInterval = 60
  /// Long-lived resource timeout (7 days, matching Apple's default).
  /// Never use a short `timeoutIntervalForResource` (e.g. 30s) on a WebSocket session:
  /// CFNetwork enforces it after the HTTP 101 upgrade and terminates active streams with -1001.
  public static let resourceTimeoutSeconds: TimeInterval = 7 * 24 * 60 * 60
  /// Generous max WebSocket frame size (32 MiB) so large snapshots never hit the 1 MiB default.
  public static let maximumMessageSize: Int = 32 * 1024 * 1024

  public static func makeConfiguration() -> URLSessionConfiguration {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = requestTimeoutSeconds
    config.timeoutIntervalForResource = resourceTimeoutSeconds
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    return config
  }
}

public enum FeedLivenessAction: Equatable, Sendable {
  case healthy
  case sendPing
  case disconnectStale
  case renewToken
}

public enum FeedLivenessPolicy {
  public static let defaultRenewalLeadSeconds: TimeInterval = 300
  public static let defaultProbeSilenceSeconds: TimeInterval = 35
  public static let defaultDisconnectSilenceSeconds: TimeInterval = 75

  public static func evaluate(
    now: Date,
    lastWireActivityAt: Date,
    tokenExpiresAt: Date,
    renewalLeadSeconds: TimeInterval = defaultRenewalLeadSeconds,
    probeSilenceSeconds: TimeInterval = defaultProbeSilenceSeconds,
    disconnectSilenceSeconds: TimeInterval = defaultDisconnectSilenceSeconds
  ) -> FeedLivenessAction {
    if tokenExpiresAt.timeIntervalSince(now) <= renewalLeadSeconds {
      return .renewToken
    }
    let silence = now.timeIntervalSince(lastWireActivityAt)
    if silence >= disconnectSilenceSeconds {
      return .disconnectStale
    }
    if silence >= probeSilenceSeconds {
      return .sendPing
    }
    return .healthy
  }
}

struct WebSocketClosedError: Error, LocalizedError {
  let closeCode: URLSessionWebSocketTask.CloseCode

  var errorDescription: String? {
    "WebSocket closed (code \(closeCode.rawValue))."
  }
}

/// Manages a single long-lived `URLSessionWebSocketTask` on its own ephemeral `URLSession`
/// so task completion, server close frames, send failures, or explicit teardown always
/// immediately end the `messages` stream and release the underlying TCP connection.
final class WebSocketConnection: NSObject, URLSessionWebSocketDelegate, URLSessionTaskDelegate, @unchecked Sendable {
  private let lock = NSLock()
  private var session: URLSession?
  private var task: URLSessionWebSocketTask?
  private var continuation: AsyncThrowingStream<Data, Error>.Continuation?
  private var closed = false
  private var closeError: Error?

  let messages: AsyncThrowingStream<Data, Error>

  init(url: URL, maximumMessageSize: Int = WebSocketSessionConfig.maximumMessageSize) {
    var capturedContinuation: AsyncThrowingStream<Data, Error>.Continuation!
    self.messages = AsyncThrowingStream { cont in
      capturedContinuation = cont
    }
    super.init()

    let config = WebSocketSessionConfig.makeConfiguration()
    let urlSession = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    let wsTask = urlSession.webSocketTask(with: url)
    wsTask.maximumMessageSize = maximumMessageSize

    lock.lock()
    self.session = urlSession
    self.task = wsTask
    self.continuation = capturedContinuation
    lock.unlock()

    capturedContinuation.onTermination = { [weak self] _ in
      self?.close(with: CancellationError())
    }
  }

  func start() {
    lock.lock()
    let wsTask = self.task
    let isClosed = self.closed
    lock.unlock()
    guard !isClosed, let wsTask else { return }
    wsTask.resume()
    receiveNext(on: wsTask)
  }

  func sendText(_ text: String) async throws {
    let (wsTask, isClosed, existingErr) = activeTaskSnapshot()
    guard !isClosed, let wsTask else {
      throw existingErr ?? CancellationError()
    }

    do {
      try await wsTask.send(.string(text))
    } catch {
      close(with: error)
      throw error
    }
  }

  private func activeTaskSnapshot() -> (URLSessionWebSocketTask?, Bool, Error?) {
    lock.lock()
    defer { lock.unlock() }
    return (task, closed, closeError)
  }

  func close(with error: Error? = nil) {
    lock.lock()
    if closed {
      lock.unlock()
      return
    }
    closed = true
    closeError = error
    let cont = continuation
    continuation = nil
    let wsTask = task
    task = nil
    let urlSession = session
    session = nil
    lock.unlock()

    if let error {
      cont?.finish(throwing: error)
    } else {
      cont?.finish()
    }
    wsTask?.cancel(with: .goingAway, reason: nil)
    urlSession?.invalidateAndCancel()
  }

  private func receiveNext(on wsTask: URLSessionWebSocketTask) {
    wsTask.receive { [weak self] result in
      guard let self else { return }
      switch result {
      case .success(let message):
        let data: Data?
        switch message {
        case .string(let text):
          data = Data(text.utf8)
        case .data(let raw):
          data = raw
        @unknown default:
          data = nil
        }

        self.lock.lock()
        let isClosed = self.closed
        let cont = self.continuation
        let currentTask = self.task
        self.lock.unlock()

        guard !isClosed, currentTask === wsTask else { return }
        if let data {
          cont?.yield(data)
        }
        self.receiveNext(on: wsTask)

      case .failure(let error):
        self.close(with: error)
      }
    }
  }

  // MARK: - URLSessionWebSocketDelegate & URLSessionTaskDelegate

  func urlSession(
    _ session: URLSession,
    webSocketTask: URLSessionWebSocketTask,
    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
    reason: Data?
  ) {
    close(with: WebSocketClosedError(closeCode: closeCode))
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    close(with: error ?? WebSocketClosedError(closeCode: .normalClosure))
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}
