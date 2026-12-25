import Foundation
import ReadBackCore

private actor ManagerTestLibrary: ModelLibraryProtocol {
    let locations: [ModelID: ModelLocation]
    let profiles: [ModelID: MLXRuntimeProfile]
    let uninstalledLanguages: Set<String>
    private let holdsInstall: Bool
    private var installStarted = false
    private var installContinuation: CheckedContinuation<Void, Never>?

    init(
        locations: [ModelID: ModelLocation],
        profiles: [ModelID: MLXRuntimeProfile]? = nil,
        uninstalledLanguages: Set<String> = [],
        holdsInstall: Bool = false
    ) {
        self.locations = locations
        self.uninstalledLanguages = uninstalledLanguages
        self.profiles = profiles
            ?? Dictionary(uniqueKeysWithValues: locations.keys.map { ($0, .kokoro) })
        self.holdsInstall = holdsInstall
    }

    func storageState(for id: ModelID) async -> ModelStorageState {
        guard let location = locations[id] else { return .notInstalled }
        return switch location {
        case .bundled: .bundled
        case .managed: .installed
        case .local: .localAvailable
        }
    }

    func location(for id: ModelID) async throws -> ModelLocation {
        guard let location = locations[id] else { throw ModelLibraryError.notInstalled(id) }
        return location
    }

    func runtimeProfile(for id: ModelID) async throws -> MLXRuntimeProfile {
        guard let profile = profiles[id] else { throw ModelLibraryError.notInstalled(id) }
        return profile
    }

    func isLanguageInstalled(_ code: String, for id: ModelID) async -> Bool {
        !uninstalledLanguages.contains(code)
    }

    func install(_ id: ModelID) async throws {
        guard holdsInstall else { return }
        installStarted = true
        await withCheckedContinuation { continuation in
            installContinuation = continuation
        }
    }
    func installLanguage(_ code: String, for id: ModelID) async throws {}
    func registerLocalModel(at directory: URL) async throws {}
    func remove(_ id: ModelID) async throws {}

    func waitUntilInstallStarts() async {
        while !installStarted {
            await Task.yield()
        }
    }

    func finishInstall() {
        installContinuation?.resume()
        installContinuation = nil
    }
}

private actor ManagerTestSession: MLXModelSession {
    private let failingDirectoryNames: Set<String>
    private var loadedDirectory: URL?
    private var synthesisStarted = false
    private var blockedContinuation: CheckedContinuation<Void, Never>?
    private var requests: [SpeechRequest] = []
    private var loads = 0

    init(failingDirectoryNames: Set<String> = []) {
        self.failingDirectoryNames = failingDirectoryNames
    }

    func load(from directory: URL, profile: MLXRuntimeProfile) async throws {
        loads += 1
        if failingDirectoryNames.contains(directory.lastPathComponent) {
            throw TestFailure(description: "fixture load failed")
        }
        loadedDirectory = directory
    }

    func synthesize(_ request: SpeechRequest) async throws -> AudioClip {
        requests.append(request)
        if request.input == "hold" {
            synthesisStarted = true
            await withCheckedContinuation { continuation in
                blockedContinuation = continuation
            }
        }
        return AudioClip(data: Data([0x01]), format: request.format)
    }

    func unload() async { loadedDirectory = nil }

    func waitUntilSynthesisStarts() async {
        while !synthesisStarted {
            await Task.yield()
        }
    }

    func unblock() {
        blockedContinuation?.resume()
        blockedContinuation = nil
    }

    func loadedName() -> String? { loadedDirectory?.lastPathComponent }
    func loadCount() -> Int { loads }
    func lastRequest() -> SpeechRequest? { requests.last }
}

