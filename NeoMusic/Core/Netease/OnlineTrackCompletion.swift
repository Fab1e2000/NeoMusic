import Foundation

/// One playback resource owns one completion, including decoder restarts. Only
/// the player owns network I/O. Cancelling a consumer never cancels playback.
@MainActor
final class OnlineTrackCompletion {
    enum Failure: Error { case incomplete, timeout }

    private var result: Result<AutoMixFileLease, Error>?
    private var waiters: [UUID: CheckedContinuation<AutoMixFileLease, Error>] = [:]

    private let pin: @MainActor (URL, OnlineTrackCompletion) -> Void

    init(pin: @escaping @MainActor (URL, OnlineTrackCompletion) -> Void) {
        self.pin = pin
    }

    func publish(_ validatedFile: URL) {
        guard result == nil else { return }
        pin(validatedFile, self)
    }

    func finish(_ value: Result<AutoMixFileLease, Error>) {
        guard result == nil else { return }
        result = value
        let pending = waiters.values
        waiters.removeAll()
        for waiter in pending { waiter.resume(with: value) }
    }

    func wait(timeout: Duration = .seconds(60)) async throws -> AutoMixFileLease {
        try Task.checkCancellation()
        if let result { return try result.get() }
        let id = UUID()
        let timer = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            self?.waiters.removeValue(forKey: id)?.resume(throwing: Failure.timeout)
        }
        defer { timer.cancel() }
        let lease = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiters[id] = $0 }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
            }
        }
        try Task.checkCancellation()
        return lease
    }
}
