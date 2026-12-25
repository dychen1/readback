public actor BackgroundModelWarmup {
    private let operation: @Sendable () async -> Void
    private var task: Task<Void, Never>?

    public init(operation: @escaping @Sendable () async -> Void) {
        self.operation = operation
    }

    public func start() {
        guard task == nil else { return }
        // The first read-back waits on this load, so it runs at user-initiated
        // priority (performance cores, unthrottled disk I/O) instead of utility.
        task = Task.detached(priority: .userInitiated) { [operation] in
            await Task.yield()
            guard !Task.isCancelled else { return }
            await operation()
        }
    }

    public func cancel() async {
        task?.cancel()
        await task?.value
        task = nil
    }
}
