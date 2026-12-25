import Foundation
import ReadBackCore

public actor Qwen3CustomVoiceRuntimeAdapter: SpeechRuntimeAdapter {
    public static let defaultStreamingInterval: Double = 0.5

    public let kind = SpeechRuntimeKind.qwen3CustomVoice

    private let loader: any MLXSpeechModelLoading
    private let fileManager: FileManager
    private let clearCache: @Sendable () -> Void
    private let streamingInterval: Double
    private var model: (any MLXSpeechGenerating)?

    public init(
        loader: any MLXSpeechModelLoading,
        fileManager: FileManager,
        clearCache: @escaping @Sendable () -> Void,
        streamingInterval: Double = Qwen3CustomVoiceRuntimeAdapter.defaultStreamingInterval
    ) {
        self.loader = loader
        self.fileManager = fileManager
        self.clearCache = clearCache
        self.streamingInterval = streamingInterval
    }

    public var sampleRate: Int {
        get async { await model?.sampleRate ?? 24_000 }
    }

    public func validateModel(at directory: URL) async throws {
        let config = try loadRuntimeConfiguration(at: directory, fileManager: fileManager)
        guard config.modelType?.lowercased() == "qwen3_tts",
              config.ttsModelType?.lowercased() == "custom_voice"
        else {
            throw SpeechRuntimeAdapterError.unsupportedModelConfiguration(.qwen3CustomVoice)
        }
    }

    public func loadModel(at directory: URL) async throws {
        await unloadModel()
        try await validateModel(at: directory)
        model = try await loader.loadModel(from: directory)
    }

    public func synthesize(
        _ request: ResolvedSpeechRequest
    ) async throws -> AsyncThrowingStream<[Float], Error> {
        guard let model else {
            throw SpeechRuntimeAdapterError.modelNotLoaded(.qwen3CustomVoice)
        }
        return await model.generateSamples(
            text: request.input,
            voice: optionalRuntimeValue(request.voiceRuntimeValue),
            language: optionalRuntimeValue(request.languageRuntimeValue),
            streamingInterval: streamingInterval
        )
    }

    public func unloadModel() async {
        guard let loaded = model else { return }
        model = nil
        await loaded.release()
        clearCache()
    }
}