func modelManagerTests() -> [TestCase] {
    [
        TestCase(name: "model manager carries the rendered voice identity across a preference change") {
            let fixture = try ModelManagerFixture()
            defer { fixture.remove() }
            await fixture.manager.warmConfiguredModel()
            let request = SpeechRequest(input: "hold", voice: nil, languageCode: nil, speed: 1, format: .wav)
            let manager = fixture.manager
            let speech = Task { try await manager.synthesizeForReplay(request) }
            await fixture.session.waitUntilSynthesisStarts()
            try await fixture.manager.updatePreferences(ModelPreference(
                modelID: .kokoro, voiceID: "am_michael", languageCode: "en", synthesisSpeed: 1
            ))
            let nextKey = try await fixture.manager.replayKey(for: request)
            await fixture.session.unblock()
            let result = try await speech.value
            try expectEqual(result.key?.request.voice, "af_heart", "rendered voice retained in identity")
            try expectEqual(nextKey?.request.voice, "am_michael", "next request uses new voice")
            try expect(result.key != nextKey, "old audio must not satisfy the new preference")
        },
        TestCase(name: "model manager replay identity resolves preferences and changes after a model reload") {
            let fixture = try ModelManagerFixture()
            defer { fixture.remove() }
            await fixture.manager.warmConfiguredModel()
            let request = SpeechRequest(input: "hello", voice: nil, languageCode: nil, speed: 1, format: .wav)
            let original = try await fixture.manager.replayKey(for: request)
            try expect(original?.request.voice != nil, "default voice resolved into the key")
            try expect(original?.request.languageCode != nil, "default language resolved into the key")
            try await fixture.manager.updatePreferences(ModelPreference(
                modelID: .kokoro, voiceID: "am_michael", languageCode: "en", synthesisSpeed: 1
            ))
            let changedVoice = try await fixture.manager.replayKey(for: request)
            try expect(original != changedVoice, "same text with changed defaults misses the cache")
            try await fixture.manager.activate(.fixture)
            try await fixture.manager.activate(.kokoro)
            let reloaded = try await fixture.manager.replayKey(for: request)
            try expect(changedVoice?.modelGeneration != reloaded?.modelGeneration, "reloaded weights invalidate old audio")
        },
        TestCase(name: "model manager warms the saved active model") {
            let fixture = try ModelManagerFixture()
            defer { fixture.remove() }

            await fixture.manager.warmConfiguredModel()

            let snapshot = await fixture.manager.snapshot()
            let loadedName = await fixture.session.loadedName()
            let warmRequest = await fixture.session.lastRequest()
            try expectEqual(snapshot.activeModelID, .kokoro, "active model")
            try expectEqual(snapshot.runtimeState, .ready(.kokoro), "runtime state")
            try expectEqual(loadedName, "Kokoro", "loaded directory")
            try expectEqual(warmRequest?.format, .pcm, "warm-up format")
        },
        TestCase(name: "model manager keeps the loaded model when the target is missing") {
            let fixture = try ModelManagerFixture(fixtureInstalled: false)
            defer { fixture.remove() }
            await fixture.manager.warmConfiguredModel()

            do {
                try await fixture.manager.activate(.fixture)
                throw TestFailure(description: "activation should fail")
            } catch is ModelManagerError {}

            let snapshot = await fixture.manager.snapshot()
            let loadCount = await fixture.session.loadCount()
            try expectEqual(snapshot.runtimeState, .ready(.kokoro), "runtime state")
            try expectEqual(snapshot.operation, .idle, "operation")
            try expectEqual(loadCount, 1, "the prior model must not be reloaded")
        },
        TestCase(name: "model manager synthesizes while another model installs") {
            let fixture = try ModelManagerFixture(holdsInstall: true)
            defer { fixture.remove() }
            await fixture.manager.warmConfiguredModel()
            let manager = fixture.manager
            let install = Task { try await manager.install(.fixture) }
            await fixture.library.waitUntilInstallStarts()

            let clip = try await fixture.manager.synthesize(
                SpeechRequest(
                    input: "hello",
                    voice: nil,
                    languageCode: nil,
                    speed: 1,
                    format: .wav
                )
            )
            do {
                try await fixture.manager.activate(.fixture)
                throw TestFailure(description: "activation should wait for the install")
            } catch let error as ModelManagerError {
                try expectEqual(error, .operationInProgress, "manager error")
            }

            await fixture.library.finishInstall()
            try await install.value
            try expectEqual(clip.format, .wav, "clip format")
        },
        TestCase(name: "model manager restores the prior model after failed activation") {
            let fixture = try ModelManagerFixture(failingDirectoryNames: ["Fixture"])
            defer { fixture.remove() }
            await fixture.manager.warmConfiguredModel()

            do {
                try await fixture.manager.activate(.fixture)
                throw TestFailure(description: "activation should fail")
            } catch is ModelManagerError {}

            let snapshot = await fixture.manager.snapshot()
            let loadedName = await fixture.session.loadedName()
            try expectEqual(snapshot.activeModelID, .kokoro, "restored active model")
            try expectEqual(snapshot.runtimeState, .ready(.kokoro), "restored runtime")
            try expectEqual(loadedName, "Kokoro", "restored session")
        },
        TestCase(name: "model manager rejects activation during direct synthesis") {
            let fixture = try ModelManagerFixture()
            defer { fixture.remove() }
            await fixture.manager.warmConfiguredModel()
            let manager = fixture.manager
            let speech = Task {
                try await manager.synthesize(
                    SpeechRequest(
                        input: "hold",
                        voice: nil,
                        languageCode: nil,
                        speed: 1,
                        format: .wav
                    )
                )
            }
            await fixture.session.waitUntilSynthesisStarts()

            do {
                try await fixture.manager.activate(.fixture)
                throw TestFailure(description: "activation should be blocked")
            } catch let error as ModelManagerError {
                try expectEqual(error, .speechActive, "manager error")
            }

            await fixture.session.unblock()
            _ = try await speech.value
        },
        TestCase(name: "model manager restores per-model preferences") {
            let fixture = try ModelManagerFixture()
            defer { fixture.remove() }
            await fixture.manager.warmConfiguredModel()
            let preference = ModelPreference(
                modelID: .fixture,
                voiceID: nil,
                languageCode: nil,
                synthesisSpeed: 1.25
            )

            try await fixture.manager.updatePreferences(preference)
            try await fixture.manager.activate(.fixture)

            let snapshot = await fixture.manager.snapshot()
            try expectEqual(snapshot.activePreferences, preference, "active preferences")
        },
        TestCase(name: "model manager repairs a removed saved voice") {
            let fixture = try ModelManagerFixture(savedVoiceID: "removed_voice")
            defer { fixture.remove() }

            await fixture.manager.warmConfiguredModel()

            let snapshot = await fixture.manager.snapshot()
            let request = await fixture.session.lastRequest()
            try expectEqual(
                snapshot.activePreferences?.voiceID,
                CuratedModelDefinition.kokoro.defaultVoiceID,
                "repaired preference"
            )
            try expectEqual(
                request?.voice,
                CuratedModelDefinition.kokoro.defaultVoiceID,
                "warm-up voice"
            )
        },
        TestCase(name: "model manager gives local Qwen the standard curated controls") {
            let fixture = try ModelManagerFixture(localRuntime: .qwen3CustomVoice)
            defer { fixture.remove() }

            await fixture.manager.warmConfiguredModel()

            let snapshot = await fixture.manager.snapshot()
            let request = await fixture.session.lastRequest()
            let local = snapshot.models.first { $0.id == .local }
            try expectEqual(snapshot.activeModelID, .local, "active local model")
            try expectEqual(request?.voice, "Ryan", "local Qwen voice")
            try expectEqual(request?.languageCode, "English", "local Qwen language")
            try expectEqual(local?.languages.map(\.code), ["en", "fr"], "local languages")
        },
        TestCase(name: "model manager rejects a voice outside the active model's catalog") {
            let fixture = try ModelManagerFixture()
            defer { fixture.remove() }
            await fixture.manager.warmConfiguredModel()

            do {
                _ = try await fixture.manager.synthesize(
                    SpeechRequest(
                        input: "hello",
                        voice: "../../../../etc/passwd",
                        languageCode: nil,
                        speed: 1,
                        format: .wav
                    )
                )
                throw TestFailure(description: "traversal-style voice must be rejected")
            } catch let error as ModelManagerError {
                try expectEqual(error, .invalidVoice("../../../../etc/passwd"), "rejected voice")
            }
        },
        TestCase(name: "model manager rejects a language outside the active model's catalog") {
            let fixture = try ModelManagerFixture()
            defer { fixture.remove() }
            await fixture.manager.warmConfiguredModel()

            do {
                _ = try await fixture.manager.replayKey(
                    for: SpeechRequest(input: "hello", voice: nil, languageCode: "xx", speed: 1, format: .wav)
                )
                throw TestFailure(description: "an unknown language code must be rejected")
            } catch let error as ModelManagerError {
                try expectEqual(error, .invalidLanguage("xx"), "rejected language")
            }
        },
        TestCase(name: "model manager rejects any language for a local model with no catalog") {
            let fixture = try ModelManagerFixture(localRuntime: .kokoro)
            defer { fixture.remove() }
            await fixture.manager.warmConfiguredModel()

            do {
                _ = try await fixture.manager.replayKey(
                    for: SpeechRequest(input: "hello", voice: nil, languageCode: "zz", speed: 1, format: .wav)
                )
                throw TestFailure(description: "local Kokoro must reject a language it cannot check")
            } catch let error as ModelManagerError {
                try expectEqual(error, .invalidLanguage("zz"), "rejected language")
            }
        },
        TestCase(name: "model manager rejects a catalog language that is not installed") {
            guard let missing = CuratedModelDefinition.kokoro.languages.first?.code else {
                throw TestFailure(description: "the Kokoro catalog lists no language")
            }
            let fixture = try ModelManagerFixture(uninstalledLanguages: [missing])
            defer { fixture.remove() }
            await fixture.manager.warmConfiguredModel()

            do {
                _ = try await fixture.manager.replayKey(
                    for: SpeechRequest(input: "hello", voice: nil, languageCode: missing, speed: 1, format: .wav)
                )
                throw TestFailure(description: "a language that is not installed must be rejected")
            } catch let error as ModelManagerError {
                try expectEqual(error, .invalidLanguage(missing), "rejected language")
            }
        },
        TestCase(name: "model manager gives local Chatterbox the standard curated controls") {
            let fixture = try ModelManagerFixture(localRuntime: .chatterboxTurbo)
            defer { fixture.remove() }

            await fixture.manager.warmConfiguredModel()

            let snapshot = await fixture.manager.snapshot()
            let request = await fixture.session.lastRequest()
            let local = snapshot.models.first { $0.id == .local }
            try expectEqual(snapshot.activeModelID, .local, "active local model")
            try expectEqual(request?.voice, "", "local Chatterbox voice")
            try expectEqual(request?.languageCode, "", "local Chatterbox language")
            try expectEqual(local?.languages.map(\.code), ["en"], "local languages")
        },
        TestCase(name: "model manager pins Qwen runtime language and voice across streamed chunks") {
            let fixture = try ModelManagerFixture(localRuntime: .qwen3CustomVoice)
            defer { fixture.remove() }

            await fixture.manager.warmConfiguredModel()
            try await fixture.manager.updatePreferences(
                ModelPreference(
                    modelID: .local,
                    voiceID: "serena",
                    languageCode: "fr",
                    synthesisSpeed: 1
                )
            )
            let pinned = try await fixture.manager.beginSpeechGeneration(
                for: SpeechRequest(input: "First.", voice: nil, languageCode: nil, speed: 1, format: .pcm)
            )
            _ = try await fixture.manager.synthesize("First.", using: pinned)
            let firstRequest = await fixture.session.lastRequest()

            // Mid-stream preference change must not alter pinned runtime values.
            try await fixture.manager.updatePreferences(
                ModelPreference(
                    modelID: .local,
                    voiceID: "aiden",
                    languageCode: "en",
                    synthesisSpeed: 1
                )
            )
            _ = try await fixture.manager.synthesize("Second.", using: pinned)
            let secondRequest = await fixture.session.lastRequest()
            await fixture.manager.endSpeechGeneration()

            try expectEqual(firstRequest?.voice, "Serena", "first chunk runtime voice")
            try expectEqual(firstRequest?.languageCode, "French", "first chunk mapped Qwen runtime language")
            try expectEqual(secondRequest?.voice, "Serena", "second chunk stays pinned to Serena")
            try expectEqual(secondRequest?.languageCode, "French", "second chunk stays pinned to French")
        },
    ]
}

