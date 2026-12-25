import Foundation
import Hummingbird
import HummingbirdWebSocket
import NIOCore
import ReadBackCore

public struct HealthResponse: ResponseCodable, Sendable {
    public let status: String
    public let runtime: String
    public let activeModel: String?
    public let modelInstalled: Bool

    private enum CodingKeys: String, CodingKey {
        case status
        case runtime
        case activeModel = "active_model"
        case modelInstalled = "model_installed"
    }
}

public struct ActionResponse: ResponseCodable, Sendable {
    public let ok: Bool
}

public struct PublicSpeechRequest: Decodable, Sendable {
    public let input: String
    public let voice: String?
    public let responseFormat: AudioFormat?
    public let speed: Double?
    public let languageCode: String?

    private enum CodingKeys: String, CodingKey {
        case input
        case voice
        case responseFormat = "response_format"
        case speed
        case languageCode = "lang_code"
    }
}

/// Request context that keeps the connection's channel, so a handler can see when the
/// client disconnects. Hummingbird does not cancel a handler when that happens.
public struct ReadBackRequestContext: RequestContext, WebSocketRequestContext {
    public var coreContext: CoreRequestContextStorage
    public let webSocket: WebSocketHandlerReference<Self>
    public let channel: any Channel

    public init(source: ApplicationRequestContextSource) {
        coreContext = .init(source: source)
        webSocket = .init()
        channel = source.channel
    }
}

private struct ServiceErrorResponse: Encodable {
    struct Detail: Encodable {
        let code: String
        let message: String
    }

    let error: Detail
}

private struct ServiceError: Error {
    let status: HTTPResponse.Status
    let code: String
    let message: String

    static let modelSelectionNotAllowed = ServiceError(
        status: .badRequest,
        code: "model_selection_not_allowed",
        message: "ReadBack uses the model selected in the app."
    )
}

public enum ReadBackAPIError: Error, Equatable, Sendable {
    case hostNotLoopback(String)
}

private actor APISnapshotCache {
    private var latest: ModelManagerSnapshot?
    private var hasLiveStream = false
    private var observation: Task<Void, Never>?

    deinit {
        observation?.cancel()
    }

    func snapshot(from manager: any ModelManaging) async -> ModelManagerSnapshot {
        if hasLiveStream, let latest {
            return latest
        }
        startObservingIfNeeded(manager)
        let current = await manager.snapshot()
        if hasLiveStream, let latest {
            return latest
        }
        return current
    }

    private func startObservingIfNeeded(_ manager: any ModelManaging) {
        guard observation == nil else { return }
        observation = Task { [weak self] in
            let updates = await manager.updates()
            for await snapshot in updates {
                guard let self else { return }
                await self.record(snapshot)
            }
            await self?.markEnded()
        }
    }

    private func record(_ snapshot: ModelManagerSnapshot) {
        latest = snapshot
        hasLiveStream = true
    }

    private func markEnded() {
        hasLiveStream = false
    }
}

private enum StreamInput: Sendable {
    case append(String)
    case commit
}

private enum StreamInputError: Error {
    case pendingInputLimitExceeded
}

public final class ReadBackAPI: @unchecked Sendable {
    public let configuration: AppConfiguration
    private let modelManager: any ModelManaging
    private let coordinator: SpeechCoordinator
    private let reader: ReadingStarter
    private let mcp: MCPEndpoint
    private let history: HistoryRecorder?
    private let snapshots = APISnapshotCache()
    /// A random value that only this process knows. A stream skips history only with it.
    private let historySkipKey = UUID().uuidString
    private let encoder = JSONEncoder()

    public init(
        configuration: AppConfiguration,
        modelManager: any ModelManaging,
        coordinator: SpeechCoordinator,
        speechSettings: SpeechSettingsStore? = nil,
        mcpClients: MCPClientRegistry = MCPClientRegistry(),
        serverVersion: String = "dev",
        history: HistoryRecorder? = nil
    ) {
        self.configuration = configuration
        self.modelManager = modelManager
        self.coordinator = coordinator
        self.history = history
        let reader = ReadingStarter(
            coordinator: coordinator,
            modelManager: modelManager,
            speechSettings: speechSettings ?? SpeechSettingsStore(configuration: configuration),
            history: history
        )
        self.reader = reader
        mcp = MCPEndpoint(
            tools: ReadBackMCPTools(reader: reader, coordinator: coordinator),
            clients: mcpClients,
            serverVersion: serverVersion,
            origin: "http://\(configuration.publicHost):\(configuration.publicPort)"
        )
    }

