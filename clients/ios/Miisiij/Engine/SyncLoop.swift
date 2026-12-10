import Foundation
import Network

/// The host's loop from docs/ENGINE_API.md: one WebSocket with `Authorization: Bearer`, every text
/// frame passed to `sync.push`, reconnect with backoff (1, 2, 4 ... 30 seconds) and `sync.run`
/// after a reconnect, `sync.tick` every 5 seconds while the app is in the foreground (or a call is
/// running), and once whenever the network comes back or the app returns to the foreground.
@MainActor
final class SyncLoop {
    enum State: Equatable, Sendable {
        case stopped
        case connecting
        case online
        /// Waiting `seconds` before the next attempt.
        case waiting(seconds: Int)
        /// iOS reports no network at all.
        case noNetwork
    }

    private(set) var state: State = .stopped {
        didSet { if state != oldValue { onStateChange?(state) } }
    }
    var onStateChange: ((State) -> Void)?
    /// Called when the engine says the account is gone (`unauthorized`).
    var onUnauthorized: (() -> Void)?

    private let host: EngineHost
    private let session: URLSession
    private let socketDelegate = SocketDelegate()
    private var task: URLSessionWebSocketTask?
    private var connectionGeneration = 0
    private var hasConnectedBefore = false
    private var backoffSeconds = 1
    private var reconnectTask: Task<Void, Never>?
    private var tickTimer: Timer?
    private var tickInFlight = false
    private let pathMonitor = NWPathMonitor()
    private var pathSatisfied = true
    private var running = false
    private var isForeground = true
    private var keepAliveReasons: Set<String> = []
    /// Test hook: when false the socket is closed and not reopened.
    private(set) var transportEnabled = true

    /// Seconds between reconnect attempts, doubling to a 30-second cap. Pure, so it is unit-tested.
    nonisolated static func nextBackoff(after seconds: Int) -> Int { min(30, max(1, seconds * 2)) }

