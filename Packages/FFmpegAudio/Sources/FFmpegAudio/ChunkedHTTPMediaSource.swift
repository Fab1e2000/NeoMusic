import CFFmpegAudio
import Foundation
import os

public struct StreamCacheConfiguration: Sendable {
    /// Temporary file path where partial chunks are written while streaming.
    /// If `nil` (and `makePartialFileURL` is `nil`), chunks are kept only in a bounded in-memory buffer.
    public let partialFileURL: URL?
    /// Allocates a fresh unique `.part` URL on every stream open so concurrent or re-opened streams
    /// never truncate an existing `.part` file currently being hashed/committed.
    public let makePartialFileURL: (@Sendable () -> URL)?
    /// Whether the single streaming connection should keep prefetching ahead
    /// of the playhead to cache the entire track on disk.
    public let prefetchFullTrack: Bool
    /// Optional expected total size in bytes (from API metadata).
    public let expectedByteCount: Int64?
    /// Called once when all bytes `0..<totalLength` have been written and `fsync`ed to the partial file.
    public let onComplete: (@Sendable (URL, Int64) -> Void)?

    public init(
        partialFileURL: URL? = nil,
        makePartialFileURL: (@Sendable () -> URL)? = nil,
        prefetchFullTrack: Bool = false,
        expectedByteCount: Int64? = nil,
        onComplete: (@Sendable (URL, Int64) -> Void)? = nil
    ) {
        self.partialFileURL = partialFileURL
        self.makePartialFileURL = makePartialFileURL
        self.prefetchFullTrack = prefetchFullTrack
        self.expectedByteCount = expectedByteCount
        self.onComplete = onComplete
    }
}

/// Single-channel HTTP Range media source with sparse disk (or bounded memory) chunk caching
/// designed for FFmpeg's custom `AVIOContext`.
final class ChunkedHTTPMediaSource: NSObject, @unchecked Sendable {
    static let defaultReadWaitTimeout: TimeInterval = 35
    private static let cellularChunkBytes: Int64 = 1536 * 1024       // 1.5 MB per bounded Range request
    private static let cellularPrefetchLowWater: Int64 = 1024 * 1024 // Trigger next chunk with >= 1 MB ahead
    private static let contiguousWaitWindow: Int64 = 256 * 1024
    private static let maxMemoryCacheBytes: Int = 8 * 1024 * 1024
    private static let maxConsecutiveRetries: Int = 3

    private let url: URL
    private let headers: [String: String]
    private let cacheConfig: StreamCacheConfiguration
    private let readWaitTimeout: TimeInterval
    private let condition = NSCondition()
    private(set) var activePartialFileURL: URL?

    private var session: URLSession!
    private var delegateQueue: OperationQueue!

    // Protected by `condition`
    private var cursor: Int64 = 0
    private var totalLength: Int64 = -1
    private var supportsRange: Bool = true
    private var cachedRanges: [Range<Int64>] = []
    private var fd: Int32 = -1
    private var memoryChunks: [Int64: Data] = [:] // 64KB blocks when disk cache is disabled
    private var memoryHeaderPrefix = Data()
    private var activeTask: URLSessionDataTask?
    private var activeGeneration: UInt64 = 0
    private var activeTaskStart: Int64 = 0
    private var activeTaskOffset: Int64 = 0
    private var activeTaskEnd: Int64 = -1
    private var activeTaskRequestedRange = false
    private var activeTaskEnded = false
    private var consecutiveErrors = 0
    private var terminalError: Error?
    private var isInterrupted = false
    private var interruptEpoch: UInt64 = 0
    private var isClosed = false
    private var completionNotified = false