    public func makeRouter() -> Router<ReadBackRequestContext> {
        let router = Router(context: ReadBackRequestContext.self)

        router.get("/health") { [self] request, _ -> Response in
            guard isOriginAllowed(request) else { return originRejectedResponse() }
            let snapshot = await snapshots.snapshot(from: modelManager)
            let runtime = Self.runtimeName(snapshot.runtimeState)
            let installed = snapshot.activeModelID.flatMap { activeID in
                snapshot.models.first { $0.id == activeID }
            }.map { Self.isInstalled($0.storageState) } ?? false
            return jsonResponse(
                HealthResponse(
                    status: runtime == "ready" ? "ok" : runtime,
                    runtime: runtime,
                    activeModel: snapshot.activeModelID?.rawValue,
                    modelInstalled: installed
                )
            )
        }

        router.post("/v1/audio/speech") { [self] request, context -> Response in
            guard isOriginAllowed(request) else { return originRejectedResponse() }
            do {
                let publicRequest = try await decodeSpeechRequest(request, context: context)
                return try await speechResponse(for: publicRequest)
            } catch ModelManagerError.modelNotReady {
                throw HTTPError(.serviceUnavailable, message: "The active model is not ready")
            } catch let error as ServiceError {
                return errorResponse(error)
            }
        }

        router.post("/play") { [self] request, context -> Response in
            guard isOriginAllowed(request) else { return originRejectedResponse() }
            let disconnect = ClientDisconnectSignal()
            let observer = try? await ClientDisconnectObserver.start(on: context.channel) {
                disconnect.clientLeft()
            }
            defer {
                if let observer { ClientDisconnectObserver.stop(observer, on: context.channel) }
            }
            if observer == nil {
                // The channel already closed, so nobody waits for this reading.
                disconnect.clientLeft()
            }
            let id: String
            do {
                let publicRequest = try await decodeSpeechRequest(request, context: context)
                id = try await reader.start(
                    ReadingRequest(
                        text: publicRequest.input,
                        voice: publicRequest.voice,
                        languageCode: publicRequest.languageCode,
                        speed: publicRequest.speed
                    ),
                    historySource: Self.agentSource(request),
                    isAbandoned: { disconnect.hasLeft }
                )
            } catch let error as ServiceError {
                return errorResponse(error)
            } catch let error as ReadingStartError {
                return errorResponse(Self.serviceError(for: error))
            }

            disconnect.onLeave { [coordinator] in
                Task { await coordinator.cancel(sessionID: id) }
            }
            let outcome = await coordinator.waitUntilFinished(sessionID: id)
            switch outcome {
            case .completed:
                return jsonResponse(ActionResponse(ok: true))
            case .interrupted:
                return errorResponse(
                    ServiceError(
                        status: .conflict,
                        code: "interrupted",
                        message: "A newer reading replaced this one before it finished."
                    )
                )
            case .stopped:
                return errorResponse(
                    ServiceError(
                        status: .conflict,
                        code: "stopped",
                        message: "A stop request ended the reading before it finished."
                    )
                )
            case .failed(let message):
                return errorResponse(
                    ServiceError(
                        status: .internalServerError,
                        code: "speech_failed",
                        message: "Speech failed: \(message)"
                    )
                )
            }
        }

        router.post("/mcp") { [mcp] request, _ in try await mcp.handle(request) }
        router.get("/mcp") { [mcp] request, _ in try await mcp.handle(request) }
        router.delete("/mcp") { [mcp] request, _ in try await mcp.handle(request) }

        router.ws("/v1/readback/stream", shouldUpgrade: { [self] request, _ in
            isOriginAllowed(request) ? .upgrade([:]) : .dontUpgrade
        }) { [self] inbound, outbound, context in
            // The coordinator calls the sink while it holds its transition lock. A client
            // that stops reading must not block that lock, so events queue here and a
            // separate task writes them in order.
            let (events, eventQueue) = AsyncStream.makeStream(of: ReadBackServerEvent.self)
            let encoder = self.encoder
            let writer = Task {
                for await event in events {
                    guard let data = try? encoder.encode(event),
                          let text = String(data: data, encoding: .utf8)
                    else { continue }
                    try? await outbound.write(.text(text))
                }
            }
            await runStreamSession(
                inbound: inbound,
                history: makeHistoryStream(for: context.request)
            ) { eventQueue.yield($0) }
            eventQueue.finish()
            await writer.value
        }

        return router
    }