private final class ModelManagerFixture {
    let rootURL: URL
    let library: ManagerTestLibrary
    let session: ManagerTestSession
    let manager: ModelManager

    init(
        failingDirectoryNames: Set<String> = [],
        savedVoiceID: String? = nil,
        localRuntime: MLXRuntimeProfile? = nil,
        uninstalledLanguages: Set<String> = [],
        fixtureInstalled: Bool = true,
        holdsInstall: Bool = false
    ) throws {
        rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let kokoroURL = rootURL.appendingPathComponent("Kokoro", isDirectory: true)
        let fixtureURL = rootURL.appendingPathComponent("Fixture", isDirectory: true)
        let localURL = rootURL.appendingPathComponent("Local", isDirectory: true)
        try FileManager.default.createDirectory(at: kokoroURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fixtureURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: localURL, withIntermediateDirectories: true)
        let fixtureModel = CuratedModelDefinition(
            id: .fixture,
            displayName: "Fixture",
            repository: "example/fixture",
            revision: "revision-1",
            distribution: .downloadable,
            runtimeProfile: .kokoro,
            downloadSize: 1,
            requiredAssets: [],
            languages: [],
            defaultVoiceID: nil,
            defaultLanguageCode: nil,
            defaultSynthesisSpeed: 1
        )
        let catalog = try CuratedModelCatalog(models: [.kokoro, fixtureModel])
        var locations: [ModelID: ModelLocation] = [.kokoro: .bundled(kokoroURL)]
        if fixtureInstalled {
            locations[.fixture] = .managed(fixtureURL)
        }
        var profiles: [ModelID: MLXRuntimeProfile] = [
            .kokoro: .kokoro,
            .fixture: .kokoro,
        ]
        if let localRuntime {
            locations[.local] = .local(localURL)
            profiles[.local] = localRuntime
        }
        let testLibrary = ManagerTestLibrary(
            locations: locations,
            profiles: profiles,
            uninstalledLanguages: uninstalledLanguages,
            holdsInstall: holdsInstall
        )
        library = testLibrary
        let modelSession = ManagerTestSession(failingDirectoryNames: failingDirectoryNames)
        session = modelSession
        let configurationURL = rootURL.appendingPathComponent("config.json")
        var configuration = AppConfiguration.default(modelDirectory: rootURL)
        if localRuntime != nil {
            configuration.activeModelID = .local
        }
        if let savedVoiceID {
            configuration.setPreferences(
                ModelPreference(
                    modelID: .kokoro,
                    voiceID: savedVoiceID,
                    languageCode: "en",
                    synthesisSpeed: 1
                )
            )
        }
        try AppConfigurationStore().save(configuration, at: configurationURL)
        manager = ModelManager(
            catalog: catalog,
            library: testLibrary,
            session: modelSession,
            activityGate: ReadBackActivityGate(),
            configuration: configuration,
            configurationURL: configurationURL
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }
}

private extension ModelID {
    static let fixture = ModelID(rawValue: "fixture")
}