    init(
        url: URL,
        headers: [String: String] = [:],
        cacheConfig: StreamCacheConfiguration = .init(),
        readWaitTimeout: TimeInterval = ChunkedHTTPMediaSource.defaultReadWaitTimeout
    ) {
        self.url = url
        self.headers = headers
        self.cacheConfig = cacheConfig
        self.readWaitTimeout = max(0.05, readWaitTimeout)
        if let expected = cacheConfig.expectedByteCount, expected > 0 {
            self.totalLength = expected
        }
        super.init()

        let opQueue = OperationQueue()
        opQueue.name = "ffmpeg.chunked.http.delegate"
        opQueue.maxConcurrentOperationCount = 1
        opQueue.qualityOfService = .userInitiated
        self.delegateQueue = opQueue

        let config = URLSessionConfiguration.ephemeral
        config.networkServiceType = .avStreaming
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        self.session = URLSession(configuration: config, delegate: self, delegateQueue: opQueue)

        if let preferredPartial = cacheConfig.makePartialFileURL?() ?? cacheConfig.partialFileURL {
            openDiskFile(preferredURL: preferredPartial)
        }
    }

    deinit {
        close()
    }

    private func openDiskFile(preferredURL: URL) {
        let dir = preferredURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Never use O_TRUNC: if `preferredURL` already exists (e.g., an in-flight `onComplete` MD5 check
        // or another deck preloading the same track), allocate a fresh unique `<UUID>.part` file instead.
        let initial = Foundation.open(preferredURL.path, O_RDWR | O_CREAT | O_EXCL, 0o644)
        if initial >= 0 {
            self.fd = initial
            self.activePartialFileURL = preferredURL
            return
        }
        guard errno == EEXIST else { return }
        let uniqueURL = dir.appendingPathComponent(UUID().uuidString + ".part")
        let fallback = Foundation.open(uniqueURL.path, O_RDWR | O_CREAT | O_EXCL, 0o644)
        if fallback >= 0 {
            self.fd = fallback
            self.activePartialFileURL = uniqueURL
        }
    }

    func interrupt(forEpoch epoch: UInt64 = 0) {
        condition.lock()
        // Ignore stale or already-consumed interrupts for this or an older seek epoch.
        if epoch > 0 && epoch <= interruptEpoch {
            condition.unlock()
            return
        }
        isInterrupted = true
        let task = activeTask
        activeTask = nil
        activeGeneration &+= 1
        condition.broadcast()
        condition.unlock()
        task?.cancel()
    }

    func clearInterrupt(epoch: UInt64 = 0) {
        condition.lock()
        if epoch > interruptEpoch {
            interruptEpoch = epoch
        }
        if !isClosed {
            isInterrupted = false
        }
        condition.unlock()
    }

    func close() {
        condition.lock()
        guard !isClosed else {
            condition.unlock()
            return
        }
        isClosed = true
        isInterrupted = true
        let task = activeTask
        activeTask = nil
        activeGeneration &+= 1
        let fileDescriptor = fd
        fd = -1
        memoryChunks.removeAll()
        memoryHeaderPrefix.removeAll()
        let shouldDeletePartial = !completionNotified
        condition.broadcast()
        condition.unlock()

        task?.cancel()
        session?.invalidateAndCancel()
        if fileDescriptor >= 0 {
            Foundation.close(fileDescriptor)
        }
        if shouldDeletePartial, let partial = activePartialFileURL {
            try? FileManager.default.removeItem(at: partial)
        }
    }

    // MARK: - AVIO Callbacks (called on FFmpeg decoder thread)

    func read(into buffer: UnsafeMutablePointer<UInt8>, maxBytes: Int) -> Int32 {
        guard maxBytes > 0 else { return 0 }
        condition.lock()
        defer { condition.unlock() }

        var waitDeadline = Date().addingTimeInterval(readWaitTimeout)
        var lastObservedOffset = activeTaskOffset
        var lastObservedGeneration = activeGeneration

        while true {
            if isClosed || isInterrupted {
                return -1 // AVERROR_EXIT
            }
            if totalLength >= 0, cursor >= totalLength {
                return 0 // EOF
            }

            if let available = availableCachedBytes(from: cursor), available > 0 {
                let toRead = Int(min(Int64(maxBytes), available))
                let readCount = readFromStorageLocked(at: cursor, into: buffer, count: toRead)
                if readCount > 0 {
                    cursor += Int64(readCount)
                    ensurePrefetchAheadLocked()
                    return Int32(readCount)
                }
            }

            if let _ = terminalError {
                return -1
            }

            // Ensure there is an active stream covering `cursor`.
            ensureTransferCoversLocked(offset: cursor)

            // Wait for incoming data, error, EOF, or interrupt.
            if activeTaskEnded && availableCachedBytes(from: cursor) == nil {
                if totalLength >= 0, cursor >= totalLength {
                    return 0
                }
                if terminalError != nil {
                    return -1
                }
                // Task ended cleanly before filling totalLength; treat as EOF if unknown length.
                if totalLength < 0 {
                    return 0
                }
                // Retry from cursor if connection ended early, bounded by maxConsecutiveRetries when no progress is made.
                if activeTaskOffset <= activeTaskStart {
                    consecutiveErrors += 1
                    if consecutiveErrors >= Self.maxConsecutiveRetries {
                        terminalError = URLError(.cannotLoadFromNetwork)
                        return -1
                    }
                }
                startTaskLocked(from: cursor, endOffset: nil)
            }

            if activeTaskOffset != lastObservedOffset || activeGeneration != lastObservedGeneration {
                lastObservedOffset = activeTaskOffset
                lastObservedGeneration = activeGeneration
                waitDeadline = Date().addingTimeInterval(readWaitTimeout)
            }

            if !condition.wait(until: waitDeadline) {
                if availableCachedBytes(from: cursor) == nil && !isClosed && !isInterrupted && terminalError == nil && !activeTaskEnded {
                    let stalledTask = activeTask
                    activeTask = nil
                    activeGeneration &+= 1
                    activeTaskEnded = true
                    terminalError = URLError(.timedOut)
                    condition.unlock()
                    stalledTask?.cancel()
                    condition.lock()
                    return -1
                }
                waitDeadline = Date().addingTimeInterval(readWaitTimeout)
            }
        }
    }

    func seek(offset: Int64, whence: Int32) -> Int64 {
        condition.lock()
        defer { condition.unlock() }

        if isClosed || isInterrupted {
            return -1
        }

        if (whence & FF_SEEK_SIZE) != 0 {
            if totalLength < 0 {
                probeInitialMetadataLocked()
            }
            return totalLength >= 0 ? totalLength : -1
        }

        // Strip FFmpeg's AVSEEK_FORCE (0x20000) flag before switching on standard seek mode.
        let mode = whence & ~Int32(0x20000)
        let base: Int64
        switch mode {
        case FF_SEEK_SET:
            base = 0
        case FF_SEEK_CUR:
            base = cursor
        case FF_SEEK_END:
            if totalLength < 0 {
                probeInitialMetadataLocked()
            }
            guard totalLength >= 0 else { return -1 }
            base = totalLength
        default:
            return -1
        }

        let target = base + offset
        guard target >= 0 else { return -1 }
        if totalLength >= 0, target > totalLength {
            cursor = totalLength
        } else {
            cursor = target
        }
        return cursor
    }

    // MARK: - Transfer Management (must hold `condition`)

    private func probeInitialMetadataLocked() {
        if activeTask == nil && cachedRanges.isEmpty {
            startTaskLocked(from: 0, endOffset: nil)
        }
        let deadline = Date().addingTimeInterval(15)
        while totalLength < 0 && !isClosed && !isInterrupted && terminalError == nil && !activeTaskEnded {
            if !condition.wait(until: deadline) {
                break
            }
        }
    }

    private func ensureTransferCoversLocked(offset: Int64) {
        if let task = activeTask, !activeTaskEnded {
            if !supportsRange {
                // Server does not support Range requests: never cancel an in-flight sequential
                // download that is already progressing toward `offset`.
                if offset >= activeTaskStart {
                    return
                }
            } else {
                let withinEnd = (activeTaskEnd < 0) || (offset <= activeTaskEnd)
                if offset >= activeTaskStart && withinEnd && offset <= activeTaskOffset + Self.contiguousWaitWindow {
                    return
                }
            }
            // Offset jumped far away (user seek or FFmpeg binary search): cancel old task immediately.
            activeTask = nil
            activeGeneration &+= 1
            task.cancel()
        }
        startTaskLocked(from: offset, endOffset: nil)
    }

    private func ensurePrefetchAheadLocked() {
        // In non-prefetch (cellular data-saver) mode, fetch bounded 1.5 MB chunks ahead of the playhead
        // cleanly via HTTP Range keep-alive instead of calling `URLSessionDataTask.suspend()` (which causes
        // TCP Zero Window stalls/resets on cellular networks).
        guard !cacheConfig.prefetchFullTrack,
              supportsRange,
              activeTask == nil,
              !isClosed,
              !isInterrupted,
              terminalError == nil else { return }
        let ahead = availableCachedBytes(from: cursor) ?? 0
        guard ahead < Self.cellularPrefetchLowWater else { return }
        let nextOffset = cursor + ahead
        if totalLength >= 0, nextOffset >= totalLength { return }
        startTaskLocked(from: nextOffset, endOffset: nil)
    }

    private func startTaskLocked(from startOffset: Int64, endOffset: Int64?) {
        activeGeneration &+= 1
        let generation = activeGeneration
        activeTaskStart = startOffset
        activeTaskOffset = startOffset
        activeTaskRequestedRange = false
        activeTaskEnded = false
        terminalError = nil

        let resolvedEnd: Int64?
        if let endOffset {
            resolvedEnd = endOffset
        } else if !cacheConfig.prefetchFullTrack && supportsRange {
            let chunkEnd = startOffset + Self.cellularChunkBytes - 1
            resolvedEnd = totalLength > 0 ? min(totalLength - 1, chunkEnd) : chunkEnd
        } else {
            resolvedEnd = nil
        }
        activeTaskEnd = resolvedEnd ?? -1

        var request = URLRequest(url: url)
        request.networkServiceType = .avStreaming
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 30
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        for (k, v) in headers {
            request.setValue(v, forHTTPHeaderField: k)
        }
        if supportsRange {
            // Always send Range even from offset 0 so CDNs that omit Accept-Ranges on 200
            // still respond with 206 Partial Content and confirm byte-range support.
            activeTaskRequestedRange = true
            if let resolvedEnd {
                request.setValue("bytes=\(startOffset)-\(resolvedEnd)", forHTTPHeaderField: "Range")
            } else {
                request.setValue("bytes=\(startOffset)-", forHTTPHeaderField: "Range")
            }
        }

        let task = session.dataTask(with: request)
        task.taskDescription = String(generation)
        activeTask = task
        task.resume()
    }

    // MARK: - Storage & Range Tracking (must hold `condition`)

    private func availableCachedBytes(from offset: Int64) -> Int64? {
        for range in cachedRanges {
            if range.contains(offset) {
                return range.upperBound - offset
            }
            if range.lowerBound > offset {
                break
            }
        }
        return nil
    }

    private func insertCachedRangeLocked(_ newRange: Range<Int64>) {
        guard !newRange.isEmpty else { return }
        var merged: [Range<Int64>] = []
        merged.reserveCapacity(cachedRanges.count + 1)
        var current = newRange
        var inserted = false

        for range in cachedRanges {
            if range.upperBound < current.lowerBound {
                merged.append(range)
            } else if current.upperBound < range.lowerBound {
                if !inserted {
                    merged.append(current)
                    inserted = true
                }
                merged.append(range)
            } else {
                current = min(current.lowerBound, range.lowerBound)..<max(current.upperBound, range.upperBound)
            }
        }
        if !inserted {
            merged.append(current)
        }
        cachedRanges = merged
        checkFullCacheCompletionLocked()
    }

    private func checkFullCacheCompletionLocked() {
        guard !completionNotified,
              fd >= 0,
              totalLength > 0,
              let partialURL = activePartialFileURL,
              cachedRanges.count == 1,
              cachedRanges[0].lowerBound == 0,
              cachedRanges[0].upperBound >= totalLength else { return }
        completionNotified = true
        let length = totalLength
        let callback = cacheConfig.onComplete
        if let callback {
            let syncFD = Foundation.dup(fd)
            if syncFD < 0 {
                _ = Foundation.fsync(fd)
            }
            DispatchQueue.global(qos: .utility).async {
                if syncFD >= 0 {
                    _ = Foundation.fsync(syncFD)
                    _ = Foundation.close(syncFD)
                }
                callback(partialURL, length)
            }
        }
    }

    private func writeToStorageLocked(at offset: Int64, data: Data) {
        guard !data.isEmpty else { return }
        if fd >= 0 {
            var writtenTotal = 0
            var writeErrno: Int32 = 0
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                while writtenTotal < data.count {
                    let result = Foundation.pwrite(fd, base + writtenTotal, data.count - writtenTotal, off_t(offset) + off_t(writtenTotal))
                    if result < 0 {
                        if errno == EINTR { continue }
                        writeErrno = errno
                        break
                    }
                    if result == 0 {
                        writeErrno = EIO
                        break
                    }
                    writtenTotal += result
                }
            }
            if writtenTotal > 0 {
                insertCachedRangeLocked(offset..<(offset + Int64(writtenTotal)))
            }
            if writtenTotal < data.count {
                let code = POSIXErrorCode(rawValue: writeErrno) ?? .EIO
                terminalError = POSIXError(code)
            }
            return
        }

        // Bounded in-memory fallback when disk caching is disabled.
        let blockSize: Int64 = 64 * 1024
        var remaining = data
        var pos = offset
        while !remaining.isEmpty {
            let blockIndex = pos / blockSize
            let blockStart = blockIndex * blockSize
            let inBlockOffset = Int(pos - blockStart)
            let take = min(remaining.count, Int(blockSize) - inBlockOffset)
            var block = memoryChunks[blockIndex] ?? Data(repeating: 0, count: Int(blockSize))
            block.replaceSubrange(inBlockOffset..<(inBlockOffset + take), with: remaining.prefix(take))
            memoryChunks[blockIndex] = block
            remaining = remaining.dropFirst(take)
            pos += Int64(take)
        }
        insertCachedRangeLocked(offset..<(offset + Int64(data.count)))
        evictMemoryIfNeededLocked()
    }