    init(host: EngineHost) {
        self.host = host
        let configuration = URLSessionConfiguration.default
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 30
        session = URLSession(configuration: configuration, delegate: socketDelegate, delegateQueue: nil)
        socketDelegate.onOpen = { [weak self] generation in
            Task { @MainActor in self?.socketOpened(generation: generation) }
        }
        socketDelegate.onClose = { [weak self] generation, reason in
            Task { @MainActor in self?.socketFailed(generation: generation, reason: reason) }
        }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            Task { @MainActor in self?.pathChanged(satisfied: satisfied) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "com.themildlyusefulcompany.miisiij.path"))
    }

    deinit {
        pathMonitor.cancel()
    }

    // MARK: Control

    func start() {
        guard !running else { return }
        running = true
        connect()
        updateTickTimer()
        tickNow()
    }

    func stop() {
        running = false
        reconnectTask?.cancel()
        reconnectTask = nil
        closeSocket()
        tickTimer?.invalidate()
        tickTimer = nil
        state = .stopped
    }

    /// The scene became active (`true`) or went to the background (`false`).
    func setForeground(_ foreground: Bool) {
        guard foreground != isForeground else { return }
        isForeground = foreground
        updateTickTimer()
        if foreground, running {
            tickNow()
            if task == nil || state != .online { reconnectNow() }
        }
    }

    /// Keeps the 5-second tick running while the app is in the background, for example during a
    /// call, when key rotations and hang-ups must still arrive.
    func setKeepAlive(_ on: Bool, reason: String) {
        if on { keepAliveReasons.insert(reason) } else { keepAliveReasons.remove(reason) }
        updateTickTimer()
    }

    /// Test hook. Closes the socket and keeps it closed until enabled again.
    func setTransportEnabled(_ enabled: Bool) {
        transportEnabled = enabled
        if enabled { reconnectNow() } else { closeSocket(); state = .waiting(seconds: backoffSeconds) }
    }

    /// A push or another wake-up: connect now and catch up.
    func wake() {
        guard running else { return }
        if task == nil || state != .online { reconnectNow() }
        Task { [host] in _ = try? await host.call("sync.run", as: SyncRun.self) }
    }

    // MARK: Socket

    private func connect() {
        guard running, transportEnabled else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        closeSocket()
        connectionGeneration += 1
        let generation = connectionGeneration
        state = pathSatisfied ? .connecting : .noNetwork
        Task { [host] in
            do {
                let ws = try await host.call("sync.ws", as: SyncWS.self)
                self.openSocket(ws, generation: generation)
            } catch let error as EngineError where error.code == "unauthorized" || error.code == "state" {
                // No account, or the device was revoked; the signed_out event does the rest.
                if error.code == "unauthorized" { self.onUnauthorized?() }
                self.stop()
            } catch {
                self.scheduleReconnect(generation: generation)
            }
        }
    }

    private func openSocket(_ ws: SyncWS, generation: Int) {
        guard running, transportEnabled, generation == connectionGeneration, let url = URL(string: ws.url) else { return }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(ws.token)", forHTTPHeaderField: "Authorization")
        let task = session.webSocketTask(with: request)
        task.taskDescription = String(generation)
        self.task = task
        task.resume()
        receive(on: task, generation: generation)
    }

    private func receive(on task: URLSessionWebSocketTask, generation: Int) {
        task.receive { [weak self] result in
            Task { @MainActor in
                guard let self, generation == self.connectionGeneration else { return }
                switch result {
                case .success(let message):
                    if case .string(let text) = message {
                        self.deliver(frame: text)
                    } else if case .data(let data) = message, let text = String(data: data, encoding: .utf8) {
                        self.deliver(frame: text)
                    }
                    self.receive(on: task, generation: generation)
                case .failure(let error):
                    self.socketFailed(generation: generation, reason: error.localizedDescription)
                }
            }
        }
    }

    private func deliver(frame: String) {
        if state != .online { socketOpened(generation: connectionGeneration) }
        Task { [host] in
            do {
                try await host.run("sync.push", ["frame": frame])
            } catch let error as EngineError where error.code == "unauthorized" {
                self.onUnauthorized?()
            } catch {
                // A frame the engine could not use is dropped; the next sync.run catches up.
            }
        }
    }

    private func socketOpened(generation: Int) {
        guard generation == connectionGeneration, state != .online else { return }
        state = .online
        backoffSeconds = 1
        // The server's hello frame makes the engine catch up on the next flush.
        host.scheduleFlush()
        hasConnectedBefore = true
    }

    private func socketFailed(generation: Int, reason: String) {
        guard generation == connectionGeneration else { return }
        closeSocket()
        scheduleReconnect(generation: generation)
    }

    private func scheduleReconnect(generation: Int) {
        guard running, generation == connectionGeneration else { return }
        guard transportEnabled else { state = .waiting(seconds: backoffSeconds); return }
        let delay = backoffSeconds
        backoffSeconds = Self.nextBackoff(after: backoffSeconds)
        state = pathSatisfied ? .waiting(seconds: delay) : .noNetwork
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.connect()
        }
    }

    private func reconnectNow() {
        guard running, transportEnabled else { return }
        backoffSeconds = 1
        connect()
    }

    private func closeSocket() {
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
    }

    // MARK: Network path

    private func pathChanged(satisfied: Bool) {
        let cameBack = satisfied && !pathSatisfied
        pathSatisfied = satisfied
        guard running else { return }
        if !satisfied {
            if state != .online { state = .noNetwork }
        } else if cameBack {
            tickNow()
            reconnectNow()
        }
    }

    // MARK: Tick

    private func updateTickTimer() {
        let shouldTick = running && (isForeground || !keepAliveReasons.isEmpty)
        if shouldTick, tickTimer == nil {
            let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tickNow() }
            }
            RunLoop.main.add(timer, forMode: .common)
            tickTimer = timer
        } else if !shouldTick {
            tickTimer?.invalidate()
            tickTimer = nil
        }
    }

    func tickNow() {
        guard running, !tickInFlight else { return }
        tickInFlight = true
        Task { [host] in
            _ = try? await host.run("sync.tick")
            self.tickInFlight = false
        }
    }
}

/// Bridges URLSession's WebSocket delegate callbacks (on URLSession's own queue) to the loop.
private final class SocketDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    var onOpen: (@Sendable (Int) -> Void)?
    var onClose: (@Sendable (Int, String) -> Void)?

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        onOpen?(Int(webSocketTask.taskDescription ?? "") ?? -1)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        onClose?(Int(webSocketTask.taskDescription ?? "") ?? -1, "closed with code \(closeCode.rawValue)")
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        onClose?(Int(task.taskDescription ?? "") ?? -1, error?.localizedDescription ?? "closed")
    }
}
