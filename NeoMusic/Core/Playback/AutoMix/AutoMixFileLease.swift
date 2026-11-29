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
    let acquire: @Sendable (@escaping @Sendable () async -> Bool) async throws -> AutoMixFileLease
}
