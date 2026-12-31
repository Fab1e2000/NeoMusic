import CryptoKit
import Foundation

actor AutoMixAnalysisCache {
    static let shared = AutoMixAnalysisCache()
    private struct Signature: Codable, Hashable {
        let size: Int
        let modified: Date
        let inode: UInt64
    }
    private struct PackedTrack: Codable {
        let bpm: Double
        let confidence: Double
        let regionStart: TimeInterval
        let beats: Data
        let downbeats: Data
        let normalizedEnergy: Data
        let loudnessDecibels: Data
        let lowFrequencyRatios: Data
        let midFrequencyRatios: Data
        let highFrequencyRatios: Data
        let spectralNovelty: Data
        let modelBeatActivations: Data
        let modelDownbeatActivations: Data
        var musicalKey: AutoMixMusicalKey? = nil
        var headBeats: AutoMixBeatSide? = nil
        var tailBeats: AutoMixBeatSide? = nil
        var vocalWindows: [AutoMixCurveWindow]? = nil
        var levelWindows: [AutoMixCurveWindow]? = nil
        var energyCurve: [AutoMixEnergySample]? = nil
        var introEndTime: TimeInterval? = nil
        var outroStartTime: TimeInterval? = nil

        init(_ track: AutoMixTrackAnalysis) {
            bpm = track.bpm
            confidence = track.confidence
            regionStart = track.regionStart
            beats = Self.pack(track.beats)
            downbeats = Self.pack(track.downbeats)
            normalizedEnergy = Self.pack(track.normalizedEnergy)
            loudnessDecibels = Self.pack(track.loudnessDecibels)
            lowFrequencyRatios = Self.pack(track.lowFrequencyRatios)
            midFrequencyRatios = Self.pack(track.midFrequencyRatios)
            highFrequencyRatios = Self.pack(track.highFrequencyRatios)
            spectralNovelty = Self.pack(track.spectralNovelty)
            modelBeatActivations = Self.pack(track.modelBeatActivations)
            modelDownbeatActivations = Self.pack(track.modelDownbeatActivations)
            musicalKey = track.musicalKey
            headBeats = track.headBeats
            tailBeats = track.tailBeats
            vocalWindows = track.vocalWindows
            levelWindows = track.levelWindows
            energyCurve = track.energyCurve
            introEndTime = track.introEndTime
            outroStartTime = track.outroStartTime
        }

        func unpack() -> AutoMixTrackAnalysis {
            AutoMixTrackAnalysis(
                bpm: bpm, confidence: confidence,
                beats: Self.unpack(beats, as: TimeInterval.self),
                downbeats: Self.unpack(downbeats, as: TimeInterval.self),
                regionStart: regionStart,
                normalizedEnergy: Self.unpack(normalizedEnergy, as: Float.self),
                loudnessDecibels: Self.unpack(loudnessDecibels, as: Float.self),
                lowFrequencyRatios: Self.unpack(lowFrequencyRatios, as: Float.self),
                midFrequencyRatios: Self.unpack(midFrequencyRatios, as: Float.self),
                highFrequencyRatios: Self.unpack(highFrequencyRatios, as: Float.self),
                spectralNovelty: Self.unpack(spectralNovelty, as: Float.self),
                modelBeatActivations: Self.unpack(modelBeatActivations, as: Float.self),
                modelDownbeatActivations: Self.unpack(modelDownbeatActivations, as: Float.self),
                musicalKey: musicalKey,
                headBeats: headBeats,
                tailBeats: tailBeats,
                vocalWindows: vocalWindows ?? [],
                levelWindows: levelWindows ?? [],
                energyCurve: energyCurve ?? [],
                introEndTime: introEndTime ?? 0,
                outroStartTime: outroStartTime ?? 0)
        }

        private static func pack<T>(_ values: [T]) -> Data {
            values.withUnsafeBytes { Data($0) }
        }

        private static func unpack<T>(_ data: Data, as _: T.Type) -> [T] {
            let stride = MemoryLayout<T>.stride
            let count = data.count / stride
            guard count > 0 else { return [] }
            return Array<T>(unsafeUninitializedCapacity: count) { buffer, initializedCount in
                data.withUnsafeBytes { raw in
                    UnsafeMutableRawBufferPointer(buffer).copyBytes(from: raw.prefix(count * stride))
                }
                initializedCount = count
            }
        }
    }
    private struct Entry: Codable {
        let signature: Signature?
        var version: String? = nil
        let duration: TimeInterval
        let packedTrack: PackedTrack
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

    private var recentSongs: [(key: Key, song: AnalyzedSong)] = []
    private let directory: URL
    private struct Budget {
        let bytes: Int64
        let entries: Int
    }
    private let onlineBudget: Budget
    private let localBudget: Budget
    private let analyze: @Sendable (URL) async throws -> AnalyzedSong
    private let encoder: PropertyListEncoder = {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return encoder
    }()
    private let decoder = PropertyListDecoder()

    init(directory: URL = URL.cachesDirectory.appendingPathComponent("AutoMix/BitChord-BeatThis-v1"),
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
        if let index = recentSongs.firstIndex(where: { $0.key == key }) {
            let hit = recentSongs.remove(at: index)
            recentSongs.append(hit)
            return hit.song
        }
        let cacheIdentity = key.version.map { id + "\u{1F}" + $0 } ?? id
        let digest = SHA256.hexDigest(of: Data(cacheIdentity.utf8))
        let file = key.directory.appendingPathComponent(digest + ".plist")
        if let data = try? Data(contentsOf: file, options: .mappedIfSafe),
           let entry = try? decoder.decode(Entry.self, from: data),
           entry.signature == key.signature, entry.version == key.version {
            let song = AnalyzedSong(duration: entry.duration, track: entry.packedTrack.unpack())
            let touch = {
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
            }
            if let lease { try lease.access.whileValid(touch) }
            else { touch() }
            rememberSong(song, key: key)
            return song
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
                    pending[key] = job
                    return
                }
                let token = UUID()
                let task = Task(priority: .utility) {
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
            let entry = Entry(
                signature: key.signature, version: key.version,
                duration: song.duration, packedTrack: PackedTrack(song.track))
            let data = try encoder.encode(entry)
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
        rememberSong(song, key: key)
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

    private func rememberSong(_ song: AnalyzedSong, key: Key) {
        recentSongs.removeAll { $0.key == key }
        recentSongs.append((key, song))
        if recentSongs.count > 16 { recentSongs.removeFirst() }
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
