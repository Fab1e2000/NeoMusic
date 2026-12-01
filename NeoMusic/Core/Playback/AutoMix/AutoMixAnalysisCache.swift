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
        let task: Task<AnalyzedSong, Error>
        var waiters: Set<UUID>
    }
    private var pending: [Key: Job] = [:]
    // Keep the actively used local pair warm across seeks. Online results stay
    // on disk so the account can revoke access and remove them as one unit.
    private var recentLocal: [(key: Key, song: AnalyzedSong)] = []
    private let directory: URL
    private let onlineByteLimit: Int64
    private let onlineEntryLimit: Int
    private let analyze: @Sendable (URL) async throws -> AnalyzedSong

    init(directory: URL = URL.cachesDirectory.appendingPathComponent("AutoMix/BeatNet-4934cc9-v1"),
         onlineByteLimit: Int64 = 32 * 1024 * 1024, onlineEntryLimit: Int = 128,
         analyze: @escaping @Sendable (URL) async throws -> AnalyzedSong = AutoMixAudioAnalyzer.analyzeLocalFile) {
        self.directory = directory
        self.onlineByteLimit = max(0, onlineByteLimit)
        self.onlineEntryLimit = max(0, onlineEntryLimit)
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
            if let lease {
                try lease.access.whileValid {
                    try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
                    try? pruneOnline(in: key.directory, keeping: file)
                }
            } else {
                rememberLocal(entry.song, key: key)
            }
            return entry.song
        }

        let waiter = UUID()
        let job: Job
        if var existing = pending[key] {
            existing.waiters.insert(waiter)
            job = existing
        } else {
            let token = UUID()
            let task = Task {
                let song = try await analyze(url)
                try Task.checkCancellation()
                guard pending[key]?.token == token else { throw CancellationError() }
                if let expected = key.signature, try signature(url) != expected { throw CancellationError() }
                // A full disk may prevent caching but the current pair can still use its measured analysis.
                do {
                    let data = try PropertyListEncoder().encode(Entry(signature: key.signature, version: key.version, song: song))
                    let write = {
                        try FileManager.default.createDirectory(at: key.directory, withIntermediateDirectories: true)
                        try data.write(to: file, options: .atomic)
                    }
                    if let lease {
                        try lease.access.whileValid {
                            let size = Int64(data.count)
                            guard size <= onlineByteLimit, onlineEntryLimit > 0,
                                  try pruneOnline(in: key.directory, keeping: file, reserving: size) else { return }
                            try write()
                        }
                    } else {
                        try write()
                    }
                } catch is CancellationError { throw CancellationError() }
                catch { AppLogger.failure(AppLogger.playback, "automix.cache.write", error: error) }
                if lease == nil { rememberLocal(song, key: key) }
                return song
            }
            job = Job(token: token, file: file, task: task, waiters: [waiter])
        }
        pending[key] = job
        defer { leave(key, token: job.token, waiter: waiter) }
        return try await withTaskCancellationHandler {
            let value = try await job.task.value
            try Task.checkCancellation()
            if let lease, !lease.access.isValid { throw CancellationError() }
            return value
        } onCancel: {
            Task { await self.leave(key, token: job.token, waiter: waiter) }
        }
    }

    /// Evict unused online analysis only within the lease's account directory.
    @discardableResult
    private func pruneOnline(in directory: URL, keeping file: URL, reserving bytes: Int64? = nil) throws -> Bool {
        let manager = FileManager.default
        guard manager.fileExists(atPath: directory.path) else { return true }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        let files = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
            .compactMap { url -> (url: URL, size: Int64, used: Date)? in
                guard url.pathExtension == "plist", url.deletingPathExtension().lastPathComponent.count == 64,
                      let values = try? url.resourceValues(forKeys: keys),
                      values.isRegularFile == true, values.isSymbolicLink == false,
                      let size = values.fileSize, bytes == nil || url != file else { return nil }
                return (url, Int64(size), values.contentModificationDate ?? .distantPast)
            }
        var size = files.reduce(bytes ?? 0) { $0 + $1.size }
        var count = files.count + (bytes == nil ? 0 : 1)
        guard size > onlineByteLimit || count > onlineEntryLimit else { return true }
        let protected = Set(pending.values.map(\.file)).union([file])
        let candidates = files.filter { !protected.contains($0.url) }.sorted {
            $0.used == $1.used ? $0.url.lastPathComponent < $1.url.lastPathComponent : $0.used < $1.used
        }
        for victim in candidates {
            try manager.removeItem(at: victim.url)
            size -= victim.size
            count -= 1
            if size <= onlineByteLimit, count <= onlineEntryLimit { return true }
        }
        return false
    }

    private func rememberLocal(_ song: AnalyzedSong, key: Key) {
        recentLocal.removeAll { $0.key.id == key.id }
        recentLocal.append((key, song))
        if recentLocal.count > 3 { recentLocal.removeFirst() }
    }

    private func leave(_ key: Key, token: UUID, waiter: UUID) {
        guard var job = pending[key], job.token == token else { return }
        job.waiters.remove(waiter)
        if job.waiters.isEmpty {
            job.task.cancel()
            pending.removeValue(forKey: key)
        } else { pending[key] = job }
    }
}
