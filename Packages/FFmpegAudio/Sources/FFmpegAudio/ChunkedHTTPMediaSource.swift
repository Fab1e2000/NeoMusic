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

protocol FFmpegMediaSource: AnyObject, Sendable {
    func read(into buffer: UnsafeMutablePointer<UInt8>, maxBytes: Int) -> Int32
    func seek(offset: Int64, whence: Int32) -> Int64
    func interrupt(forEpoch epoch: UInt64)
    func clearInterrupt(epoch: UInt64)
    func close()
}

/// Lightweight POSIX media source for local `file://` URLs (such as cached 4-channel sing-along files).
final class LocalFileMediaSource: FFmpegMediaSource, @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var cursor: Int64 = 0
    private var fileSize: Int64 = -1
    private var isClosed = false
    private var isInterrupted = false
    private var interruptEpoch: UInt64 = 0

    init(url: URL) {
        self.url = url
    }

    deinit {
        close()
    }

    private func ensureOpenLocked() -> Bool {
        if isClosed { return false }
        if fd >= 0 { return true }
        let descriptor = url.path.withCString { Darwin.open($0, O_RDONLY) }
        guard descriptor >= 0 else { return false }
        var info = stat()
        if fstat(descriptor, &info) == 0, info.st_size >= 0 {
            fileSize = Int64(info.st_size)
        } else {
            fileSize = -1
        }
        fd = descriptor
        return true
    }

    func interrupt(forEpoch epoch: UInt64) {
        lock.withLock {
            guard !isClosed else { return }
            if epoch >= interruptEpoch {
                interruptEpoch = epoch
                isInterrupted = true
            }
        }
    }

    func clearInterrupt(epoch: UInt64) {
        lock.withLock {
            guard epoch >= interruptEpoch else { return }
            interruptEpoch = epoch
            isInterrupted = false
        }
    }

    func close() {
        let descriptor = lock.withLock { () -> Int32 in
            isClosed = true
            isInterrupted = true
            let current = fd
            fd = -1
            return current
        }
        if descriptor >= 0 {
            Darwin.close(descriptor)
        }
    }

    func read(into buffer: UnsafeMutablePointer<UInt8>, maxBytes: Int) -> Int32 {
        guard maxBytes > 0 else { return 0 }
        return lock.withLock {
            if isClosed || isInterrupted { return -1 }
            guard ensureOpenLocked() else { return -1 }
            while true {
                let n = Darwin.pread(fd, buffer, maxBytes, off_t(cursor))
                if n > 0 {
                    cursor += Int64(n)
                    return Int32(n)
                }
                if n == 0 {
                    return 0
                }
                if errno == EINTR {
                    if isClosed || isInterrupted { return -1 }
                    continue
                }
                return -1
            }
        }
    }

    func seek(offset: Int64, whence: Int32) -> Int64 {
        return lock.withLock {
            if isClosed { return -1 }
            guard ensureOpenLocked() else { return -1 }
            if whence == FF_SEEK_SIZE {
                return fileSize >= 0 ? fileSize : -1
            }
            let base: Int64
            switch whence {
            case FF_SEEK_SET:
                base = 0
            case FF_SEEK_CUR:
                base = cursor
            case FF_SEEK_END:
                guard fileSize >= 0 else { return -1 }
                base = fileSize
            default:
                return -1
            }
            let (target, overflow) = base.addingReportingOverflow(offset)
            guard !overflow, target >= 0 else { return -1 }
            let clamped = fileSize >= 0 ? min(target, fileSize) : target
            cursor = clamped
            return clamped
        }
    }
}

/// Single-channel HTTP Range media source with sparse disk (or bounded memory) chunk caching
/// designed for FFmpeg's custom `AVIOContext`.
final class ChunkedHTTPMediaSource: NSObject, FFmpegMediaSource, @unchecked Sendable {
    static let defaultReadWaitTimeout: TimeInterval = 35
    private static let cellularChunkBytes: Int64 = 1536 * 1024       // 1.5 MB per bounded Range request
    private static let cellularPrefetchLowWater: Int64 = 1024 * 1024 // Trigger next chunk with >= 1 MB ahead
    private static let contiguousWaitWindow: Int64 = 256 * 1024
    private static let maxMemoryCacheBytes: Int = 8 * 1024 * 1024
    private static let memoryHighWaterBytes: Int64 = 6 * 1024 * 1024
    private static let memoryLowWaterBytes: Int64 = 3 * 1024 * 1024
    private static let maxConsecutiveRetries: Int = 5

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
    private var isTaskSuspended = false
    private var activeGeneration: UInt64 = 0
    private var activeTaskStart: Int64 = 0
    private var activeTaskOffset: Int64 = 0
    private var activeTaskEnd: Int64 = -1
    private var activeTaskRequestedRange = false
    private var activeTaskEnded = false
    private var lastTaskHadError = false
    private var consecutiveErrors = 0
    private var terminalError: Error?
    private var isInterrupted = false
    private var interruptEpoch: UInt64 = 0
    private var isClosed = false
    private var completionNotified = false

