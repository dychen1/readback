import Foundation

final class LanguageResourceStagingGate: @unchecked Sendable {
    private let lock = NSLock()
    private var staged = false

    func stageIfNeeded(_ body: () throws -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !staged else { return }
        try body()
        staged = true
    }

    func reset() {
        lock.lock()
        staged = false
        lock.unlock()
    }
}

struct LanguageResourceStager: @unchecked Sendable {
    let roots: [URL]
    let cacheRootURL: URL
    private let fileManager: FileManager

    init(
        roots: [URL],
        cacheRootURL: URL = Self.defaultCacheRoot(),
        fileManager: FileManager = .default
    ) {
        self.roots = roots.map(\.standardizedFileURL)
        self.cacheRootURL = cacheRootURL.standardizedFileURL
        self.fileManager = fileManager
    }

    func stage() throws {
        let englishTarget = cacheRootURL
            .appendingPathComponent("mlx-audio", isDirectory: true)
            .appendingPathComponent("beshkenadze_kitten-tts-g2p", isDirectory: true)
        let lexiconTarget = cacheRootURL
            .appendingPathComponent("mlx-audio", isDirectory: true)
            .appendingPathComponent("beshkenadze_kokoro-ipa-lexicons", isDirectory: true)
        try ensureDirectory(englishTarget)
        try ensureDirectory(lexiconTarget)

        for root in roots {
            guard fileManager.fileExists(atPath: root.path) else { continue }
            let english = root.appendingPathComponent("en", isDirectory: true)
            if fileManager.fileExists(atPath: english.path),
               let files = try? fileManager.contentsOfDirectory(
                   at: english,
                   includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                   options: [.skipsHiddenFiles]
               )
            {
                for source in files where !source.hasDirectoryPath {
                    try copyIfNeeded(source, to: englishTarget.appendingPathComponent(source.lastPathComponent))
                }
            }

            guard let enumerator = fileManager.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for case let source as URL in enumerator
                where source.lastPathComponent.hasSuffix("_lexicon.tsv")
            {
                try copyIfNeeded(source, to: lexiconTarget.appendingPathComponent(source.lastPathComponent))
            }
        }

        let englishConfig = englishTarget.appendingPathComponent("config.json")
        if !fileManager.fileExists(atPath: englishConfig.path) {
            try Data("{}".utf8).write(to: englishConfig, options: .atomic)
        }
    }

    private func ensureDirectory(_ url: URL) throws {
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            return
        }
        try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
    }

    private func copyIfNeeded(_ source: URL, to destination: URL) throws {
        let sourceSize = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize
        let destinationSize = try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard sourceSize != destinationSize else { return }
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        try fileManager.copyItem(at: source, to: destination)
    }

    private static func defaultCacheRoot(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let path = environment["HF_HUB_CACHE"], !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        if let path = environment["HF_HOME"], !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
                .appendingPathComponent("hub", isDirectory: true)
        }
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent(".cache/huggingface/hub", isDirectory: true)
    }
}