    private func runStreamSession(
        inbound: WebSocketInboundStream,
        history: HistoryStreamRecording,
        send: @escaping SpeechCoordinator.EventSink
    ) async {
        let sessionID = UUID().uuidString
        let sendError: @Sendable (String) async -> Void = { message in
            await send(ReadBackServerEvent(type: .error, sessionID: sessionID, message: message))
        }

        if let unavailable = await reader.unavailableReason() {
            await sendError(unavailable)
            return
        }
        do {
            try await coordinator.replaceSession(id: sessionID, events: send)
        } catch {
            await sendError(ReadingStarter.switchingMessage)
            return
        }

        let settings = await reader.currentSettings()
        // Keep inbound WebSocket control frames (cancel, pause, resume) responsive
        // even while text enqueueing waits on the 2,000-character queue cap.
        let (input, pending) = AsyncStream<StreamInput>.makeStream(
            bufferingPolicy: .bufferingOldest(1024)
        )
        let feeder = Task { [coordinator] in
            var chunker = StreamingTextChunker()
            var history = history
            var pauseBefore = 0.0
            do {
                for await item in input {
                    try Task.checkCancellation()
                    switch item {
                    case .append(let text):
                        if await coordinator.currentSessionID != sessionID {
                            history.finish()
                        }
                        if let entryID = await history.append(text) {
                            await coordinator.linkHistoryEntry(entryID, toSession: sessionID)
                        }
                        pauseBefore = try await coordinator.enqueueWaitingForRoom(
                            chunker.append(text),
                            sessionID: sessionID,
                            settings: settings,
                            pauseBefore: pauseBefore
                        )
                    case .commit:
                        pauseBefore = try await coordinator.enqueueWaitingForRoom(
                            chunker.flush().map { [$0] } ?? [],
                            sessionID: sessionID,
                            settings: settings,
                            pauseBefore: pauseBefore
                        )
                    }
                }
                try Task.checkCancellation()
                history.finish()
                _ = try await coordinator.enqueueWaitingForRoom(
                    chunker.flush().map { [$0] } ?? [],
                    sessionID: sessionID,
                    settings: settings,
                    pauseBefore: pauseBefore
                )
                await coordinator.finishInput(sessionID: sessionID)
            } catch is CancellationError {
                history.finish()
            } catch SpeechCoordinatorError.sessionNotActive {
                history.finish()
            } catch {
                history.finish()
                await coordinator.cancel(sessionID: sessionID)
                await sendError(String(describing: error))
            }
        }
        let decoder = JSONDecoder()
        do {
            receive: for try await message in inbound.messages(maxSize: 65_536) {
                guard case .text(let text) = message else { continue }
                let event = try decoder.decode(
                    ReadBackClientEvent.self,
                    from: Data(text.utf8)
                )
                switch event {
                case .textAppend(let text):
                    if await coordinator.currentSessionID != sessionID {
                        break receive
                    }
                    if case .dropped = pending.yield(.append(text)) {
                        throw StreamInputError.pendingInputLimitExceeded
                    }
                case .inputCommit:
                    if await coordinator.currentSessionID != sessionID {
                        break receive
                    }
                    if case .dropped = pending.yield(.commit) {
                        throw StreamInputError.pendingInputLimitExceeded
                    }
                case .inputDone:
                    pending.finish()
                    if await coordinator.currentSessionID != sessionID {
                        break receive
                    }
                case .playbackCancel:
                    break receive
                case .playbackPause:
                    await coordinator.pause(sessionID: sessionID)
                case .playbackResume:
                    await coordinator.resume(sessionID: sessionID)
                }
            }
            feeder.cancel()
            pending.finish()
            await coordinator.cancel(sessionID: sessionID)
            await feeder.value
        } catch {
            feeder.cancel()
            pending.finish()
            await coordinator.cancel(sessionID: sessionID)
            await feeder.value
            await sendError(String(describing: error))
        }
    }

