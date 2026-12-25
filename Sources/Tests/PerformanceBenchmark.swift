import CryptoKit
import Foundation
import Hummingbird
import HummingbirdTesting
import HummingbirdWebSocket
import HummingbirdWSTesting
import NIOCore
import ReadBackCore
import ReadBackInference
import ReadBackService
import ReadBackSkill

private func measureMilliseconds(_ block: () async throws -> Void) async rethrows -> Double {
    let clock = ContinuousClock()
    let start = clock.now
    try await block()
    let elapsed = start.duration(to: clock.now)
    return Double(elapsed.components.seconds) * 1_000.0
        + Double(elapsed.components.attoseconds) / 1e15
}

private func median(_ values: [Double]) -> Double {
    let sorted = values.sorted()
    guard !sorted.isEmpty else { return 0 }
    let mid = sorted.count / 2
    return sorted.count.isMultiple(of: 2)
        ? (sorted[mid - 1] + sorted[mid]) / 2.0
        : sorted[mid]
}

private actor BenchDoubleBox {
    var value: Double = 0
    func set(_ newValue: Double) { value = newValue }
}

private actor BenchDelaySynthesizer: SpeechSynthesizing {
    let synthDuration: Duration
    init(synthDuration: Duration) { self.synthDuration = synthDuration }

    func synthesize(_ request: SpeechRequest) async throws -> AudioClip {
        let clock = ContinuousClock()
        try await clock.sleep(until: clock.now.advanced(by: synthDuration))
        return AudioClip(
            data: WAVEncoder.encodeFloat32Mono(samples: [0.0, 0.1, -0.1, 0.0], sampleRate: 24_000),
            format: request.format
        )
    }
}

private actor BenchTimedPlayer: AudioPlaying {
    let playDuration: Duration
    private let clock = ContinuousClock()
    private var playStarts: [ContinuousClock.Instant] = []
    private var playEnds: [ContinuousClock.Instant] = []

    init(playDuration: Duration) { self.playDuration = playDuration }

    func play(_ clip: AudioClip) async throws {
        playStarts.append(clock.now)
        try await clock.sleep(until: clock.now.advanced(by: playDuration))
        playEnds.append(clock.now)
    }

    func stop() async {}
    func pause() async {}
    func resume() async {}

    func firstStart() -> ContinuousClock.Instant? { playStarts.first }
    func interChunkGapsMs() -> [Double] {
        guard playStarts.count >= 2 else { return [] }
        var gaps: [Double] = []
        for idx in 1..<playStarts.count {
            let d = playEnds[idx - 1].duration(to: playStarts[idx])
            gaps.append(Double(d.components.seconds) * 1_000.0 + Double(d.components.attoseconds) / 1e15)
        }
        return gaps
    }
}

private actor BenchInstantPlayer: AudioPlaying {
    private let clock = ContinuousClock()
    private var firstPlayInstant: ContinuousClock.Instant?
    private var clipCount = 0

    func play(_ clip: AudioClip) async throws {
        if firstPlayInstant == nil {
            firstPlayInstant = clock.now
        }
        clipCount += 1
    }

    func stop() async {}
    func pause() async {}
    func resume() async {}

    func reset() {
        firstPlayInstant = nil
        clipCount = 0
    }

    func firstPlay() -> ContinuousClock.Instant? { firstPlayInstant }
    func count() -> Int { clipCount }
}

private actor BenchKokoroModelManager: ModelManaging {
    private let session: MLXSpeechModelSession
    init(session: MLXSpeechModelSession) { self.session = session }

    func snapshot() async -> ModelManagerSnapshot {
        ModelManagerSnapshot(
            models: [
                ModelSnapshot(
                    id: .kokoro,
                    displayName: "Kokoro",
                    origin: .bundled,
                    storageState: .bundled,
                    languages: [],
                    canInstall: false,
                    canRemove: false,
                    canActivate: false
                )
            ],
            activeModelID: .kokoro,
            activePreferences: ModelPreference(
                modelID: .kokoro,
                voiceID: "af_heart",
                languageCode: "en",
                synthesisSpeed: 1
            ),
            runtimeState: .ready(.kokoro),
            operation: .idle
        )
    }

    func updates() async -> AsyncStream<ModelManagerSnapshot> {
        AsyncStream { $0.finish() }
    }

    func synthesize(_ request: SpeechRequest) async throws -> AudioClip {
        try await session.synthesize(
            SpeechRequest(
                input: request.input,
                voice: request.voice ?? "af_heart",
                languageCode: request.languageCode ?? "a",
                speed: request.speed,
                format: request.format
            )
        )
    }

    func install(_ id: ModelID) async throws {}
    func installLanguage(_ code: String, for id: ModelID) async throws {}
    func registerLocalModel(at directory: URL) async throws -> ModelID { .local }
    func remove(_ id: ModelID) async throws {}
    func activate(_ id: ModelID) async throws {}
    func updatePreferences(_ preferences: ModelPreference) async throws {}
    func warmConfiguredModel() async {}
}

