import Foundation
import ReadBackCore
import ReadBackInference

private actor FixtureMLXGenerator: MLXSpeechGenerating {
    let sampleRate = 24_000
    private let samples: [Float]
    private var lastVoice: String?
    private var lastLanguage: String?
    private var lastSpeed: Double?
    private var releaseHandler: (@Sendable () async -> Void)?

    init(samples: [Float], releaseHandler: (@Sendable () async -> Void)? = nil) {
        self.samples = samples
        self.releaseHandler = releaseHandler
    }

    func setSynthesisSpeed(_ speed: Double) async {
        lastSpeed = speed
    }

    func generateSamples(
        text: String,
        voice: String?,
        language: String?
    ) async -> AsyncThrowingStream<[Float], Error> {
        lastVoice = voice
        lastLanguage = language
        let samples = self.samples
        return AsyncThrowingStream { continuation in
            continuation.yield(samples)
            continuation.finish()
        }
    }

    func release() async {
        await releaseHandler?()
        releaseHandler = nil
    }

    func recordedRequest() -> (String?, String?, Double?) {
        (lastVoice, lastLanguage, lastSpeed)
    }
}

private actor FixtureMLXLoader: MLXSpeechModelLoading {
    private let samples: [Float]
    private var loadedCount = 0
    private var loadCallCount = 0
    private var maximumLoadedCount = 0
    private var lastGenerator: FixtureMLXGenerator?

    init(samples: [Float] = [0.1, -0.1]) {
        self.samples = samples
    }

    func loadModel(from directory: URL) async throws -> any MLXSpeechGenerating {
        loadCallCount += 1
        loadedCount += 1
        maximumLoadedCount = max(maximumLoadedCount, loadedCount)
        let generator = FixtureMLXGenerator(samples: samples) { [weak self] in
            await self?.didRelease()
        }
        lastGenerator = generator
        return generator
    }

    func didRelease() { loadedCount -= 1 }
    func currentLoadedCount() -> Int { loadedCount }
    func totalLoadCalls() -> Int { loadCallCount }
    func maximumCount() -> Int { maximumLoadedCount }
    func generator() -> FixtureMLXGenerator? { lastGenerator }
}

private actor IncrementalMLXGenerator: MLXSpeechGenerating {
    let sampleRate = 24_000
    private var continuation: AsyncThrowingStream<[Float], Error>.Continuation?
    private var finished = false

    func setSynthesisSpeed(_ speed: Double) async {}

    func generateSamples(
        text: String,
        voice: String?,
        language: String?
    ) async -> AsyncThrowingStream<[Float], Error> {
        let (stream, continuation) = AsyncThrowingStream<[Float], Error>.makeStream()
        self.continuation = continuation
        finished = false
        continuation.yield([0.25, -0.25])
        return stream
    }

    func yieldAndFinish(_ chunk: [Float]) {
        continuation?.yield(chunk)
        continuation?.finish()
        continuation = nil
        finished = true
    }

    func isFinished() -> Bool { finished }

    func release() async {
        continuation?.finish()
        continuation = nil
        finished = true
    }
}

private actor IncrementalMLXLoader: MLXSpeechModelLoading {
    private let generator: IncrementalMLXGenerator

    init(generator: IncrementalMLXGenerator) {
        self.generator = generator
    }

    func loadModel(from directory: URL) async throws -> any MLXSpeechGenerating {
        generator
    }
}