    private func speechResponse(for request: PublicSpeechRequest) async throws -> Response {
        let format = request.responseFormat ?? .wav
        let snapshot = await snapshots.snapshot(from: modelManager)
        let speed = request.speed ?? snapshot.activePreferences?.synthesisSpeed ?? 1
        var chunker = StreamingTextChunker()
        let chunks = format == .pcm
            ? chunker.append(request.input) + (chunker.flush().map { [$0] } ?? [])
            : []
        // A WAV header needs the final length. Only PCM can stream independent clips.
        if chunks.count <= 1 {
            let clip = try await modelManager.synthesize(
                SpeechRequest(
                    input: chunks.first?.text ?? request.input,
                    voice: request.voice,
                    languageCode: request.languageCode,
                    speed: speed,
                    format: format
                )
            )
            return Response(
                status: .ok,
                headers: [.contentType: format == .wav ? "audio/wav" : "audio/pcm"],
                body: ResponseBody(byteBuffer: ByteBuffer(data: clip.data))
            )
        }

        // Resolve and pin the active model, runtime voice, and runtime language
        // once inside ModelManager for the full multi-chunk PCM stream.
        let pinned = try await modelManager.beginSpeechGeneration(
            for: SpeechRequest(
                input: chunks[0].text,
                voice: request.voice,
                languageCode: request.languageCode,
                speed: speed,
                format: .pcm
            )
        )
        let first: ByteBuffer
        do {
            let clip = try await modelManager.synthesize(chunks[0].text, using: pinned)
            first = ByteBuffer(data: clip.data)
        } catch {
            await modelManager.endSpeechGeneration()
            throw error
        }
        let manager = modelManager
        let remaining = Array(chunks.dropFirst())
        let body = ResponseBody { writer in
            defer {
                Task { await manager.endSpeechGeneration() }
            }
            try await writer.write(first)
            for chunk in remaining {
                try Task.checkCancellation()
                let clip = try await manager.synthesize(chunk.text, using: pinned)
                try await writer.write(ByteBuffer(data: clip.data))
            }
            try await writer.finish(nil)
        }
        return Response(
            status: .ok,
            headers: [.contentType: "audio/pcm"],
            body: body
        )
    }

    public func run() async throws {
        guard Self.isLoopbackHost(configuration.publicHost) else {
            throw ReadBackAPIError.hostNotLoopback(configuration.publicHost)
        }
        let router = makeRouter()
        let app = Application(
            router: router,
            server: .http1WebSocketUpgrade(webSocketRouter: router),
            configuration: .init(
                address: .hostname(configuration.publicHost, port: configuration.publicPort)
            )
        )
        try await app.runService()
    }

    private func decodeSpeechRequest(
        _ request: Request,
        context: ReadBackRequestContext
    ) async throws -> PublicSpeechRequest {
        let data: Data
        do {
            let buffer = try await request.body.collect(upTo: context.maxUploadSize)
            data = Data(buffer.readableBytesView)
        } catch is NIOTooManyBytesError {
            throw ServiceError(
                status: .contentTooLarge,
                code: "request_too_large",
                message: "The request body is larger than \(context.maxUploadSize) bytes."
            )
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ServiceError(
                status: .badRequest,
                code: "invalid_json",
                message: "The request body must be a JSON object."
            )
        }
        if object.keys.contains("model") {
            throw ServiceError.modelSelectionNotAllowed
        }
        do {
            return try JSONDecoder().decode(PublicSpeechRequest.self, from: data)
        } catch {
            throw ServiceError(
                status: .badRequest,
                code: "invalid_request",
                message: Self.describe(error)
            )
        }
    }

