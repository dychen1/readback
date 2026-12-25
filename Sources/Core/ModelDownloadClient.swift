import Foundation

public struct ModelDownloadProgress: Equatable, Sendable {
    public let bytesReceived: Int64
    public let totalBytes: Int64

    public init(bytesReceived: Int64, totalBytes: Int64) {
        self.bytesReceived = bytesReceived
        self.totalBytes = totalBytes
    }
}

public protocol ModelAssetDownloading: Sendable {
    func download(
        from source: URL,
        to destination: URL,
        progress: @escaping @Sendable (ModelDownloadProgress) async -> Void
    ) async throws
    func cancel() async
}

public extension ModelAssetDownloading {
    func download(from source: URL, to destination: URL) async throws {
        try await download(from: source, to: destination) { _ in }
    }

    func cancel() async {}
}

public enum ModelDownloadClientError: Error, Equatable, Sendable {
    case invalidResponse(Int)
}

/// Downloads model assets through one shared `URLSession`, so connections and
/// TLS sessions are reused across files and several downloads can run at once.
public actor URLSessionModelAssetDownloader: ModelAssetDownloading {
    private let router: ModelDownloadRouter
    private let session: URLSession

    public init(
        configuration: URLSessionConfiguration = .default,
        fileManager: FileManager = .default
    ) {
        let router = ModelDownloadRouter(fileManager: fileManager)
        self.router = router
        session = URLSession(configuration: configuration, delegate: router, delegateQueue: nil)
    }

    public init(session: URLSession, fileManager: FileManager = .default) {
        let router = ModelDownloadRouter(fileManager: fileManager)
        self.router = router
        self.session = URLSession(
            configuration: session.configuration,
            delegate: router,
            delegateQueue: nil
        )
    }

    deinit {
        // A session keeps its delegate alive until it is invalidated.
        session.finishTasksAndInvalidate()
    }

    /// Where an interrupted download of `destination` keeps the data it needs
    /// to continue mid-file on the next attempt.
    public static func resumeDataURL(for destination: URL) -> URL {
        destination.appendingPathExtension("resume")
    }

    public func download(
        from source: URL,
        to destination: URL,
        progress: @escaping @Sendable (ModelDownloadProgress) async -> Void
    ) async throws {
        if let resumeData = try router.takeResumeData(for: destination) {
            do {
                try await run(
                    session.downloadTask(withResumeData: resumeData),
                    to: destination,
                    progress: progress
                )
                return
            } catch {
                // A cancelled attempt, or one that left new resume data, can
                // still continue later. Any other failure means the resume
                // data was unusable, so the file starts again from zero.
                guard !Self.isCancellation(error),
                      !router.hasResumeData(for: destination)
                else { throw error }
            }
        }
        try await run(session.downloadTask(with: source), to: destination, progress: progress)
    }

    public func cancel() async {
        router.cancelAll()
    }

    private func run(
        _ task: URLSessionDownloadTask,
        to destination: URL,
        progress: @escaping @Sendable (ModelDownloadProgress) async -> Void
    ) async throws {
        // One consumer keeps progress in order. The one-value buffer drops
        // stale values, so a slow handler never builds up a queue.
        let (updates, updatesContinuation) = AsyncStream<ModelDownloadProgress>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        let delivery = Task {
            for await update in updates {
                await progress(update)
            }
        }
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation {
                    (continuation: CheckedContinuation<Void, Error>) in
                    router.start(
                        task,
                        to: destination,
                        progress: updatesContinuation,
                        continuation: continuation
                    )
                    // The cancellation handler does nothing for a download
                    // that is not registered yet, so check again here.
                    if Task.isCancelled {
                        router.cancel(taskIdentifier: task.taskIdentifier)
                    }
                }
            } onCancel: { [router] in
                router.cancel(taskIdentifier: task.taskIdentifier)
            }
        } catch {
            await delivery.value
            throw error
        }
        await delivery.value
    }

    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }
}

