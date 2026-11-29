import Foundation

enum NeteaseAutoMixFileError: Error {
    case invalidResponse, oversized, incomplete, unsupported, busy, expired
}

/// One temporary transfer. Delegate work keeps URLSession's temporary file alive until it is moved.
@MainActor
final class NeteaseAutoMixTransfer: NSObject, URLSessionDownloadDelegate {
    private let destination: URL
    private let expectedBytes: Int64?
    private let limit: Int64
    private let access: AutoMixFileAccess
    private var session: URLSession?
    private var request: URLSessionDownloadTask?
    private var continuation: CheckedContinuation<Void, Error>?
    private var monitor: Task<Void, Never>?
    private var suspended = true
    private var cancellation: (any Error)?

    init(destination: URL, expectedBytes: Int64?, limit: Int64, access: AutoMixFileAccess) {
        self.destination = destination
        self.expectedBytes = expectedBytes
        self.limit = limit
        self.access = access
    }

    func fetch(_ url: URL, expiresAt: Date, hasHeadroom: @escaping @Sendable () async -> Bool) async throws {
        try Task.checkCancellation()
        if let expectedBytes, expectedBytes > limit { throw NeteaseAutoMixFileError.oversized }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                let config = URLSessionConfiguration.ephemeral
                config.allowsCellularAccess = true
                config.allowsExpensiveNetworkAccess = true
                config.allowsConstrainedNetworkAccess = false
                config.timeoutIntervalForRequest = 12
                config.timeoutIntervalForResource = 180
                config.httpCookieStorage = nil
                config.urlCache = nil
                let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
                self.session = session
                let task = session.downloadTask(with: url)
                task.priority = URLSessionTask.lowPriority
                request = task
                monitor = Task { [weak self] in
                    while let self, !Task.isCancelled {
                        if Date() >= expiresAt {
                            self.cancel(with: NeteaseAutoMixFileError.expired)
                            break
                        }
                        let permitted = await hasHeadroom()
                        guard !Task.isCancelled else { break }
                        self.setPermitted(permitted)
                        try? await Task.sleep(for: .milliseconds(150))
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancel(with: CancellationError()) }
        }
    }

    private func cancel(with error: any Error) {
        guard let request else { return }
        if cancellation == nil { cancellation = error }
        monitor?.cancel()
        request.cancel()
    }

    private func setPermitted(_ permitted: Bool) {
        guard let request, suspended == permitted else { return }
        suspended = !permitted
        if permitted { request.resume() } else { request.suspend() }
    }

    private func finish(_ result: Result<Void, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        monitor?.cancel()
        monitor = nil
        request = nil
        session?.invalidateAndCancel()
        session = nil
        continuation.resume(with: cancellation.map { .failure($0) } ?? result)
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        guard totalBytesWritten > limit || totalBytesExpectedToWrite > limit else { return }
        Task { @MainActor in self.cancel(with: NeteaseAutoMixFileError.oversized) }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        let result = Result {
            guard let response = downloadTask.response as? HTTPURLResponse else { throw NeteaseAutoMixFileError.invalidResponse }
            if response.statusCode == 403 || response.statusCode == 410 { throw NeteaseAutoMixFileError.expired }
            guard response.statusCode == 200, response.value(forHTTPHeaderField: "Content-Range") == nil else {
                throw NeteaseAutoMixFileError.invalidResponse
            }
            let bytes = try location.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init) ?? 0
            guard bytes > 0, bytes <= limit else { throw NeteaseAutoMixFileError.oversized }
            let declaredSize = expectedBytes ?? response.expectedContentLength
            guard declaredSize <= 0 || declaredSize == bytes else { throw NeteaseAutoMixFileError.incomplete }
            try access.whileValid { try FileManager.default.moveItem(at: location, to: destination) }
        }
        Task { @MainActor in
            if self.continuation == nil {
                if case .success = result { try? FileManager.default.removeItem(at: self.destination) }
            } else {
                self.finish(result)
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        Task { @MainActor in self.finish(.failure(error)) }
    }
}