    private func readFromStorageLocked(at offset: Int64, into buffer: UnsafeMutablePointer<UInt8>, count: Int) -> Int {
        if fd >= 0 {
            let n = Foundation.pread(fd, buffer, count, off_t(offset))
            return n > 0 ? n : 0
        }

        let blockSize: Int64 = 64 * 1024
        var copied = 0
        var pos = offset
        while copied < count {
            let blockIndex = pos / blockSize
            let blockStart = blockIndex * blockSize
            let inBlockOffset = Int(pos - blockStart)
            guard let block = memoryChunks[blockIndex] else { break }
            let take = min(count - copied, Int(blockSize) - inBlockOffset)
            block.copyBytes(to: buffer + copied, from: inBlockOffset..<(inBlockOffset + take))
            copied += take
            pos += Int64(take)
        }
        return copied
    }

    private func evictMemoryIfNeededLocked() {
        let maxBlocks = Self.maxMemoryCacheBytes / (64 * 1024)
        guard memoryChunks.count > maxBlocks else { return }
        let keepHeaderBlocks: Int64 = 4 // Keep first 256KB header resident
        let currentBlock = cursor / (64 * 1024)
        let sorted = memoryChunks.keys.sorted { lhs, rhs in
            let dL = abs(lhs - currentBlock)
            let dR = abs(rhs - currentBlock)
            return dL > dR
        }
        for key in sorted where memoryChunks.count > maxBlocks {
            if key < keepHeaderBlocks { continue }
            memoryChunks.removeValue(forKey: key)
            let blockStart = key * 64 * 1024
            removeCachedRangeLocked(blockStart..<(blockStart + 64 * 1024))
        }
    }