/// The single delegate of the shared session. It routes each callback to its
/// download by task identifier. The lock guards `downloads` and the mutable
/// fields of each entry.
private final class ModelDownloadRouter: NSObject,
    URLSessionDownloadDelegate,
    @unchecked Sendable
{
    private final class ActiveDownload {
        let task: URLSessionDownloadTask
        let destination: URL
        let progress: AsyncStream<ModelDownloadProgress>.Continuation
        let continuation: CheckedContinuation<Void, Error>
        var completionError: Error?
        var lastProgressInstant: ContinuousClock.Instant?
        var lastProgressPercent: Int64 = -1

        init(
            task: URLSessionDownloadTask,
            destination: URL,
            progress: AsyncStream<ModelDownloadProgress>.Continuation,
            continuation: CheckedContinuation<Void, Error>
        ) {
            self.task = task
            self.destination = destination
            self.progress = progress
            self.continuation = continuation
        }
    }

    // 100 ms keeps a progress bar smooth without waking the handler for every
    // network chunk.
    private static let progressInterval: Duration = .milliseconds(100)

    private let fileManager: FileManager
    private let lock = NSLock()
    private var downloads: [Int: ActiveDownload] = [:]

    init(fileManager: FileManager) {
        self.fileManager = fileManager
    }

    /// Returns the resume data left by an interrupted download and removes it,
    /// so a failed resume cannot be tried twice.
    func takeResumeData(for destination: URL) throws -> Data? {
        try fileManager.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let url = URLSessionModelAssetDownloader.resumeDataURL(for: destination)
        guard let data = try? Data(contentsOf: url) else { return nil }
        try? fileManager.removeItem(at: url)
        return data
    }

    func hasResumeData(for destination: URL) -> Bool {
        fileManager.fileExists(
            atPath: URLSessionModelAssetDownloader.resumeDataURL(for: destination).path
        )
    }

    func start(
        _ task: URLSessionDownloadTask,
        to destination: URL,
        progress: AsyncStream<ModelDownloadProgress>.Continuation,
        continuation: CheckedContinuation<Void, Error>
    ) {
        let download = ActiveDownload(
            task: task,
            destination: destination,
            progress: progress,
            continuation: continuation
        )
        // Registering and resuming under one lock means a registered task has
        // always started, and no delegate callback can arrive before it is
        // registered.
        lock.withLock {
            downloads[task.taskIdentifier] = download
            task.resume()
        }
    }

    func cancel(taskIdentifier: Int) {
        let task = lock.withLock { downloads[taskIdentifier]?.task }
        task?.cancel(byProducingResumeData: { _ in })
    }

    func cancelAll() {
        let tasks = lock.withLock { downloads.values.map(\.task) }
        for task in tasks {
            // The resume data arrives in the completion callback's error.
            task.cancel(byProducingResumeData: { _ in })
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        lock.withLock {
            guard let download = downloads[downloadTask.taskIdentifier] else { return }
            let now = ContinuousClock.now
            let percent = totalBytesExpectedToWrite > 0
                ? totalBytesWritten * 100 / totalBytesExpectedToWrite
                : -1
            let isComplete = totalBytesWritten == totalBytesExpectedToWrite
            let isDue = download.lastProgressInstant.map {
                $0.duration(to: now) >= Self.progressInterval
            } ?? true
            guard isComplete || isDue || percent != download.lastProgressPercent else { return }
            download.lastProgressInstant = now
            download.lastProgressPercent = percent
            download.progress.yield(
                ModelDownloadProgress(
                    bytesReceived: totalBytesWritten,
                    totalBytes: totalBytesExpectedToWrite
                )
            )
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let download = lock.withLock({ downloads[downloadTask.taskIdentifier] }) else {
            return
        }
        // The temporary file is deleted when this callback returns, so it is
        // moved here, outside the lock.
        let error = publish(location, to: download.destination, response: downloadTask.response)
        lock.withLock { download.completionError = error }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let download = lock.withLock({ downloads.removeValue(forKey: task.taskIdentifier) })
        else { return }
        if let resumeData = (error as NSError?)?
            .userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        {
            try? resumeData.write(
                to: URLSessionModelAssetDownloader.resumeDataURL(for: download.destination),
                options: .atomic
            )
        }
        download.progress.finish()
        if let error = error ?? download.completionError {
            download.continuation.resume(throwing: error)
        } else {
            download.continuation.resume()
        }
    }

    private func publish(_ location: URL, to destination: URL, response: URLResponse?) -> Error? {
        guard let response = response as? HTTPURLResponse,
              (200..<300).contains(response.statusCode)
        else {
            return ModelDownloadClientError.invalidResponse(
                (response as? HTTPURLResponse)?.statusCode ?? 0
            )
        }
        do {
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            try fileManager.moveItem(at: location, to: destination)
            return nil
        } catch {
            return error
        }
    }
}
