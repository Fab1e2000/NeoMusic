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
        let signature: Signature
        let song: AnalyzedSong
    }
    private struct Key: Hashable {
        let id: String
        let signature: Signature
    }
    private struct Job {
        let token: UUID
        let task: Task<AnalyzedSong, Error>
        var waiters: Set<UUID>
    }
    private var pending: [Key: Job] = [:]
    private let directory: URL
    private let analyze: @Sendable (URL) async throws -> AnalyzedSong

    init(directory: URL = URL.cachesDirectory.appendingPathComponent("AutoMix/BeatNet-4934cc9-v1"),
         analyze: @escaping @Sendable (URL) async throws -> AnalyzedSong = AutoMixAudioAnalyzer.analyzeLocalFile) {
        self.directory = directory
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

    func song(id: String, url: URL) async throws -> AnalyzedSong {
        try Task.checkCancellation()
        let key = try Key(id: id, signature: signature(url))
        let digest = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        let file = directory.appendingPathComponent(digest + ".plist")
        if let data = try? Data(contentsOf: file), let entry = try? PropertyListDecoder().decode(Entry.self, from: data),
           entry.signature == key.signature { return entry.song }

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
                guard pending[key]?.token == token, try signature(url) == key.signature else { throw CancellationError() }
                // A full disk may prevent caching but the current pair can still use its measured analysis.
                do {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    try PropertyListEncoder().encode(Entry(signature: key.signature, song: song)).write(to: file, options: .atomic)
                } catch { AppLogger.failure(AppLogger.playback, "automix.cache.write", error: error) }
                return song
            }
            job = Job(token: token, task: task, waiters: [waiter])
        }
        pending[key] = job
        defer { leave(key, token: job.token, waiter: waiter) }
        return try await withTaskCancellationHandler {
            let value = try await job.task.value
            try Task.checkCancellation()
            return value
        } onCancel: {
            Task { await self.leave(key, token: job.token, waiter: waiter) }
        }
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