    private static func safeAdd(_ lhs: Int64, _ rhs: Int64) -> Int64? {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? nil : sum
    }

    private static func cancelDataTask(_ task: URLSessionDataTask?, wasSuspended: Bool) {
        guard let task else { return }
        if wasSuspended {
            task.resume()
        }
        task.cancel()
    }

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
        let wasSuspended = isTaskSuspended
        activeTask = nil
        isTaskSuspended = false
        activeGeneration &+= 1
        condition.broadcast()
        condition.unlock()
        Self.cancelDataTask(task, wasSuspended: wasSuspended)
    }

    func clearInterrupt(epoch: UInt64 = 0) {
        condition.lock()
        if epoch > interruptEpoch {
            interruptEpoch = epoch
            // Only a new user seek can reopen a failed transfer. Keep disk and HTTP rejection errors.
            if let error = terminalError as? URLError, error.code != .badServerResponse {
                terminalError = nil
                consecutiveErrors = 0
                activeTaskEnded = false
                lastTaskHadError = false
            }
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
        let wasSuspended = isTaskSuspended
        activeTask = nil
        isTaskSuspended = false
        activeGeneration &+= 1
        let fileDescriptor = fd
        fd = -1
        memoryChunks.removeAll()
        memoryHeaderPrefix.removeAll()
        let shouldDeletePartial = !completionNotified
        condition.broadcast()
        condition.unlock()

        Self.cancelDataTask(task, wasSuspended: wasSuspended)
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
                    cursor = Self.safeAdd(cursor, Int64(readCount)) ?? Int64.max
                    updateBackpressureLocked()
                    ensurePrefetchAheadLocked()
                    return Int32(readCount)
                }
            }

            if terminalError != nil {
                return -1
            }

            // Handle completed/failed previous transfer BEFORE starting any new transfer,
            // but only when the finished task actually targeted `cursor` (a completed bounded
            // Range chunk before `cursor`, or a chunk starting after `cursor`, is not a short
            // transfer or EOF for `cursor`).
            let previousTaskCoveredCursor = cursor >= activeTaskStart
                && (activeTaskEnd < 0 || cursor <= activeTaskEnd)
            if activeTask == nil && activeTaskEnded && previousTaskCoveredCursor && availableCachedBytes(from: cursor) == nil {
                if totalLength >= 0, cursor >= totalLength {
                    return 0
                }
                if !lastTaskHadError {
                    // Clean completion on unknown-length stream is natural EOF.
                    if totalLength < 0 {
                        return 0
                    }
                    // Allow small size discrepancies in API metadata, never cache a substantially short body.
                    if !supportsRange && activeTaskStart == 0 && activeTaskOffset > 0 && activeTaskOffset <= cursor {
                        guard totalLength - activeTaskOffset <= totalLength / 100 else {
                            terminalError = URLError(.networkConnectionLost)
                            return -1
                        }
                        totalLength = activeTaskOffset
                        checkFullCacheCompletionLocked()
                        return 0
                    }
                    // Clean completion that failed to advance past `cursor`.
                    if activeTaskOffset <= cursor {
                        consecutiveErrors += 1
                        if consecutiveErrors >= Self.maxConsecutiveRetries {
                            terminalError = URLError(.cannotLoadFromNetwork)
                            return -1
                        }
                    }
                }

                if consecutiveErrors > 0 {
                    let backoff = min(1.5, 0.2 * pow(2.0, Double(max(0, consecutiveErrors - 1))))
                    let backoffDeadline = Date().addingTimeInterval(backoff)
                    while !isClosed && !isInterrupted && Date() < backoffDeadline {
                        if !condition.wait(until: backoffDeadline) {
                            break
                        }
                    }
                    if isClosed || isInterrupted {
                        return -1
                    }
                }

                startTaskLocked(from: cursor, endOffset: nil)
            } else {
                // Ensure there is an active stream covering `cursor`.
                ensureTransferCoversLocked(offset: cursor)
            }

            if activeTaskOffset != lastObservedOffset || activeGeneration != lastObservedGeneration {
                lastObservedOffset = activeTaskOffset
                lastObservedGeneration = activeGeneration
                waitDeadline = Date().addingTimeInterval(readWaitTimeout)
            }

            if !condition.wait(until: waitDeadline) {
                if availableCachedBytes(from: cursor) == nil && !isClosed && !isInterrupted && terminalError == nil && !activeTaskEnded {
                    let stalledTask = activeTask
                    let wasSuspended = isTaskSuspended
                    activeTask = nil
                    isTaskSuspended = false
                    activeGeneration &+= 1
                    activeTaskEnded = true
                    terminalError = URLError(.timedOut)
                    condition.unlock()
                    Self.cancelDataTask(stalledTask, wasSuspended: wasSuspended)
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

        guard let target = Self.safeAdd(base, offset), target >= 0 else { return -1 }
        if totalLength >= 0, target > totalLength {
            cursor = totalLength
        } else {
            cursor = target
        }
        if activeTask == nil && activeTaskEnded {
            let covered = cursor >= activeTaskStart && (activeTaskEnd < 0 || cursor <= activeTaskEnd)
            if !covered {
                activeTaskEnded = false
                lastTaskHadError = false
            }
        }
        updateBackpressureLocked()
        return cursor
    }

    // MARK: - Transfer Management (must hold `condition`)

    private func probeInitialMetadataLocked() {
        if activeTask == nil && cachedRanges.isEmpty && terminalError == nil {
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
                    updateBackpressureLocked()
                    return
                }
            } else {
                let withinEnd = (activeTaskEnd < 0) || (offset <= activeTaskEnd)
                let maxContiguous = Self.safeAdd(activeTaskOffset, Self.contiguousWaitWindow) ?? Int64.max
                if offset >= activeTaskStart && withinEnd && offset <= maxContiguous {
                    updateBackpressureLocked()
                    return
                }
            }
            // Offset jumped far away (user seek or FFmpeg binary search): cancel old task immediately.
            let wasSuspended = isTaskSuspended
            activeTask = nil
            isTaskSuspended = false
            activeGeneration &+= 1
            Self.cancelDataTask(task, wasSuspended: wasSuspended)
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
        guard let nextOffset = Self.safeAdd(cursor, ahead) else { return }
        if totalLength >= 0, nextOffset >= totalLength { return }
        startTaskLocked(from: nextOffset, endOffset: nil)
    }

    private func updateBackpressureLocked() {
        guard fd < 0, let task = activeTask, !activeTaskEnded else { return }
        let ahead = availableCachedBytes(from: cursor) ?? 0
        if !isTaskSuspended && ahead >= Self.memoryHighWaterBytes {
            task.suspend()
            isTaskSuspended = true
        } else if isTaskSuspended && ahead < Self.memoryLowWaterBytes {
            task.resume()
            isTaskSuspended = false
        }
    }

    private func startTaskLocked(from startOffset: Int64, endOffset: Int64?) {
        activeGeneration &+= 1
        let generation = activeGeneration
        activeTaskStart = startOffset
        activeTaskOffset = startOffset
        activeTaskRequestedRange = false
        activeTaskEnded = false
        lastTaskHadError = false
        isTaskSuspended = false

        let resolvedEnd: Int64?
        if let endOffset {
            resolvedEnd = endOffset
        } else if !cacheConfig.prefetchFullTrack && supportsRange {
            let chunkEnd = Self.safeAdd(startOffset, Self.cellularChunkBytes - 1) ?? (Int64.max - 1)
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
        guard !data.isEmpty, offset >= 0 else { return }
        if fd >= 0 {
            var writtenTotal = 0
            var writeErrno: Int32 = 0
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                while writtenTotal < data.count {
                    guard let fileOffset = Self.safeAdd(offset, Int64(writtenTotal)) else {
                        writeErrno = EOVERFLOW
                        break
                    }
                    let result = Foundation.pwrite(fd, base + writtenTotal, data.count - writtenTotal, off_t(fileOffset))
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
            if writtenTotal > 0, let upper = Self.safeAdd(offset, Int64(writtenTotal)) {
                insertCachedRangeLocked(offset..<upper)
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
            guard let nextPos = Self.safeAdd(pos, Int64(take)) else { break }
            pos = nextPos
        }
        if pos > offset {
            insertCachedRangeLocked(offset..<pos)
        }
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
            guard let nextPos = Self.safeAdd(pos, Int64(take)) else { break }
            pos = nextPos
        }
        return copied
    }

    private func evictMemoryIfNeededLocked() {
        let blockSize: Int64 = 64 * 1024
        let maxBlocks = Self.maxMemoryCacheBytes / Int(blockSize)
        guard memoryChunks.count > maxBlocks else { return }
        let keepHeaderBlocks: Int64 = 4 // Keep first 256KB header resident
        let currentBlock = cursor / blockSize

        // 1. Always evict already-consumed history blocks behind `currentBlock` first (oldest first),
        //    preserving prefetched blocks ahead of the playhead.
        let historyKeys = memoryChunks.keys
            .filter { $0 >= keepHeaderBlocks && $0 < currentBlock }
            .sorted()
        for key in historyKeys where memoryChunks.count > maxBlocks {
            memoryChunks.removeValue(forKey: key)
            let blockStart = key * blockSize
            removeCachedRangeLocked(blockStart..<(blockStart + blockSize))
        }

        guard memoryChunks.count > maxBlocks else { return }

        // 2. Only if unconsumed future blocks alone exceed `maxBlocks`, evict furthest future blocks first
        //    so contiguous blocks immediately ahead of `currentBlock` remain intact.
        let futureKeys = memoryChunks.keys
            .filter { $0 >= keepHeaderBlocks && $0 > currentBlock }
            .sorted(by: >)
        for key in futureKeys where memoryChunks.count > maxBlocks {
            memoryChunks.removeValue(forKey: key)
            let blockStart = key * blockSize
            removeCachedRangeLocked(blockStart..<(blockStart + blockSize))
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
            activeTask = nil
            isTaskSuspended = false
            activeGeneration &+= 1
            activeTaskEnded = true
            if http.statusCode == 416 {
                if let rangeHeader = http.value(forHTTPHeaderField: "Content-Range"),
                   let total = Self.parseUnsatisfiableRangeTotal(rangeHeader), total >= 0 {
                    totalLength = total
                } else if activeTaskStart > 0 {
                    totalLength = totalLength >= 0 ? min(totalLength, activeTaskStart) : activeTaskStart
                }
                if totalLength >= 0, activeTaskStart >= totalLength {
                    lastTaskHadError = false
                    checkFullCacheCompletionLocked()
                } else {
                    lastTaskHadError = true
                    terminalError = URLError(.badServerResponse)
                }
            } else {
                lastTaskHadError = true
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
                    if let end = parsed.end, end >= parsed.start {
                        activeTaskEnd = end
                    }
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
            activeTaskEnd = -1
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
        activeTaskOffset = Self.safeAdd(activeTaskOffset, Int64(data.count)) ?? Int64.max
        if activeTaskOffset > cursor {
            consecutiveErrors = 0
        }
        updateBackpressureLocked()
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
        isTaskSuspended = false
        activeTaskEnded = true
        if let error = error as NSError?, error.code != NSURLErrorCancelled {
            lastTaskHadError = true
            consecutiveErrors += 1
            if consecutiveErrors >= Self.maxConsecutiveRetries {
                terminalError = error
            }
        } else {
            lastTaskHadError = false
        }
        condition.broadcast()
        condition.unlock()
    }

    private static func parseContentRange(_ header: String) -> (start: Int64, end: Int64?, total: Int64?)? {
        // Format: "bytes 0-131071/34567890" or "bytes 0-131071/*"
        let parts = header.split(separator: " ")
        guard parts.count == 2 else { return nil }
        let rangeAndTotal = parts[1].split(separator: "/")
        guard rangeAndTotal.count == 2 else { return nil }
        let bounds = rangeAndTotal[0].split(separator: "-")
        guard let start = bounds.first.flatMap({ Int64($0) }) else { return nil }
        let end = bounds.count >= 2 ? Int64(bounds[1]) : nil
        let total = rangeAndTotal[1] == "*" ? nil : Int64(rangeAndTotal[1])
        return (start, end, total)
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
