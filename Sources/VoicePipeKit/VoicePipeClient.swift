import Foundation
import ReadBackCore

public protocol VoicePipeSocket: Sendable {
    func resume() async
    func send(_ message: URLSessionWebSocketTask.Message) async throws
    func receive() async throws -> URLSessionWebSocketTask.Message
    func close() async
}

private final class URLSessionVoicePipeSocket: VoicePipeSocket, @unchecked Sendable {
    private let task: URLSessionWebSocketTask

    init(endpoint: URL, session: URLSession) {
        task = session.webSocketTask(with: endpoint)
    }

    func resume() async {
        task.resume()
    }

    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        try await task.send(message)
    }

    func receive() async throws -> URLSessionWebSocketTask.Message {
        try await task.receive()
    }

    func close() async {
        task.cancel(with: .normalClosure, reason: nil)
    }
}

public struct VoicePipeArguments: Equatable, Sendable {
    public let endpoint: URL

    public init(endpoint: URL) {
        self.endpoint = endpoint
    }

    public static func parse(_ arguments: [String]) throws -> VoicePipeArguments {
        if let index = arguments.firstIndex(of: "--url"), arguments.indices.contains(index + 1),
           let url = URL(string: arguments[index + 1]) {
            return VoicePipeArguments(endpoint: url)
        }
        return VoicePipeArguments(
            endpoint: URL(string: "ws://127.0.0.1:51280/v1/readback/stream")!
        )
    }
}

public enum VoicePipeError: LocalizedError, Equatable, Sendable {
    case invalidServerMessage
    case server(String)
    case disconnected
    /// A newer reading, from any app or agent, replaced this one.
    case interrupted
    /// A stop request ended the reading before it finished.
    case stopped

    public var errorDescription: String? {
        switch self {
        case .invalidServerMessage: "ReadBack sent a message this client does not understand."
        case .server(let message): "ReadBack reported an error: \(message)"
        case .disconnected: "The connection to ReadBack closed unexpectedly."
        case .interrupted: "A newer reading replaced this one."
        case .stopped: "A stop request ended the reading."
        }
    }
}