private actor BenchStormDownloader: ModelAssetDownloading {
    let payload: Data
    let callbackCount: Int
    let perFileDelay: Duration

    init(payload: Data, callbackCount: Int, perFileDelay: Duration = .zero) {
        self.payload = payload
        self.callbackCount = callbackCount
        self.perFileDelay = perFileDelay
    }

    func download(
        from source: URL,
        to destination: URL,
        progress: @escaping @Sendable (ModelDownloadProgress) async -> Void
    ) async throws {
        if perFileDelay > .zero {
            let clock = ContinuousClock()
            try await clock.sleep(until: clock.now.advanced(by: perFileDelay))
        }
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try payload.write(to: destination)
        let total = Int64(payload.count)
        if callbackCount > 0 {
            for idx in 1...callbackCount {
                let received = (total * Int64(idx)) / Int64(callbackCount)
                await progress(ModelDownloadProgress(bytesReceived: received, totalBytes: total))
            }
        }
    }
}

private struct BenchDiskSpace: ModelDiskSpaceProviding {
    func availableBytes(at url: URL) throws -> Int64 { 100_000_000_000 }
}

private actor BenchNoopValidator: ModelDirectoryValidating {
    func validateModel(at directory: URL, runtimeKind: SpeechRuntimeKind) async throws {}
}

private actor BenchNoopSession: MLXModelSession {
    func load(from directory: URL, profile: MLXRuntimeProfile) async throws {}
    func synthesize(_ request: SpeechRequest) async throws -> AudioClip {
        AudioClip(data: Data([0x01]), format: request.format)
    }
    func unload() async {}
}

