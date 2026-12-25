import Foundation
import MLX
import ReadBackCore

public enum MLXSpeechModelSessionError: Error, Equatable, Sendable {
    case modelDirectoryMissing(URL)
    case modelNotLoaded
    case noAudioGenerated
}

public actor MLXSpeechModelSession: MLXModelSession, ModelDirectoryValidating {
    public static let defaultMemoryCacheLimit = 128 * 1024 * 1024

    private let registry: any SpeechRuntimeRegistry
    private let fileManager: FileManager
    private let configureMemory: @Sendable () -> Void
    private let clearCache: @Sendable () -> Void
    private var adapter: (any SpeechRuntimeAdapter)?
    private var loadedDirectory: URL?
    private var loadedProfile: MLXRuntimeProfile?

    public init(
        loader: any MLXSpeechModelLoading = DefaultMLXSpeechModelLoader(),
        languageResourceRoots: [URL] = [],
        fileManager: FileManager = .default,
        clearCache: @escaping @Sendable () -> Void = { Memory.clearCache() },
        configureMemory: @escaping @Sendable () -> Void = { SpeechMemoryPolicy.configure() }
    ) {
        if loader is DefaultMLXSpeechModelLoader {
            Memory.cacheLimit = Self.defaultMemoryCacheLimit
        }
        registry = DefaultSpeechRuntimeRegistry(
            loader: loader,
            languageResourceRoots: languageResourceRoots,
            fileManager: fileManager,
            clearCache: clearCache
        )
        self.fileManager = fileManager
        self.configureMemory = configureMemory
        self.clearCache = clearCache
    }

    public init(
        registry: any SpeechRuntimeRegistry,
        fileManager: FileManager = .default,
        clearCache: @escaping @Sendable () -> Void = { Memory.clearCache() },
        configureMemory: @escaping @Sendable () -> Void = { SpeechMemoryPolicy.configure() }
    ) {
        self.registry = registry
        self.fileManager = fileManager
        self.configureMemory = configureMemory
        self.clearCache = clearCache
    }

    public func load(from directory: URL, profile: MLXRuntimeProfile) async throws {
        configureMemory()
        guard fileManager.fileExists(atPath: directory.path) else {
            throw MLXSpeechModelSessionError.modelDirectoryMissing(directory)
        }
        let standardized = directory.standardizedFileURL
        if adapter != nil,
           loadedDirectory == standardized,
           loadedProfile == profile
        {
            return
        }
        defer { clearCache() }
        await unload()
        let next = try registry.makeAdapter(for: profile)
        try await next.loadModel(at: directory)
        adapter = next
        loadedDirectory = standardized
        loadedProfile = profile
    }

    public func validateModel(
        at directory: URL,
        runtimeKind: SpeechRuntimeKind
    ) async throws {
        let candidate = try registry.makeAdapter(for: runtimeKind)
        try await candidate.validateModel(at: directory)
    }

    public func synthesizeStream(
        _ request: SpeechRequest
    ) async throws -> (sampleRate: Int, stream: AsyncThrowingStream<[Float], Error>) {
        try Task.checkCancellation()
        guard let adapter else {
            throw MLXSpeechModelSessionError.modelNotLoaded
        }
        let voice = request.voice ?? ""
        let language = request.languageCode ?? ""
        let stream = try await adapter.synthesize(
            ResolvedSpeechRequest(
                input: SpeechTextNormalizer.normalize(request.input),
                selection: VoiceSelection(languageCode: language, voiceID: voice),
                voiceRuntimeValue: voice,
                languageRuntimeValue: language,
                format: request.format
            )
        )
        let sampleRate = await adapter.sampleRate
        return (sampleRate: sampleRate, stream: stream)
    }

    public func synthesize(_ request: SpeechRequest) async throws -> AudioClip {
        defer { clearCache() }
        let (sampleRate, stream) = try await synthesizeStream(request)
        var samples: [Float] = []
        for try await chunk in stream {
            try Task.checkCancellation()
            samples.append(contentsOf: chunk)
        }
        try Task.checkCancellation()
        guard !samples.isEmpty else {
            throw MLXSpeechModelSessionError.noAudioGenerated
        }
        let data = switch request.format {
        case .wav:
            WAVEncoder.encodeFloat32Mono(samples: samples, sampleRate: sampleRate)
        case .pcm:
            WAVEncoder.encodeFloat32PCM(samples: samples)
        }
        return AudioClip(data: data, format: request.format)
    }

    public func unload() async {
        await adapter?.unloadModel()
        adapter = nil
        loadedDirectory = nil
        loadedProfile = nil
    }
}