func mlxSpeechModelSessionTests() -> [TestCase] {
    [
        TestCase(name: "MLX session unloads before another model loads") {
            let loader = FixtureMLXLoader()
            let session = MLXSpeechModelSession(loader: loader, clearCache: {}, configureMemory: {})
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let first = root.appendingPathComponent("first", isDirectory: true)
            let second = root.appendingPathComponent("second", isDirectory: true)
            try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
            try Data(#"{"model_type":"kokoro"}"#.utf8)
                .write(to: first.appendingPathComponent("config.json"))
            try Data(#"{"model_type":"kokoro"}"#.utf8)
                .write(to: second.appendingPathComponent("config.json"))

            try await session.load(from: first, profile: .kokoro)
            await session.unload()
            try await session.load(from: second, profile: .kokoro)

            let maximumCount = await loader.maximumCount()
            try expectEqual(maximumCount, 1, "maximum loaded models")
        },
        TestCase(name: "MLX session maps Kokoro language and speed") {
            let loader = FixtureMLXLoader()
            let session = MLXSpeechModelSession(loader: loader, clearCache: {}, configureMemory: {})
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(#"{"model_type":"kokoro"}"#.utf8)
                .write(to: directory.appendingPathComponent("config.json"))
            try await session.load(from: directory, profile: .kokoro)

            _ = try await session.synthesize(
                SpeechRequest(
                    input: "Hello",
                    voice: "bf_emma",
                    languageCode: "b",
                    speed: 1.25,
                    format: .wav
                )
            )

            let loadedGenerator = await loader.generator()
            let generator = try required(loadedGenerator, "generator")
            let recorded = await generator.recordedRequest()
            try expectEqual(recorded.0, "bf_emma", "voice")
            try expectEqual(recorded.1, "en-gb", "language")
            try expectEqual(recorded.2, 1, "speed")
        },
        TestCase(name: "MLX session rejects empty generated audio") {
            let loader = FixtureMLXLoader(samples: [])
            let session = MLXSpeechModelSession(loader: loader, clearCache: {}, configureMemory: {})
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(#"{"model_type":"kokoro"}"#.utf8)
                .write(to: directory.appendingPathComponent("config.json"))
            try await session.load(from: directory, profile: .kokoro)

            do {
                _ = try await session.synthesize(
                    SpeechRequest(
                        input: "Hello",
                        voice: nil,
                        languageCode: nil,
                        speed: 1,
                        format: .wav
                    )
                )
                throw TestFailure(description: "empty audio should fail")
            } catch let error as MLXSpeechModelSessionError {
                try expectEqual(error, .noAudioGenerated, "session error")
            }
        },
        TestCase(name: "MLX session synthesizeStream yields chunks before completion") {
            let generator = IncrementalMLXGenerator()
            let session = MLXSpeechModelSession(
                loader: IncrementalMLXLoader(generator: generator),
                clearCache: {}
            )
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(#"{"model_type":"kokoro"}"#.utf8)
                .write(to: directory.appendingPathComponent("config.json"))
            try await session.load(from: directory, profile: .kokoro)

            let (sampleRate, stream) = try await session.synthesizeStream(
                SpeechRequest(
                    input: "Hello streaming",
                    voice: "af_heart",
                    languageCode: "a",
                    speed: 1,
                    format: .pcm
                )
            )
            var iterator = stream.makeAsyncIterator()
            let firstChunk = try await iterator.next()
            let finishedAfterFirst = await generator.isFinished()
            try expectEqual(sampleRate, 24_000, "stream sample rate")
            try expectEqual(firstChunk, [0.25, -0.25], "first chunk")
            try expect(!finishedAfterFirst, "stream should still be open after first chunk")

            await generator.yieldAndFinish([0.5, -0.5])
            let secondChunk = try await iterator.next()
            let endChunk = try await iterator.next()
            let finishedAfterSecond = await generator.isFinished()
            try expectEqual(secondChunk, [0.5, -0.5], "second chunk")
            try expectEqual(endChunk, nil, "stream end")
            try expect(finishedAfterSecond, "stream should finish after final chunk")
        },
        TestCase(name: "MLX session preserves loaded model when loading missing directory") {
            let loader = FixtureMLXLoader()
            let session = MLXSpeechModelSession(loader: loader, clearCache: {})
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let valid = root.appendingPathComponent("valid", isDirectory: true)
            let missing = root.appendingPathComponent("missing", isDirectory: true)
            try FileManager.default.createDirectory(at: valid, withIntermediateDirectories: true)
            try Data(#"{"model_type":"kokoro"}"#.utf8)
                .write(to: valid.appendingPathComponent("config.json"))
            try await session.load(from: valid, profile: .kokoro)

            do {
                try await session.load(from: missing, profile: .kokoro)
                throw TestFailure(description: "missing directory should fail")
            } catch let error as MLXSpeechModelSessionError {
                try expectEqual(error, .modelDirectoryMissing(missing), "missing dir error")
            }

            let loadedCount = await loader.currentLoadedCount()
            try expectEqual(loadedCount, 1, "prior model stays loaded")
            let clip = try await session.synthesize(
                SpeechRequest(
                    input: "Still loaded",
                    voice: nil,
                    languageCode: nil,
                    speed: 1,
                    format: .pcm
                )
            )
            try expect(!clip.data.isEmpty, "prior model should still synthesize")
        },
        TestCase(name: "MLX session reuses adapter when reloading same directory and profile") {
            let loader = FixtureMLXLoader()
            let session = MLXSpeechModelSession(loader: loader, clearCache: {})
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(#"{"model_type":"kokoro"}"#.utf8)
                .write(to: directory.appendingPathComponent("config.json"))

            try await session.load(from: directory, profile: .kokoro)
            try await session.load(from: directory, profile: .kokoro)

            let loadCalls = await loader.totalLoadCalls()
            try expectEqual(loadCalls, 1, "same directory and profile should not reload")
        },
    ]
}

private func required<Value>(_ value: Value?, _ name: String) throws -> Value {
    guard let value else { throw TestFailure(description: "missing \(name)") }
    return value
}