private actor BenchSkillTransport: ReadBackSkillTransport {
    private var requestCount = 0

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requestCount += 1
        let url = request.url ?? URL(string: "http://127.0.0.1:51280/")!
        let body: Data
        if url.path == "/health" {
            body = Data(#"{"status":"ok","runtime":"ready","active_model":"kokoro","model_installed":true}"#.utf8)
        } else {
            body = Data(#"{"ok":true}"#.utf8)
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (body, response)
    }

    func count() -> Int { requestCount }
}

private func makeBenchModel(
    id: ModelID,
    name: String,
    distribution: ModelDistribution,
    assets: [ModelAssetDefinition]
) -> CuratedModelDefinition {
    let voice = ModelVoiceDefinition(
        id: "v1",
        displayName: "V1",
        runtimeValue: "v1",
        supportedLanguageCodes: ["en"]
    )
    let language = ModelLanguageDefinition(
        code: "en",
        displayName: "English",
        runtimeValue: "en",
        distribution: .bundled,
        requiredAssets: []
    )
    return CuratedModelDefinition(
        id: id,
        displayName: name,
        repository: "test/\(id.rawValue)",
        revision: "rev1",
        distribution: distribution,
        runtimeKind: .kokoro,
        downloadSize: assets.reduce(Int64(0)) { $0 + $1.byteCount },
        requiredAssets: assets,
        languages: [language],
        voices: [voice],
        defaultSelection: VoiceSelection(languageCode: "en", voiceID: "v1"),
        defaultVoiceByLanguage: ["en": "v1"],
        defaultSynthesisSpeed: 1
    )
}

private struct BenchSkillLauncher: ReadBackAppLaunching {
    func launch() async throws {}
}

private func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func performanceBenchmarkTests() -> [TestCase] {
    [
        TestCase(name: "performance benchmark suite") {
            guard ProcessInfo.processInfo.environment["READBACK_RUN_BENCHMARK"] == "1" else {
                return
            }

            let project = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            let kokoroDir = project.appendingPathComponent("models/Kokoro-82M-bf16", isDirectory: true)
            let languagesDir = project.appendingPathComponent("models/Languages", isDirectory: true)

            // 1. WAVEncoder (240,000 samples = 10s @ 24kHz)
            do {
                let samples: [Float] = (0..<240_000).map { idx in
                    if idx % 10_000 == 0 { return .nan }
                    return sin(Float(idx) * 0.05) * 1.1
                }
                _ = WAVEncoder.encodeFloat32Mono(samples: samples, sampleRate: 24_000)
                var runs: [Double] = []
                for _ in 0..<15 {
                    let ms = await measureMilliseconds {
                        _ = WAVEncoder.encodeFloat32Mono(samples: samples, sampleRate: 24_000)
                    }
                    runs.append(ms)
                }
                print(String(format: "BENCH wav_encoder_240k_ms | %.4f", median(runs)))
            }

            // 2. StreamChunker 40k chars + first-chunk length
            do {
                let unpunctuated = String(repeating: "a", count: 40_000)
                let sentences = String(repeating: "Read this short sentence aloud. ", count: 1_250)
                var runsUnpunct: [Double] = []
                var runsSent: [Double] = []
                for _ in 0..<5 {
                    runsUnpunct.append(await measureMilliseconds {
                        var c = StreamingTextChunker()
                        _ = c.append(unpunctuated)
                        _ = c.flush()
                    })
                    runsSent.append(await measureMilliseconds {
                        var c = StreamingTextChunker()
                        _ = c.append(sentences)
                        _ = c.flush()
                    })
                }
                var c = StreamingTextChunker()
                let sampleParagraph = "ReadBack turns copied text into clear local speech fast. You can listen while you keep working across apps. Every paragraph flows cleanly without awkward pauses. Switching voices takes just one click."
                let chunks = c.append(sampleParagraph)
                print(String(format: "BENCH chunker_40k_unpunct_ms | %.3f", median(runsUnpunct)))
                print(String(format: "BENCH chunker_40k_sentences_ms | %.3f", median(runsSent)))
                print("BENCH chunker_first_chunk_chars | \(chunks.first?.text.count ?? 0)")
            }

            // 3. SpeechCoordinator inter-chunk gap & total turnaround (4 chunks, 120ms synth, 250ms play, 50ms pause)
            do {
                var gapRuns: [Double] = []
                var totalRuns: [Double] = []
                for _ in 0..<3 {
                    let synth = BenchDelaySynthesizer(synthDuration: .milliseconds(120))
                    let player = BenchTimedPlayer(playDuration: .milliseconds(250))
                    let coordinator = SpeechCoordinator(synthesizer: synth, player: player)
                    let totalMs = try await measureMilliseconds {
                        try await coordinator.replaceSession(id: "bench-gap") { _ in }
                        for i in 0..<4 {
                            _ = try await coordinator.enqueue(
                                sessionID: "bench-gap",
                                text: "Segment number \(i) has enough text.",
                                voice: "af_heart",
                                speed: 1,
                                pauseBefore: i == 0 ? 0 : 0.05
                            )
                        }
                        await coordinator.finishInput(sessionID: "bench-gap")
                        _ = await coordinator.waitUntilFinished(sessionID: "bench-gap")
                    }
                    let gaps = await player.interChunkGapsMs()
                    try expectEqual(gaps.count, 3, "each 4-segment run must produce 3 inter-chunk gaps")
                    gapRuns.append(contentsOf: gaps)
                    totalRuns.append(totalMs)
                }
                try expectEqual(gapRuns.count, 9, "expected 9 gap samples across 3 runs")
                try expectEqual(totalRuns.count, 3, "expected 3 total-time samples")
                print(String(format: "BENCH coordinator_inter_chunk_gap_ms | %.2f", median(gapRuns)))
                print(String(format: "BENCH coordinator_4chunk_total_ms | %.2f", median(totalRuns)))
            }

            // 4. WebSocket cancel latency under backpressure (>3,000 chars pending, 300ms playback/chunk)
            do {
                let synth = BenchDelaySynthesizer(synthDuration: .milliseconds(20))
                let player = BenchTimedPlayer(playDuration: .milliseconds(300))
                let coordinator = SpeechCoordinator(
                    synthesizer: synth,
                    player: player,
                    maximumPendingCharacters: 2_000
                )
                let fakeManager = BenchKokoroModelManager(
                    session: MLXSpeechModelSession(languageResourceRoots: [languagesDir])
                )
                let api = ReadBackAPI(
                    configuration: AppConfiguration.default(modelDirectory: kokoroDir),
                    modelManager: fakeManager,
                    coordinator: coordinator
                )
                let router = api.makeRouter()
                let app = Application(
                    router: router,
                    server: .http1WebSocketUpgrade(webSocketRouter: router)
                )
                let longText = String(repeating: "This is a long streamed sentence for backpressure testing. ", count: 60) // ~3,540 chars
                let cancelBox = BenchDoubleBox()
                try await app.test(.live) { client in
                    _ = try await client.ws("/v1/readback/stream") { inbound, outbound, _ in
                        var iter = inbound.messages(maxSize: 65_536).makeAsyncIterator()
                        _ = try await iter.next() // session.ready

                        let appendData = try JSONEncoder().encode(ReadBackClientEvent.textAppend(longText))
                        try await outbound.write(.text(String(decoding: appendData, as: UTF8.self)))
                        try await wait(for: .milliseconds(80))

                        let clock = ContinuousClock()
                        let t0 = clock.now
                        let cancelData = try JSONEncoder().encode(ReadBackClientEvent.playbackCancel)
                        try await outbound.write(.text(String(decoding: cancelData, as: UTF8.self)))
                        var sawFinished = false
                        while let msg = try await iter.next() {
                            if case .text(let s) = msg, s.contains("session.finished") {
                                sawFinished = true
                                break
                            }
                        }
                        try expect(sawFinished, "ws cancel benchmark must observe session.finished")
                        let d = t0.duration(to: clock.now)
                        await cancelBox.set(Double(d.components.seconds) * 1_000.0 + Double(d.components.attoseconds) / 1e15)
                    }
                }
                let cancelMs = await cancelBox.value
                print(String(format: "BENCH ws_cancel_backpressure_ms | %.2f", cancelMs))
            }

            // 5. Download progress storm (500 callbacks through ModelManager.install)
            do {
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("bench-storm-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: tmp) }
                let payload = Data(repeating: 0x42, count: 1024)
                let hash = sha256Hex(payload)
                let asset = ModelAssetDefinition(relativePath: "weights.safetensors", byteCount: Int64(payload.count), sha256: hash)
                let modelDef = makeBenchModel(
                    id: ModelID(rawValue: "bench-model"),
                    name: "Bench",
                    distribution: .downloadable,
                    assets: [asset]
                )
                let bundledDef = makeBenchModel(
                    id: .kokoro,
                    name: "Kokoro",
                    distribution: .bundled,
                    assets: []
                )
                let catalog = try CuratedModelCatalog(models: [bundledDef, modelDef])
                let paths = ModelLibraryPaths(
                    managedModelsURL: tmp.appendingPathComponent("Models", isDirectory: true),
                    downloadsURL: tmp.appendingPathComponent("Downloads", isDirectory: true),
                    localRegistrationURL: tmp.appendingPathComponent("local.json")
                )
                let downloader = BenchStormDownloader(payload: payload, callbackCount: 500)
                let library = ModelLibrary(
                    catalog: catalog,
                    paths: paths,
                    bundledModels: [.kokoro: kokoroDir],
                    downloader: downloader,
                    diskSpaceProvider: BenchDiskSpace(),
                    validator: BenchNoopValidator()
                )
                let configFile = tmp.appendingPathComponent("config.json")
                let config = AppConfiguration.default(modelDirectory: kokoroDir)
                let manager = ModelManager(
                    catalog: catalog,
                    library: library,
                    session: BenchNoopSession(),
                    activityGate: ReadBackActivityGate(),
                    configuration: config,
                    configurationURL: configFile
                )
                let stream = await manager.updates()
                let counterTask = Task<Int, Never> {
                    var count = 0
                    for await snap in stream {
                        count += 1
                        if count > 1, snap.operation == .idle {
                            break
                        }
                    }
                    return count
                }
                let stormMs = try await measureMilliseconds {
                    try await manager.install(modelDef.id)
                }
                let stormState = await library.storageState(for: modelDef.id)
                try expectEqual(stormState, .installed, "storm install must complete")
                let snapshotCount = await counterTask.value
                print(String(format: "BENCH download_storm_500cb_ms | %.2f", stormMs))
                print("BENCH download_storm_snapshots | \(snapshotCount)")
            }

            // 6. 4-file language/model download concurrency (120ms per file simulated network RTT)
            do {
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("bench-4file-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: tmp) }
                let payload = Data(repeating: 0x33, count: 4096)
                let hash = sha256Hex(payload)
                let assets = (1...4).map { idx in
                    ModelAssetDefinition(relativePath: "voices/v\(idx).safetensors", byteCount: Int64(payload.count), sha256: hash)
                }
                let modelDef = makeBenchModel(
                    id: ModelID(rawValue: "bench-pack"),
                    name: "Pack",
                    distribution: .downloadable,
                    assets: assets
                )
                let catalog = try CuratedModelCatalog(models: [modelDef])
                let paths = ModelLibraryPaths(
                    managedModelsURL: tmp.appendingPathComponent("Models", isDirectory: true),
                    downloadsURL: tmp.appendingPathComponent("Downloads", isDirectory: true),
                    localRegistrationURL: tmp.appendingPathComponent("local.json")
                )
                let downloader = BenchStormDownloader(payload: payload, callbackCount: 1, perFileDelay: .milliseconds(120))
                let library = ModelLibrary(
                    catalog: catalog,
                    paths: paths,
                    bundledModels: [:],
                    downloader: downloader,
                    diskSpaceProvider: BenchDiskSpace(),
                    validator: BenchNoopValidator()
                )
                let packMs = try await measureMilliseconds {
                    try await library.install(modelDef.id)
                }
                let packState = await library.storageState(for: modelDef.id)
                try expectEqual(packState, .installed, "4-file pack install must complete")
                print(String(format: "BENCH download_4files_120ms_each_ms | %.2f", packMs))
            }

            // 7. Resumed download double-hashing (32 MB already staged file)
            do {
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("bench-resume-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: tmp) }
                let bigPayload = Data(repeating: 0x5A, count: 32 * 1024 * 1024)
                let smallPayload = Data(repeating: 0x11, count: 1024)
                let bigHash = sha256Hex(bigPayload)
                let smallHash = sha256Hex(smallPayload)
                let assets = [
                    ModelAssetDefinition(relativePath: "big.safetensors", byteCount: Int64(bigPayload.count), sha256: bigHash),
                    ModelAssetDefinition(relativePath: "small.json", byteCount: Int64(smallPayload.count), sha256: smallHash),
                ]
                let modelDef = makeBenchModel(
                    id: ModelID(rawValue: "bench-resume"),
                    name: "Resume",
                    distribution: .downloadable,
                    assets: assets
                )
                let catalog = try CuratedModelCatalog(models: [modelDef])
                let paths = ModelLibraryPaths(
                    managedModelsURL: tmp.appendingPathComponent("Models", isDirectory: true),
                    downloadsURL: tmp.appendingPathComponent("Downloads", isDirectory: true),
                    localRegistrationURL: tmp.appendingPathComponent("local.json")
                )
                // Pre-stage operation journal + 32 MB file
                let opDir = paths.downloadsURL.appendingPathComponent("op-1", isDirectory: true)
                let stagedModel = opDir.appendingPathComponent("model", isDirectory: true)
                try FileManager.default.createDirectory(at: stagedModel, withIntermediateDirectories: true)
                let journal = #"{"modelID":"bench-resume","revision":"rev1","schemaVersion":1}"#
                try Data(journal.utf8).write(to: opDir.appendingPathComponent("operation.json"))
                try bigPayload.write(to: stagedModel.appendingPathComponent("big.safetensors"))

                let downloader = BenchStormDownloader(payload: smallPayload, callbackCount: 1)
                let library = ModelLibrary(
                    catalog: catalog,
                    paths: paths,
                    bundledModels: [:],
                    downloader: downloader,
                    diskSpaceProvider: BenchDiskSpace(),
                    validator: BenchNoopValidator()
                )
                let resumeMs = try await measureMilliseconds {
                    try await library.install(modelDef.id)
                }
                let resumeState = await library.storageState(for: modelDef.id)
                try expectEqual(resumeState, .installed, "resumed install must complete")
                print(String(format: "BENCH resume_32mb_staged_ms | %.2f", resumeMs))
            }

            // 8. GET /health latency (200 calls against real ModelManager + real ModelLibrary)
            do {
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("bench-health-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: tmp) }
                let paths = ModelLibraryPaths(
                    managedModelsURL: tmp.appendingPathComponent("Models", isDirectory: true),
                    downloadsURL: tmp.appendingPathComponent("Downloads", isDirectory: true),
                    localRegistrationURL: tmp.appendingPathComponent("local.json")
                )
                let library = ModelLibrary(
                    catalog: .bundled,
                    paths: paths,
                    bundledModels: [.kokoro: kokoroDir],
                    validator: BenchNoopValidator()
                )
                let manager = ModelManager(
                    catalog: .bundled,
                    library: library,
                    session: BenchNoopSession(),
                    activityGate: ReadBackActivityGate(),
                    configuration: AppConfiguration.default(modelDirectory: kokoroDir),
                    configurationURL: tmp.appendingPathComponent("config.json")
                )
                await manager.warmConfiguredModel()
                let coordinator = SpeechCoordinator(
                    synthesizer: manager,
                    player: BenchInstantPlayer()
                )
                let api = ReadBackAPI(
                    configuration: AppConfiguration.default(modelDirectory: kokoroDir),
                    modelManager: manager,
                    coordinator: coordinator
                )
                let app = Application(responder: api.makeRouter().buildResponder())
                let totalHealthMs: Double = try await app.test(.router) { client in
                    // warmup
                    _ = try await client.execute(uri: "/health", method: .get) { _ in }
                    return try await measureMilliseconds {
                        for _ in 0..<200 {
                            _ = try await client.execute(uri: "/health", method: .get) { response in
                                try expectEqual(response.status.code, 200, "health status")
                            }
                        }
                    }
                }
                print(String(format: "BENCH health_200_calls_ms | %.2f", totalHealthMs))
            }

            // 9. Config loadOrCreate redundant writes on unchanged launch
            do {
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("bench-cfg-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: tmp) }
                let cfgURL = tmp.appendingPathComponent("config.json")
                let store = AppConfigurationStore()
                _ = try store.loadOrCreate(at: cfgURL, modelsDirectory: kokoroDir)
                let inodeBefore = (try? FileManager.default.attributesOfItem(atPath: cfgURL.path)[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
                _ = try store.loadOrCreate(at: cfgURL, modelsDirectory: kokoroDir)
                let inodeAfter = (try? FileManager.default.attributesOfItem(atPath: cfgURL.path)[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
                print("BENCH config_unchanged_launch_rewrote | \(inodeBefore != inodeAfter ? 1 : 0)")
            }

            // 10. Skill client warm HTTP RPC count
            do {
                let transport = BenchSkillTransport()
                let client = ReadBackSkillClient(transport: transport, launcher: BenchSkillLauncher())
                try await client.play("Hello world.")
                let rpcs = await transport.count()
                print("BENCH skill_client_warm_rpcs | \(rpcs)")
            }

            // 11. REAL NATIVE KOKORO MLX BENCHMARKS (cold load+warm, switch-back, /play TTFA, /v1/audio/speech PCM TTFB)
            do {
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("bench-kokoro-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: tmp) }
                let session = MLXSpeechModelSession(languageResourceRoots: [languagesDir])
                let paths = ModelLibraryPaths(
                    managedModelsURL: tmp.appendingPathComponent("Models", isDirectory: true),
                    downloadsURL: tmp.appendingPathComponent("Downloads", isDirectory: true),
                    localRegistrationURL: tmp.appendingPathComponent("local.json")
                )
                let library = ModelLibrary(
                    catalog: .bundled,
                    paths: paths,
                    bundledModels: [.kokoro: kokoroDir],
                    validator: session
                )
                let manager = ModelManager(
                    catalog: .bundled,
                    library: library,
                    session: session,
                    activityGate: ReadBackActivityGate(),
                    configuration: AppConfiguration.default(modelDirectory: kokoroDir),
                    configurationURL: tmp.appendingPathComponent("config.json")
                )
                // Cold load & warm via BackgroundModelWarmup
                let coldWarmMs = try await measureMilliseconds {
                    let warmup = BackgroundModelWarmup {
                        await manager.warmConfiguredModel()
                    }
                    await warmup.start()
                    let deadline = ContinuousClock.now.advanced(by: .seconds(60))
                    while true {
                        let snap = await manager.snapshot()
                        switch snap.runtimeState {
                        case .ready:
                            return
                        case .failed(_, let message):
                            throw TestFailure(description: "cold warmup failed: \(message)")
                        default:
                            break
                        }
                        guard ContinuousClock.now < deadline else {
                            throw TestFailure(description: "cold warmup timed out")
                        }
                        try await wait(for: .milliseconds(5))
                    }
                }
                print(String(format: "BENCH kokoro_cold_ready_ms | %.2f", coldWarmMs))

                // Real POST /play TTFA (456-char multi-sentence text)
                let longParagraph = "ReadBack turns copied text into clear local speech right on your Mac. You can keep reading or coding while it speaks in the background. Short sentences help your ears follow complex explanations effortlessly. Every paragraph flows cleanly without awkward silences between chunks. Switching voices or adjusting playback speed happens immediately without restarting. This benchmark measures real wall clock time until the very first audio clip starts playing."
                let instantPlayer = BenchInstantPlayer()
                let coordinator = SpeechCoordinator(synthesizer: manager, player: instantPlayer)
                let api = ReadBackAPI(
                    configuration: AppConfiguration.default(modelDirectory: kokoroDir),
                    modelManager: manager,
                    coordinator: coordinator
                )
                let app = Application(responder: api.makeRouter().buildResponder())
                let playTtfaRuns: [Double] = try await app.test(.router) { client in
                    var runs: [Double] = []
                    for _ in 0..<2 {
                        await instantPlayer.reset()
                        let payload = try JSONEncoder().encode(["input": longParagraph])
                        let clock = ContinuousClock()
                        let t0 = clock.now
                        _ = try await client.execute(
                            uri: "/play",
                            method: .post,
                            headers: [.contentType: "application/json"],
                            body: ByteBuffer(data: payload)
                        ) { response in
                            try expectEqual(response.status.code, 200, "play status")
                        }
                        let playedCount = await instantPlayer.count()
                        try expect(playedCount >= 1, "play must invoke player")
                        guard let tFirst = await instantPlayer.firstPlay() else {
                            throw TestFailure(description: "missing first play timestamp")
                        }
                        let d = t0.duration(to: tFirst)
                        runs.append(Double(d.components.seconds) * 1_000.0 + Double(d.components.attoseconds) / 1e15)
                    }
                    return runs
                }
                try expect(!playTtfaRuns.isEmpty, "play TTFA runs must be non-empty")
                print(String(format: "BENCH api_play_456c_ttfa_ms | %.2f", median(playTtfaRuns)))

                // Real POST /v1/audio/speech PCM TTFB over live loopback TCP
                let liveApp = Application(
                    router: api.makeRouter(),
                    configuration: .init(address: .hostname("127.0.0.1", port: 0))
                )
                let pcmTtfbMs: Double = try await liveApp.test(.live) { client in
                    let payload = try JSONEncoder().encode(["input": longParagraph, "response_format": "pcm"])
                    // Use URLSession bytes stream on live port
                    var req = URLRequest(url: URL(string: "http://127.0.0.1:\(client.port!)/v1/audio/speech")!)
                    req.httpMethod = "POST"
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.httpBody = payload
                    let clock = ContinuousClock()
                    let t0 = clock.now
                    let (bytes, response) = try await URLSession.shared.bytes(for: req)
                    guard let http = response as? HTTPURLResponse else {
                        throw TestFailure(description: "expected HTTPURLResponse")
                    }
                    try expectEqual(http.statusCode, 200, "PCM response status")
                    var iter = bytes.makeAsyncIterator()
                    guard try await iter.next() != nil else {
                        throw TestFailure(description: "PCM response returned no bytes")
                    }
                    let d = t0.duration(to: clock.now)
                    let ttfb = Double(d.components.seconds) * 1_000.0 + Double(d.components.attoseconds) / 1e15
                    // Drain remainder cleanly
                    var totalBytes = 1
                    while try await iter.next() != nil {
                        totalBytes += 1
                    }
                    try expect(totalBytes > 1000, "PCM response must stream full audio")
                    return ttfb
                }
                print(String(format: "BENCH api_speech_pcm_456c_ttfb_ms | %.2f", pcmTtfbMs))

                // Real Switch-back to Kokoro (unload + reload)
                let switchBackMs = try await measureMilliseconds {
                    await session.unload()
                    try await session.load(from: kokoroDir, profile: .kokoro)
                }
                print(String(format: "BENCH kokoro_switch_back_ms | %.2f", switchBackMs))
            }
        }
    ]
}
