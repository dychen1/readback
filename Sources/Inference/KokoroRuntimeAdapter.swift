import Foundation
import ReadBackCore

public actor KokoroRuntimeAdapter: SpeechRuntimeAdapter {
    public let kind = SpeechRuntimeKind.kokoro

    private let loader: any MLXSpeechModelLoading
    private let languageResourceRoots: [URL]
    private let fileManager: FileManager
    private let clearCache: @Sendable () -> Void
    private let stagingGate: LanguageResourceStagingGate
    private var hasStagedLanguageResources = false
    private var lastRootsFingerprint: [Int64] = []
    private var model: (any MLXSpeechGenerating)?

    public init(
        loader: any MLXSpeechModelLoading,
        languageResourceRoots: [URL],
        fileManager: FileManager,
        clearCache: @escaping @Sendable () -> Void
    ) {
        self.init(
            loader: loader,
            languageResourceRoots: languageResourceRoots,
            fileManager: fileManager,
            clearCache: clearCache,
            stagingGate: LanguageResourceStagingGate()
        )
    }

    init(
        loader: any MLXSpeechModelLoading,
        languageResourceRoots: [URL],
        fileManager: FileManager,
        clearCache: @escaping @Sendable () -> Void,
        stagingGate: LanguageResourceStagingGate
    ) {
        self.loader = loader
        self.languageResourceRoots = languageResourceRoots
        self.fileManager = fileManager
        self.clearCache = clearCache
        self.stagingGate = stagingGate
    }

    public var sampleRate: Int {
        get async { await model?.sampleRate ?? 24_000 }
    }

    public func validateModel(at directory: URL) async throws {
        let config = try loadRuntimeConfiguration(at: directory, fileManager: fileManager)
        let modelType = config.modelType?.lowercased()
        guard modelType == "kokoro" || (config.istftnet != nil && config.plbert != nil) else {
            throw SpeechRuntimeAdapterError.unsupportedModelConfiguration(.kokoro)
        }
    }

    public func loadModel(at directory: URL) async throws {
        await unloadModel()
        try await validateModel(at: directory)
        try stageLanguageResourcesIfNeeded()
        model = try await loader.loadModel(from: directory)
    }

    public func synthesize(
        _ request: ResolvedSpeechRequest
    ) async throws -> AsyncThrowingStream<[Float], Error> {
        guard let model else {
            throw SpeechRuntimeAdapterError.modelNotLoaded(.kokoro)
        }
        let language = Self.languageIdentifier(request.languageRuntimeValue)
        try stageLanguageResourcesIfNeeded(for: language)
        await model.setSynthesisSpeed(1)
        return await model.generateSamples(
            text: request.input,
            voice: optionalRuntimeValue(request.voiceRuntimeValue),
            language: language
        )
    }

    public func resetLanguageResourceStaging() {
        hasStagedLanguageResources = false
        lastRootsFingerprint = []
        stagingGate.reset()
    }

    public func unloadModel() async {
        guard let loaded = model else { return }
        model = nil
        await loaded.release()
        clearCache()
    }

    private func stageLanguageResourcesIfNeeded(for language: String? = nil) throws {
        let fingerprint = rootsFingerprint(for: language)
        if hasStagedLanguageResources, fingerprint == lastRootsFingerprint {
            return
        }
        if hasStagedLanguageResources {
            // A language resource root changed on disk (e.g. a language pack
            // was installed mid-session); restage immediately.
            try LanguageResourceStager(
                roots: languageResourceRoots,
                fileManager: fileManager
            ).stage()
            lastRootsFingerprint = fingerprint
            return
        }
        try stagingGate.stageIfNeeded {
            try LanguageResourceStager(
                roots: languageResourceRoots,
                fileManager: fileManager
            ).stage()
        }
        hasStagedLanguageResources = true
        lastRootsFingerprint = fingerprint
    }

    private func rootsFingerprint(for language: String?) -> [Int64] {
        var result: [Int64] = []
        result.reserveCapacity(languageResourceRoots.count * 2)
        let shortCode = language.map { String($0.prefix(2)) }
        for root in languageResourceRoots {
            result.append(Self.mtimeNanoseconds(of: root))
            if let shortCode {
                result.append(Self.mtimeNanoseconds(of: root.appendingPathComponent(shortCode, isDirectory: true)))
            }
        }
        return result
    }

    private static func mtimeNanoseconds(of url: URL) -> Int64 {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return -1 }
        return Int64(st.st_mtimespec.tv_sec) &* 1_000_000_000 &+ Int64(st.st_mtimespec.tv_nsec)
    }

    private static func languageIdentifier(_ value: String) -> String? {
        switch value.lowercased() {
        case "a", "en", "en-us": "en-us"
        case "b", "en-gb": "en-gb"
        case "e", "es": "es"
        case "f", "fr": "fr"
        case "h", "hi": "hi"
        case "i", "it": "it"
        case "j", "ja": "ja"
        case "p", "pt", "pt-br": "pt"
        case "z", "zh", "cmn": "cmn"
        case "": nil
        default: value.lowercased()
        }
    }
}