    private static func describe(_ error: any Error) -> String {
        switch error as? DecodingError {
        case .keyNotFound(let key, _):
            "The required field \"\(key.stringValue)\" is missing."
        case .typeMismatch(_, let context), .valueNotFound(_, let context),
             .dataCorrupted(let context):
            "The field \"\(context.codingPath.map(\.stringValue).joined(separator: "."))\" has an invalid value."
        default:
            "The request body is not a valid speech request."
        }
    }

    private static func serviceError(for error: ReadingStartError) -> ServiceError {
        let code = switch error {
        case .emptyText: "empty_input"
        case .speedOutOfRange: "invalid_speed"
        case .invalidVoice: "invalid_voice"
        case .invalidLanguage: "invalid_language"
        case .modelUnavailable: "model_not_ready"
        case .abandoned: "client_left"
        }
        return ServiceError(
            status: error.isInvalidRequest ? .badRequest : .serviceUnavailable,
            code: code,
            message: error.message
        )
    }

    /// The stream URL for the app's own connection. The app records clipboard reads itself
    /// and skips previews and replays. This URL tells the server not to record the stream. It
    /// has a key that only this process knows, so other clients cannot skip history.
    public var historySkippingStreamURL: URL? {
        URL(
            string: "ws://\(configuration.publicHost):\(configuration.publicPort)/v1/readback/stream"
                + "?history=skip&key=\(historySkipKey)"
        )
    }

    private static func agentSource(_ request: Request) -> HistorySource {
        let host = request.headers.first { $0.name.canonicalName == "x-readback-client" }?.value
        return .agent(reportedHost: host)
    }

    private func makeHistoryStream(for request: Request) -> HistoryStreamRecording {
        guard let history else { return .disabled }
        let query = request.uri.queryParameters
        if query.get("history") == "skip", query.get("key") == historySkipKey {
            return .disabled
        }
        return history.stream(source: .voicepipe)
    }

    private func isOriginAllowed(_ request: Request) -> Bool {
        // Most native local clients (voicepipe's URLSessionWebSocketTask, curl) never
        // send an Origin header, so a missing header is always allowed. Some WebSocket
        // client libraries, such as the vendored swift-websocket in tests, send their
        // own `ws://` URL without a port. Browsers never send a `ws` origin. A browser
        // origin must be exactly the address this service listens on. The check refuses
        // any other page, even one from another loopback port or name such as a dev
        // server on `localhost`.
        // A DNS-rebinding page sends its own name as `Host`, so a non-loopback `Host`
        // is refused too. Hummingbird's test client sends `localhost` with no port.
        if let authority = request.head.authority {
            guard let host = URLComponents(string: "http://\(authority)")?.host,
                  Self.isLoopbackHost(host)
            else { return false }
        }
        guard let origin = request.headers[.origin] else { return true }
        guard let url = URL(string: origin), let host = url.host else { return false }
        switch url.scheme {
        case "ws", "wss": return Self.isLoopbackHost(host)
        case "http": return host == configuration.publicHost && url.port == configuration.publicPort
        default: return false
        }
    }

    private static func isLoopbackHost(_ host: String) -> Bool {
        ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host)
    }

    private func originRejectedResponse() -> Response {
        errorResponse(
            ServiceError(
                status: .forbidden,
                code: "origin_not_allowed",
                message: "ReadBack accepts browser requests only from its own origin and address."
            )
        )
    }

    private func errorResponse(_ error: ServiceError) -> Response {
        jsonResponse(
            ServiceErrorResponse(error: .init(code: error.code, message: error.message)),
            status: error.status
        )
    }

    private func jsonResponse<Value: Encodable>(
        _ value: Value,
        status: HTTPResponse.Status = .ok
    ) -> Response {
        let data = (try? encoder.encode(value)) ?? Data()
        return Response(
            status: status,
            headers: [.contentType: "application/json; charset=utf-8"],
            body: .init(byteBuffer: .init(data: data))
        )
    }

    private static func runtimeName(_ state: ModelRuntimeState) -> String {
        switch state {
        case .starting: "starting"
        case .loading, .unloading: "loading"
        case .ready: "ready"
        case .failed: "failed"
        }
    }

    private static func isInstalled(_ state: ModelStorageState) -> Bool {
        switch state {
        case .bundled, .installed, .localAvailable: true
        default: false
        }
    }
}