    private func removeCachedRangeLocked(_ removed: Range<Int64>) {
        var next: [Range<Int64>] = []
        for range in cachedRanges {
            if range.upperBound <= removed.lowerBound || range.lowerBound >= removed.upperBound {
                next.append(range)
            } else {
                if range.lowerBound < removed.lowerBound {
                    next.append(range.lowerBound..<removed.lowerBound)
                }
                if range.upperBound > removed.upperBound {
                    next.append(removed.upperBound..<range.upperBound)
                }
            }
        }
        cachedRanges = next
    }
}

extension ChunkedHTTPMediaSource: URLSessionDataDelegate {
    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }

        condition.lock()
        let generation = UInt64(dataTask.taskDescription ?? "") ?? 0
        guard generation == activeGeneration, !isClosed else {
            condition.unlock()
            completionHandler(.cancel)
            return
        }

        guard http.statusCode == 200 || http.statusCode == 206 else {
            if http.statusCode == 416 {
                if let rangeHeader = http.value(forHTTPHeaderField: "Content-Range"),
                   let total = Self.parseUnsatisfiableRangeTotal(rangeHeader), total >= 0 {
                    totalLength = total
                }
                if totalLength >= 0, activeTaskStart >= totalLength {
                    activeTaskEnded = true
                } else {
                    terminalError = URLError(.badServerResponse)
                }
            } else {
                terminalError = URLError(.badServerResponse)
            }
            condition.broadcast()
            condition.unlock()
            completionHandler(.cancel)
            return
        }

        if http.statusCode == 206 {
            supportsRange = true
            if let rangeHeader = http.value(forHTTPHeaderField: "Content-Range") {
                if let parsed = Self.parseContentRange(rangeHeader) {
                    if let total = parsed.total, total > 0 {
                        totalLength = total
                    }
                    activeTaskStart = parsed.start
                    activeTaskOffset = parsed.start
                }
            }
        } else if http.statusCode == 200 {
            let acceptRanges = http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased()
            if activeTaskRequestedRange || acceptRanges == "none" {
                supportsRange = false
            } else if acceptRanges == "bytes" {
                supportsRange = true
            }
            if http.expectedContentLength > 0 {
                totalLength = http.expectedContentLength
            }
            activeTaskStart = 0
            activeTaskOffset = 0
        }

        condition.broadcast()
        condition.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        condition.lock()
        let generation = UInt64(dataTask.taskDescription ?? "") ?? 0
        guard generation == activeGeneration, !isClosed else {
            condition.unlock()
            return
        }
        let writeOffset = activeTaskOffset
        writeToStorageLocked(at: writeOffset, data: data)
        activeTaskOffset += Int64(data.count)
        consecutiveErrors = 0
        condition.broadcast()
        condition.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        condition.lock()
        let generation = UInt64(task.taskDescription ?? "") ?? 0
        guard generation == activeGeneration else {
            condition.unlock()
            return
        }
        activeTask = nil
        activeTaskEnded = true
        if let error = error as NSError?, error.code != NSURLErrorCancelled {
            consecutiveErrors += 1
            if consecutiveErrors >= Self.maxConsecutiveRetries {
                terminalError = error
            }
        }
        condition.broadcast()
        condition.unlock()
    }

    private static func parseContentRange(_ header: String) -> (start: Int64, total: Int64?)? {
        // Format: "bytes 0-131071/34567890" or "bytes 0-131071/*"
        let parts = header.split(separator: " ")
        guard parts.count == 2 else { return nil }
        let rangeAndTotal = parts[1].split(separator: "/")
        guard rangeAndTotal.count == 2 else { return nil }
        let bounds = rangeAndTotal[0].split(separator: "-")
        guard let start = bounds.first.flatMap({ Int64($0) }) else { return nil }
        let total = rangeAndTotal[1] == "*" ? nil : Int64(rangeAndTotal[1])
        return (start, total)
    }

    private static func parseUnsatisfiableRangeTotal(_ header: String) -> Int64? {
        // Format: "bytes */34567890"
        let parts = header.split(separator: " ")
        guard parts.count == 2 else { return nil }
        let rangeAndTotal = parts[1].split(separator: "/")
        guard rangeAndTotal.count == 2, rangeAndTotal[0] == "*" else { return nil }
        return Int64(rangeAndTotal[1])
    }
}
