import CryptoKit
import Foundation

actor AutoMixAnalysisCache {
    static let shared = AutoMixAnalysisCache()
    private struct Signature: Codable, Hashable {
        let size: Int
        let modified: Date
        let inode: UInt64
    }
    private struct Entry: Codable {
        let signature: Signature?
        var version: String? = nil
        let song: AnalyzedSong
    }
    private struct Key: Hashable {
        let id: String
        let signature: Signature?
        let version: String?
        let directory: URL
    }
    private struct Job {
        let token: UUID
        let file: URL
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<AnalyzedSong, Error>]
    }
    private var pending: [Key: Job] = [:]
    var pendingWaiterCount: Int { pending.values.reduce(0) { $0 + $1.waiters.count } }

    private var recentLocal: [(key: Key, song: AnalyzedSong)] = []
    private let directory: URL
    private struct Budget {
        let bytes: Int64
        let entries: Int
    }
    private let onlineBudget: Budget
    private let localBudget: Budget
    private let analyze: @Sendable (URL) async throws -> AnalyzedSong

    init(directory: URL = URL.cachesDirectory.appendingPathComponent("AutoMix/BeatNet-4934cc9-v1"),
         onlineByteLimit: Int64 = 32 * 1024 * 1024, onlineEntryLimit: Int = 128,
         localByteLimit: Int64 = 32 * 1024 * 1024, localEntryLimit: Int = 128,
         analyze: @escaping @Sendable (URL) async throws -> AnalyzedSong = AutoMixAudioAnalyzer.analyzeLocalFile) {
        self.directory = directory
        onlineBudget = Budget(bytes: max(0, onlineByteLimit), entries: max(0, onlineEntryLimit))
        localBudget = Budget(bytes: max(0, localByteLimit), entries: max(0, localEntryLimit))
        self.analyze = analyze
    }

    private func signature(_ url: URL) throws -> Signature {
        guard url.isFileURL else { throw AutoMixAnalysisError.unsupportedFile }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? Int, size > 0,
              let date = attributes[.modificationDate] as? Date,
              let inode = attributes[.systemFileNumber] as? NSNumber else { throw AutoMixAnalysisError.unsupportedFile }
        return Signature(size: size, modified: date, inode: inode.uint64Value)
    }

    func song(id: String, url: URL, lease: AutoMixFileLease? = nil) async throws -> AnalyzedSong {
        try Task.checkCancellation()
        if let lease, (!lease.access.isValid || lease.url != url) { throw CancellationError() }
        let key = Key(id: id, signature: lease == nil ? try signature(url) : nil,
                      version: lease?.version, directory: lease?.analysisDirectory ?? directory)
        if lease == nil, let index = recentLocal.firstIndex(where: { $0.key == key }) {
            let hit = recentLocal.remove(at: index)
            recentLocal.append(hit)
            return hit.song
        }
        let cacheIdentity = key.version.map { id + "\u{1F}" + $0 } ?? id
        let digest = SHA256.hash(data: Data(cacheIdentity.utf8)).map { String(format: "%02x", $0) }.joined()
        let file = key.directory.appendingPathComponent(digest + ".plist")
        if let data = try? Data(contentsOf: file), let entry = try? PropertyListDecoder().decode(Entry.self, from: data),
           entry.signature == key.signature, entry.version == key.version {
            let touch = {
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
                _ = try? self.prune(in: key.directory, keeping: file, budget: lease == nil ? self.localBudget : self.onlineBudget)
            }
            if let lease { try lease.access.whileValid(touch) }
            else {
                touch()
                rememberLocal(entry.song, key: key)
            }
            return entry.song
        }

        let waiter = UUID()
        let song: AnalyzedSong = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if var job = pending[key] {
                    job.waiters[waiter] = continuation
                    job.task.escalatePriority(to: Task.currentPriority)
                    pending[key] = job
                    return
                }
                let token = UUID()
                let task = Task {
                    let result: Result<AnalyzedSong, Error>
                    do {
                        let analyzed = try await analyzeAndCache(url, lease: lease, key: key, file: file, token: token)
                        result = .success(analyzed)
                    } catch {
                        result = .failure(error)
                    }
                    finish(key, token: token, result: result)
                }
                pending[key] = Job(token: token, file: file, task: task, waiters: [waiter: continuation])
            }
        } onCancel: {
            Task { await self.cancel(key, waiter: waiter) }
        }
        try Task.checkCancellation()
        if let lease, !lease.access.isValid { throw CancellationError() }
        return song
    }

    private func analyzeAndCache(_ url: URL, lease: AutoMixFileLease?, key: Key,
                                 file: URL, token: UUID) async throws -> AnalyzedSong {
        let song = try await analyze(url)
        try Task.checkCancellation()
        guard pending[key]?.token == token else { throw CancellationError() }
        if let expected = key.signature, try signature(url) != expected { throw CancellationError() }
        do {
            let data = try PropertyListEncoder().encode(Entry(signature: key.signature, version: key.version, song: song))
            let budget = lease == nil ? localBudget : onlineBudget
            let write = {
                let size = Int64(data.count)
                guard budget.entries > 0, size <= budget.bytes,
                      try self.prune(in: key.directory, keeping: file, budget: budget, reserving: size) else { return }
                try FileManager.default.createDirectory(at: key.directory, withIntermediateDirectories: true)
                try data.write(to: file, options: .atomic)
            }
            if let lease {
                try lease.access.whileValid(write)
            } else {
                try write()
            }
        } catch is CancellationError { throw CancellationError() }
        catch { AppLogger.failure(AppLogger.playback, "automix.cache.write", error: error) }
        if lease == nil { rememberLocal(song, key: key) }
        return song
    }

    @discardableResult
    private func prune(in directory: URL, keeping file: URL, budget: Budget, reserving bytes: Int64? = nil) throws -> Bool {
        let manager = FileManager.default
        guard manager.fileExists(atPath: directory.path) else { return true }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        let files = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
            .compactMap { url -> (url: URL, size: Int64, used: Date)? in
                guard url.pathExtension == "plist", url.deletingPathExtension().lastPathComponent.utf8.count == 64,
                      url.deletingPathExtension().lastPathComponent.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                      let values = try? url.resourceValues(forKeys: keys),
                      values.isRegularFile == true, values.isSymbolicLink == false,
                      let size = values.fileSize, bytes == nil || url != file else { return nil }
                return (url, Int64(size), values.contentModificationDate ?? .distantPast)
            }
        var size = files.reduce(bytes ?? 0) { $0 + $1.size }
        var count = files.count + (bytes == nil ? 0 : 1)
        guard size > budget.bytes || count > budget.entries else { return true }
        let protected = Set(pending.values.map(\.file)).union([file])
        let candidates = files.filter { !protected.contains($0.url) }.sorted {
            $0.used == $1.used ? $0.url.lastPathComponent < $1.url.lastPathComponent : $0.used < $1.used
        }
        for victim in candidates {
            try manager.removeItem(at: victim.url)
            size -= victim.size
            count -= 1
            if size <= budget.bytes, count <= budget.entries { return true }
        }
        return false
    }

    private func rememberLocal(_ song: AnalyzedSong, key: Key) {
        recentLocal.removeAll { $0.key.id == key.id }
        recentLocal.append((key, song))
        if recentLocal.count > 3 { recentLocal.removeFirst() }
    }

    private func cancel(_ key: Key, waiter: UUID) {
        guard var job = pending[key],
              let continuation = job.waiters.removeValue(forKey: waiter) else { return }
        if job.waiters.isEmpty {
            pending.removeValue(forKey: key)
            job.task.cancel()
        } else {
            pending[key] = job
        }
        continuation.resume(throwing: CancellationError())
    }

    private func finish(_ key: Key, token: UUID, result: Result<AnalyzedSong, Error>) {
        guard let job = pending[key], job.token == token else { return }
        pending.removeValue(forKey: key)
        for continuation in job.waiters.values { continuation.resume(with: result) }
    }
}
