import Foundation
import ReadBackCore

/// An atomic write replaces the file, so an unchanged file number proves that
/// the file was not written again.
private func fileNumber(of url: URL) throws -> UInt64 {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    guard let number = attributes[.systemFileNumber] as? NSNumber else {
        throw TestFailure(description: "missing file number for \(url.path)")
    }
    return number.uint64Value
}

func runtimePathsTests() -> [TestCase] {
    [
        TestCase(name: "development app bundle finds the repository model directory") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent("dist/ReadBack.app"),
                withIntermediateDirectories: true
            )
            try Data().write(to: root.appendingPathComponent("Package.swift"))

            let paths = RuntimePaths.resolve(
                environment: [:],
                currentDirectory: URL(fileURLWithPath: "/"),
                bundleURL: root.appendingPathComponent("dist/ReadBack.app")
            )

            try expectEqual(
                paths.modelsDirectory,
                root.appendingPathComponent("models", isDirectory: true).standardizedFileURL,
                "development model directory"
            )
        },
        TestCase(name: "installed app uses Application Support for models") {
            let paths = RuntimePaths.resolve(
                environment: [:],
                currentDirectory: URL(fileURLWithPath: "/"),
                bundleURL: URL(fileURLWithPath: "/Applications/ReadBack.app")
            )
            try expect(
                paths.modelsDirectory.path.hasSuffix(
                    "/Library/Application Support/ReadBack/models"
                ),
                "installed model directory"
            )
            try expect(
                paths.historyFile.path.hasSuffix(
                    "/Library/Application Support/ReadBack/history.sqlite"
                ),
                "history database"
            )
        },
        TestCase(name: "configuration migrates from the old app support directory") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let oldSupport = root.appendingPathComponent("ReadBackVoice", isDirectory: true)
            let newSupport = root.appendingPathComponent("ReadBack", isDirectory: true)
            let models = root.appendingPathComponent("models", isDirectory: true)
            let oldConfigurationFile = oldSupport.appendingPathComponent("config.json")
            let newConfigurationFile = newSupport.appendingPathComponent("config.json")
            var saved = AppConfiguration.default(modelDirectory: models)
            saved.setPlaybackRate(1.75)
            try AppConfigurationStore().save(saved, at: oldConfigurationFile)

            let loaded = try AppConfigurationStore().loadOrCreate(
                at: newConfigurationFile,
                modelsDirectory: models
            )

            try expectEqual(loaded.playbackRate, 1.75, "migrated playback rate")
            try expect(
                FileManager.default.fileExists(atPath: newConfigurationFile.path),
                "new configuration file exists"
            )
        },
        TestCase(name: "loading an unchanged configuration does not rewrite it") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appendingPathComponent("config.json")
            let store = AppConfigurationStore()
            _ = try store.loadOrCreate(
                at: file,
                modelsDirectory: root.appendingPathComponent("models", isDirectory: true)
            )
            let created = try fileNumber(of: file)

            _ = try store.loadOrCreate(
                at: file,
                modelsDirectory: root.appendingPathComponent("moved-models", isDirectory: true)
            )

            let reloaded = try fileNumber(of: file)
            try expectEqual(reloaded, created, "configuration file identity")
        },
        TestCase(name: "loading a version 1 configuration rewrites it as the current version") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let file = root.appendingPathComponent("config.json")
            try Data(#"{"publicHost":"127.0.0.1","publicPort":51280,"defaultVoice":"bf_emma"}"#.utf8)
                .write(to: file)

            let loaded = try AppConfigurationStore().loadOrCreate(
                at: file,
                modelsDirectory: root.appendingPathComponent("models", isDirectory: true)
            )

            let stored = try JSONSerialization.jsonObject(with: Data(contentsOf: file))
                as? [String: Any]
            try expectEqual(loaded.defaultVoice, "bf_emma", "migrated voice")
            try expectEqual(
                stored?["schemaVersion"] as? Int,
                AppConfiguration.currentSchemaVersion,
                "stored schema version"
            )
        },
    ]
}
