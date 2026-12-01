import Foundation

/// A session can revoke all of its files before the account's cache is removed.
final class AutoMixFileAccess: @unchecked Sendable {
    private let lock = NSLock()
    private var valid = true

    var isValid: Bool { lock.withLock { valid } }

    func invalidate() { lock.withLock { valid = false } }

    func whileValid<T>(_ operation: () throws -> T) throws -> T {
        try lock.withLock {
            guard valid else { throw CancellationError() }
            return try operation()
        }
    }
}

final class AutoMixFileLease: Sendable {
    let url: URL
    let version: String
    let analysisDirectory: URL
    let access: AutoMixFileAccess
    private let release: @Sendable () -> Void

    init(url: URL, version: String, analysisDirectory: URL, access: AutoMixFileAccess,
         release: @escaping @Sendable () -> Void) {
        self.url = url
        self.version = version
        self.analysisDirectory = analysisDirectory
        self.access = access
        self.release = release
    }

    deinit { release() }
}

struct AutoMixRemoteSource: Sendable {
    let version: String?
    let acquire: @Sendable (AutoMixTransferGate) async throws -> AutoMixFileLease
}

/// The audio backend publishes permission when its existing playback monitor
/// detects a change. Each plan owns one gate for both of its audio sources.
@PlaybackAudioActor
final class AutoMixTransferGate {
    private(set) var isAllowed: Bool
    private var finished = false
    private var observers: [UUID: AsyncStream<Bool>.Continuation] = [:]

    nonisolated init(initial: Bool = false) {
        isAllowed = initial
    }

    func states() -> AsyncStream<Bool> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingNewest(1))
        guard !finished else {
            continuation.finish()
            return stream
        }
        continuation.onTermination = { [weak self] _ in
            Task { @PlaybackAudioActor in self?.observers.removeValue(forKey: id) }
        }
        observers[id] = continuation
        continuation.yield(isAllowed)
        return stream
    }

    func setAllowed(_ allowed: Bool) {
        guard !finished, isAllowed != allowed else { return }
        isAllowed = allowed
        for observer in observers.values { observer.yield(allowed) }
    }

    func finish() {
        guard !finished else { return }
        finished = true
        isAllowed = false
        for observer in observers.values {
            observer.yield(false)
            observer.finish()
        }
        observers.removeAll()
    }
}