public actor VoicePipeClient {
    private let socket: any VoicePipeSocket
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let idleDelay: Duration
    private var idleCommit: Task<Void, Never>?
    private var idleDeadline: ContinuousClock.Instant?
    private var receiver: Task<Void, Error>?
    private var readyWaiters: [CheckedContinuation<Void, Never>] = []
    private var finishedWaiters: [CheckedContinuation<Void, Never>] = []
    private var pausedWaiters: [CheckedContinuation<Void, Never>] = []
    private var resumedWaiters: [CheckedContinuation<Void, Never>] = []
    private var isReady = false
    private var isFinished = false
    private var isPaused = false
    private var receiverTerminated = false
    private var serverError: String?
    private var endReason: ReadBackServerEvent.EndReason?
    /// The server's ID for this reading. It is `nil` until `connect()` returns.
    public private(set) var sessionID: String?

    public init(
        endpoint: URL,
        session: URLSession = .shared,
        idleDelay: Duration = .milliseconds(300)
    ) {
        self.socket = URLSessionVoicePipeSocket(endpoint: endpoint, session: session)
        self.idleDelay = idleDelay
    }

    public init(
        socket: any VoicePipeSocket,
        idleDelay: Duration = .milliseconds(300)
    ) {
        self.socket = socket
        self.idleDelay = idleDelay
    }

    public func connect() async throws {
        await socket.resume()
        receiver = Task { [weak self] in
            try await self?.receiveEvents()
        }
        if !isReady {
            await withCheckedContinuation { readyWaiters.append($0) }
        }
        try requireLiveReceiver(unlessFinished: false)
    }

    public func append(_ text: String) async throws {
        guard !text.isEmpty else { return }
        try requireUnfinished()
        try await send(.textAppend(text))
        idleDeadline = ContinuousClock.now.advanced(by: idleDelay)
        guard idleCommit == nil else { return }
        idleCommit = Task { [weak self] in
            await self?.commitWhenIdle()
        }
    }

    private func commitWhenIdle() async {
        let clock = ContinuousClock()
        while let deadline = idleDeadline, !Task.isCancelled {
            if clock.now >= deadline {
                idleDeadline = nil
                idleCommit = nil
                try? await send(.inputCommit)
                return
            }
            // A later append can extend the deadline while this task sleeps.
            do {
                try await clock.sleep(until: deadline)
            } catch {
                return
            }
        }
    }

    private func clearIdleCommit() {
        idleDeadline = nil
        idleCommit?.cancel()
        idleCommit = nil
    }

    public func finish() async throws {
        clearIdleCommit()
        try await send(.inputDone)
        try requireLiveReceiver(unlessFinished: true)
        if !isFinished {
            await withCheckedContinuation { finishedWaiters.append($0) }
        }
        if let serverError {
            throw VoicePipeError.server(serverError)
        }
        await socket.close()
        _ = try? await receiver?.value
        try requireCompleted()
    }

    public func cancel() async {
        clearIdleCommit()
        if !isFinished {
            do {
                try await send(.playbackCancel)
                if !isFinished, !receiverTerminated {
                    await withCheckedContinuation { finishedWaiters.append($0) }
                }
            } catch {
                serverError = String(describing: error)
            }
        }
        await socket.close()
        _ = try? await receiver?.value
    }

    public func pause() async throws {
        guard !isFinished else { throw VoicePipeError.disconnected }
        try await send(.playbackPause)
        try requireLiveReceiver(unlessFinished: false)
        if !isPaused {
            await withCheckedContinuation { pausedWaiters.append($0) }
        }
        if let serverError { throw VoicePipeError.server(serverError) }
        guard isPaused else { throw VoicePipeError.disconnected }
    }

    public func resume() async throws {
        guard !isFinished else { throw VoicePipeError.disconnected }
        try await send(.playbackResume)
        try requireLiveReceiver(unlessFinished: false)
        if isPaused {
            await withCheckedContinuation { resumedWaiters.append($0) }
        }
        if let serverError { throw VoicePipeError.server(serverError) }
        guard !isPaused else { throw VoicePipeError.disconnected }
    }

    private func send(_ event: ReadBackClientEvent) async throws {
        let data = try encoder.encode(event)
        guard let text = String(data: data, encoding: .utf8) else {
            throw VoicePipeError.invalidServerMessage
        }
        try await socket.send(.string(text))
    }

    private func receiveEvents() async throws {
        do {
            while true {
                let message = try await socket.receive()
                guard case .string(let text) = message else { continue }
                let event = try decoder.decode(ReadBackServerEvent.self, from: Data(text.utf8))
                switch event.type {
                case .sessionReady:
                    sessionID = event.sessionID
                    isReady = true
                    resume(&readyWaiters)
                case .sessionFinished:
                    isFinished = true
                    endReason = event.reason
                    receiverTerminated = true
                    resume(&readyWaiters)
                    resume(&finishedWaiters)
                    resume(&pausedWaiters)
                    resume(&resumedWaiters)
                    return
                case .playbackPaused:
                    isPaused = true
                    resume(&pausedWaiters)
                case .playbackResumed:
                    isPaused = false
                    resume(&resumedWaiters)
                case .error:
                    serverError = event.message ?? "Read-back service error"
                default:
                    continue
                }
            }
        } catch {
            serverError = String(describing: error)
            receiverTerminated = true
            resume(&readyWaiters)
            resume(&finishedWaiters)
            resume(&pausedWaiters)
            resume(&resumedWaiters)
            throw error
        }
    }

    private func requireUnfinished() throws {
        guard isFinished else { return }
        try requireCompleted()
        throw VoicePipeError.disconnected
    }

    private func requireCompleted() throws {
        switch endReason {
        case .interrupted: throw VoicePipeError.interrupted
        case .stopped: throw VoicePipeError.stopped
        case .completed, .failed, nil: return
        }
    }

    private func requireLiveReceiver(unlessFinished: Bool) throws {
        if let serverError {
            throw VoicePipeError.server(serverError)
        }
        if receiverTerminated, !(unlessFinished && isFinished) {
            throw VoicePipeError.disconnected
        }
    }

    private func resume(_ waiters: inout [CheckedContinuation<Void, Never>]) {
        let pending = waiters
        waiters.removeAll(keepingCapacity: true)
        pending.forEach { $0.resume() }
    }
}
