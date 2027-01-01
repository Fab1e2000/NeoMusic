import CryptoKit
import Foundation
import Observation

struct OnlineStreamCachePlan: Sendable {
    let makePartialFileURL: (@Sendable () -> URL)?
    private let fixedPartialFileURL: URL?
    let prefetchFullTrack: Bool
    let expectedByteCount: Int64?
    let onComplete: (@Sendable (URL, Int64) -> Void)?

    var partialFileURL: URL? {
        makePartialFileURL?() ?? fixedPartialFileURL
    }

    init(
        partialFileURL: URL? = nil,
        makePartialFileURL: (@Sendable () -> URL)? = nil,
        prefetchFullTrack: Bool = false,
        expectedByteCount: Int64? = nil,
        onComplete: (@Sendable (URL, Int64) -> Void)? = nil
    ) {
        self.fixedPartialFileURL = partialFileURL
        self.makePartialFileURL = makePartialFileURL
        self.prefetchFullTrack = prefetchFullTrack
        self.expectedByteCount = expectedByteCount
        self.onComplete = onComplete
    }
}

enum OnlineAudioCacheLimit: Int, CaseIterable, Codable, Sendable, Hashable {
    case disabled = 0
    case mb256 = 256
    case mb512 = 512
    case gb1 = 1024
    case gb2 = 2048

    var title: String {
        switch self {
        case .disabled: "关闭缓存"
        case .mb256: "256 MB"
        case .mb512: "512 MB"
        case .gb1: "1 GB"
        case .gb2: "2 GB"
        }
    }

    var byteLimit: Int64 {
        switch self {
        case .disabled: 0
        case .mb256: 256_000_000
        case .mb512: 512_000_000
        case .gb1: 1_000_000_000
        case .gb2: 2_000_000_000
        }
    }

    var isEnabled: Bool {
        self != .disabled
    }
}

@MainActor
@Observable
final class OnlineAudioCacheStore {
    private static let maxSingleFileBytes: Int64 = 256_000_000

    var limit: OnlineAudioCacheLimit {
        didSet {
            guard limit != oldValue else { return }
            defaults.set(limit.rawValue, forKey: AppDefaultsKey.onlineAudioCacheLimitMB)
            if !limit.isEnabled {
                invalidatePending()
                scheduleDisableClear()
            } else {
                schedulePrune()
            }
        }
    }

    var allowsCellular: Bool {
        didSet {
            guard allowsCellular != oldValue else { return }
            defaults.set(allowsCellular, forKey: AppDefaultsKey.onlineAudioCacheCellular)
        }
    }

    private(set) var cachedBytes: Int64 = 0
    private(set) var isClearing = false

    @ObservationIgnored private let root: URL
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var currentOwner: Int64?
    @ObservationIgnored private var pruneTask: Task<Void, Never>?
    @ObservationIgnored private var storageTask: Task<Void, Never>?

    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private let pending = NSHashTable<OnlineTrackCompletion>.weakObjects()

    private func invalidatePending() {
        generation = UUID()
        for completion in pending.allObjects { completion.finish(.failure(CancellationError())) }
        pending.removeAllObjects()
    }

    init(directory: URL, defaults: UserDefaults = .standard) {
        self.root = Self.canonicalFileURL(directory)
        self.defaults = defaults
        if let stored = defaults.object(forKey: AppDefaultsKey.onlineAudioCacheLimitMB) as? Int,
           let parsed = OnlineAudioCacheLimit(rawValue: stored) {
            self.limit = parsed
        } else {
            self.limit = .mb512
        }
        self.allowsCellular = defaults.object(forKey: AppDefaultsKey.onlineAudioCacheCellular) as? Bool ?? false
    }

    nonisolated static func canonicalFileURL(_ url: URL) -> URL {
        let standardized = url.standardizedFileURL
        let manager = FileManager.default
        if manager.fileExists(atPath: standardized.path) {
            return standardized.resolvingSymlinksInPath().standardizedFileURL
        }
        var current = standardized
        var trailing: [String] = []
        while current.path != "/" && !current.path.isEmpty && !manager.fileExists(atPath: current.path) {
            trailing.append(current.lastPathComponent)
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        var resolved = current.resolvingSymlinksInPath().standardizedFileURL
        for component in trailing.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL
    }

    func open(owner: Int64) {
        invalidatePending()
        currentOwner = owner
        let openedAt = Date()
        let root = self.root
        let accountDir = accountDirectory(owner)
        let audioDir = audioDirectory(owner)
        let byteLimit = limit.byteLimit
        enqueueStorage { [weak self] in
            let result = await Self.prepareOwnerStorage(
                root: root,
                accountDir: accountDir,
                audioDir: audioDir,
                byteLimit: byteLimit,
                stalePartialCutoff: openedAt
            )
            Self.notifyInvalidatedFiles(result.removed)
            guard let self, self.currentOwner == owner else { return }
            self.cachedBytes = result.remainingBytes
        }
    }

    func revoke() {
        invalidatePending()
        pruneTask?.cancel()
        pruneTask = nil
    }

    func remove(owner: Int64) {
        if currentOwner == owner {
            invalidatePending()
            currentOwner = nil
        }
        let accountDir = accountDirectory(owner)
        enqueueStorage { [weak self] in
            let removed = await Self.removeDirectoryCollectingFiles(accountDir)
            Self.notifyInvalidatedFiles(removed)
            guard let self, self.currentOwner == nil else { return }
            let bytes = await Self.directorySize(self.root)
            if self.currentOwner == nil {
                self.cachedBytes = bytes
            }
        }
    }

    func cachedFileURL(owner: Int64, songID: Int64, stream: NeteaseMusicStream) -> URL? {
        guard limit.isEnabled, let ext = Self.fileExtension(for: stream) else { return nil }
        let file = destinationFileURL(owner: owner, songID: songID, stream: stream, ext: ext)
        guard Self.isUsableFile(file, expectedBytes: stream.byteCount) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        return file
    }

    func cachedAccompanimentURL(owner: Int64, songID: Int64) -> URL? {
        guard limit.isEnabled else { return nil }
        let dir = audioDirectory(owner)
        let baseName = Self.accompanimentFileBaseName(songID: songID)
        for ext in ["m4a", "flac", "mp3", "aac", "wav"] {
            let file = dir.appendingPathComponent(baseName).appendingPathExtension(ext)
            if Self.isUsableFile(file, expectedBytes: nil) {
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
                return file
            }
        }
        return nil
    }

    /// Creates a single-channel streaming cache configuration shared directly by `FFmpegStreamPlayer`.
    /// No duplicate background download is spawned; playback and disk caching share the same HTTP stream.
    func makeStreamCacheConfiguration(
        owner: Int64,
        songID: Int64,
        stream: NeteaseMusicStream,
        isCellular: Bool,
        share: OnlineTrackCompletion? = nil
    ) -> OnlineStreamCachePlan {
        let temporary = !limit.isEnabled && !isCellular && share != nil
        guard limit.isEnabled || temporary, let ext = Self.fileExtension(for: stream) else {
            return OnlineStreamCachePlan(
                partialFileURL: nil,
                prefetchFullTrack: false,
                expectedByteCount: stream.byteCount,
                onComplete: nil
            )
        }

        let maxBytes = temporary ? NeteaseAutoMixFiles.fileLimit : min(limit.byteLimit, Self.maxSingleFileBytes)
        if let expected = stream.byteCount, expected > maxBytes {
            return OnlineStreamCachePlan(
                partialFileURL: nil,
                prefetchFullTrack: false,
                expectedByteCount: stream.byteCount,
                onComplete: nil
            )
        }

        let revision = generation
        if let share { pending.add(share) }
        let prefetch = !isCellular || allowsCellular
        let partialDir = accountDirectory(owner).appendingPathComponent("Partial", isDirectory: true)
        let makePartialURL: @Sendable () -> URL = {
            partialDir.appendingPathComponent(UUID().uuidString + ".part")
        }
        let audioDir = audioDirectory(owner)
        let destination = destinationFileURL(owner: owner, songID: songID, stream: stream, ext: ext)
        let expectedBytes = stream.byteCount
        let expectedChecksum = stream.checksum
        let byteLimit = limit.byteLimit

        return OnlineStreamCachePlan(
            makePartialFileURL: makePartialURL,
            prefetchFullTrack: prefetch,
            expectedByteCount: expectedBytes,
            onComplete: { [weak self, weak share] completedPartialURL, size in
                Task { @MainActor [weak self, weak share] in
                    guard let self, self.currentOwner == owner, self.generation == revision else {
                        try? FileManager.default.removeItem(at: completedPartialURL)
                        share?.finish(.failure(CancellationError()))
                        return
                    }
                    self.enqueueStorage { [weak self, weak share] in
                        guard let self, self.currentOwner == owner, self.generation == revision else {
                            try? FileManager.default.removeItem(at: completedPartialURL)
                            share?.finish(.failure(CancellationError()))
                            return
                        }
                        if temporary {
                            defer { try? FileManager.default.removeItem(at: completedPartialURL) }
                            guard let share else { return }
                            let valid = await Self.validate(completedPartialURL, expectedBytes: expectedBytes,
                                expectedChecksum: expectedChecksum, maxSingleFileBytes: maxBytes, reportedSize: size)
                            guard valid, self.generation == revision else {
                                share.finish(.failure(OnlineTrackCompletion.Failure.incomplete))
                                return
                            }
                            share.publish(completedPartialURL)
                            return
                        }
                        let effectiveLimit = self.limit.byteLimit
                        let result = await Self.commitCompletedPartial(
                            partialURL: completedPartialURL,
                            audioDir: audioDir,
                            destination: destination,
                            expectedBytes: expectedBytes,
                            expectedChecksum: expectedChecksum,
                            maxSingleFileBytes: min(effectiveLimit, Self.maxSingleFileBytes),
                            byteLimit: min(byteLimit, effectiveLimit),
                            reportedSize: size
                        )
                        if let share, self.generation == revision {
                            if result != nil {
                                share.publish(destination)
                            } else {
                                share.finish(.failure(OnlineTrackCompletion.Failure.incomplete))
                            }
                        }
                        if let result {
                            Self.notifyInvalidatedFiles(result.removed)
                            if self.currentOwner == owner {
                                self.cachedBytes = result.remainingBytes
                            }
                        }
                    }
                }
            }
        )
    }

    func needsDisableConfirmation() async -> Bool {
        guard limit.isEnabled else { return false }
        let owner = currentOwner
        await refreshUsage()
        return owner != currentOwner || cachedBytes > 0
    }

    func refreshUsage() async {
        let task = enqueueStorage { [weak self] in
            guard let self else { return }
            let targetDir = self.currentOwner.map(self.audioDirectory) ?? self.root
            let bytes = await Self.directorySize(targetDir)
            guard targetDir == (self.currentOwner.map(self.audioDirectory) ?? self.root) else { return }
            self.cachedBytes = bytes
        }
        await task.value
    }

    func clearCache() async {
        invalidatePending()
        pruneTask?.cancel()
        pruneTask = nil
        let wasClearing = isClearing
        isClearing = true
        let task = enqueueStorage { [weak self] in
            guard let self else { return }
            let target = self.currentOwner.map(self.accountDirectory) ?? self.root
            let removed = await Self.removeDirectoryCollectingFiles(target)
            Self.notifyInvalidatedFiles(removed)
            self.cachedBytes = 0
        }
        await task.value
        if !wasClearing {
            isClearing = false
        }
    }

    private static func notifyInvalidatedFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        NotificationCenter.default.post(name: .neomusicLocalAudioFilesInvalidated, object: urls)
    }

    @discardableResult
    private func enqueueStorage(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = storageTask
        let task = Task { @MainActor in
            await previous?.value
            await operation()
        }
        storageTask = task
        return task
    }

    private func scheduleDisableClear() {
        pruneTask?.cancel()
        pruneTask = nil
        pruneTask = enqueueStorage { [weak self] in
            guard !Task.isCancelled, let self, !self.limit.isEnabled else { return }
            let wasClearing = self.isClearing
            self.isClearing = true
            defer { if !wasClearing { self.isClearing = false } }
            let target = self.currentOwner.map(self.accountDirectory) ?? self.root
            let removed = await Self.removeDirectoryCollectingFiles(target)
            Self.notifyInvalidatedFiles(removed)
            if !self.limit.isEnabled {
                self.cachedBytes = 0
            }
        }
    }

    private func schedulePrune() {
        pruneTask?.cancel()
        guard let owner = currentOwner else { return }
        let audioDir = audioDirectory(owner)
        let byteLimit = limit.byteLimit
        pruneTask = enqueueStorage { [weak self] in
            guard !Task.isCancelled else { return }
            let result = await Self.pruneDirectory(audioDir, byteLimit: byteLimit, preserving: nil)
            Self.notifyInvalidatedFiles(result.removed)
            guard !Task.isCancelled, let self, self.currentOwner == owner else { return }
            self.cachedBytes = result.remainingBytes
        }
    }

    private func accountDirectory(_ owner: Int64) -> URL {
        Self.canonicalFileURL(root.appendingPathComponent(String(owner), isDirectory: true))
    }

    private func audioDirectory(_ owner: Int64) -> URL {
        Self.canonicalFileURL(accountDirectory(owner).appendingPathComponent("Audio", isDirectory: true))
    }

    private func destinationFileURL(owner: Int64, songID: Int64, stream: NeteaseMusicStream, ext: String) -> URL {
        let dir = audioDirectory(owner)
        if stream.isAccompaniment {
            return dir.appendingPathComponent(Self.accompanimentFileBaseName(songID: songID)).appendingPathExtension(ext)
        }
        let key = Self.cacheKey(songID: songID, quality: stream.quality, version: stream.contentVersion, isAccompaniment: false)
        return dir.appendingPathComponent(key).appendingPathExtension(ext)
    }

    nonisolated static func accompanimentFileBaseName(songID: Int64) -> String {
        "\(songID)_accompany"
    }

    nonisolated static func cacheKey(songID: Int64, quality: NeteaseMusicQuality, version: String?, isAccompaniment: Bool = false) -> String {
        let raw = isAccompaniment
            ? "\(songID):accompany:\(version ?? quality.rawValue)"
            : "\(songID):\(version ?? quality.rawValue)"
        return SHA256.hash(data: Data(raw.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func fileExtension(for stream: NeteaseMusicStream) -> String? {
        let candidate = (stream.fileExtension ?? stream.url.pathExtension).lowercased()
        if candidate == "mp4" { return "m4a" }
        if ["flac", "mp3", "m4a", "aac", "wav"].contains(candidate) { return candidate }
        return nil
    }

    nonisolated private static func isUsableFile(_ url: URL, expectedBytes: Int64?) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              let size = values.fileSize, size > 0 else { return false }
        if let expectedBytes, expectedBytes > 0 {
            return Int64(size) == expectedBytes
        }
        return true
    }

    private struct PruneResult: Sendable {
        let remainingBytes: Int64
        let removed: [URL]
    }

    @concurrent
    private static func prepareOwnerStorage(
        root: URL,
        accountDir: URL,
        audioDir: URL,
        byteLimit: Int64,
        stalePartialCutoff: Date
    ) async -> PruneResult {
        let manager = FileManager.default
        let canonicalAccountPath = canonicalFileURL(accountDir).path
        var removed: [URL] = []
        if let entries = try? manager.contentsOfDirectory(at: canonicalFileURL(root), includingPropertiesForKeys: nil) {
            for entry in entries where canonicalFileURL(entry).path != canonicalAccountPath {
                removed.append(contentsOf: collectRegularFilesSync(in: entry))
                try? manager.removeItem(at: entry)
            }
        }
        try? manager.removeItem(at: accountDir.appendingPathComponent("Pending", isDirectory: true))
        let partialDir = accountDir.appendingPathComponent("Partial", isDirectory: true)
        if let stalePartials = try? manager.contentsOfDirectory(
            at: partialDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            for entry in stalePartials {
                let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if modified < stalePartialCutoff {
                    try? manager.removeItem(at: entry)
                }
            }
        }
        if byteLimit <= 0 {
            removed.append(contentsOf: collectRegularFilesSync(in: audioDir))
            try? manager.removeItem(at: audioDir)
            return PruneResult(remainingBytes: 0, removed: removed)
        }
        let pruned = await pruneDirectory(audioDir, byteLimit: byteLimit, preserving: nil)
        removed.append(contentsOf: pruned.removed)
        return PruneResult(remainingBytes: pruned.remainingBytes, removed: removed)
    }

    @concurrent
    private static func commitCompletedPartial(
        partialURL: URL,
        audioDir: URL,
        destination: URL,
        expectedBytes: Int64?,
        expectedChecksum: String?,
        maxSingleFileBytes: Int64,
        byteLimit: Int64,
        reportedSize: Int64
    ) async -> PruneResult? {
        let manager = FileManager.default
        guard manager.fileExists(atPath: partialURL.path) else { return nil }
        defer { try? manager.removeItem(at: partialURL) }
        guard await validate(partialURL, expectedBytes: expectedBytes, expectedChecksum: expectedChecksum,
                             maxSingleFileBytes: maxSingleFileBytes, reportedSize: reportedSize) else { return nil }
        do {
            try manager.createDirectory(at: audioDir, withIntermediateDirectories: true)
            let stagedURL = audioDir.appendingPathComponent(".\(UUID().uuidString).tmp")
            defer { try? manager.removeItem(at: stagedURL) }
            do {
                try manager.moveItem(at: partialURL, to: stagedURL)
            } catch {
                try manager.copyItem(at: partialURL, to: stagedURL)
            }
            try? manager.setAttributes([.modificationDate: Date()], ofItemAtPath: stagedURL.path)
            _ = try manager.replaceItemAt(destination, withItemAt: stagedURL)
            return await pruneDirectory(audioDir, byteLimit: byteLimit, preserving: destination)
        } catch {
            return nil
        }
    }

    @concurrent
    private static func validate(_ partialURL: URL, expectedBytes: Int64?, expectedChecksum: String?,
                                 maxSingleFileBytes: Int64, reportedSize: Int64) async -> Bool {
        do {
            let values = try partialURL.resourceValues(forKeys: [.fileSizeKey])
            let actualSize = Int64(values.fileSize ?? 0)
            guard actualSize > 0, actualSize <= maxSingleFileBytes else {
                return false
            }
            if reportedSize > 0, actualSize != reportedSize {
                return false
            }
            if let expectedBytes, expectedBytes > 0, actualSize != expectedBytes {
                return false
            }
            if let expectedChecksum {
                let digest = try md5Digest(of: partialURL)
                guard digest == expectedChecksum else {
                    return false
                }
            }
            return true
        } catch {
            return false
        }
    }

    nonisolated private static func md5Digest(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = Insecure.MD5()
        while let chunk = try handle.read(upToCount: 256 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    @concurrent
    private static func pruneDirectory(_ directory: URL, byteLimit: Int64, preserving protectedFile: URL?) async -> PruneResult {
        let manager = FileManager.default
        guard let urls = try? manager.contentsOfDirectory(
            at: canonicalFileURL(directory),
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return PruneResult(remainingBytes: 0, removed: []) }

        struct Entry {
            let url: URL
            let size: Int64
            let modified: Date
        }

        var entries: [Entry] = []
        var total: Int64 = 0
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else { continue }
            let size64 = Int64(size)
            total += size64
            entries.append(Entry(url: canonicalFileURL(url), size: size64, modified: values.contentModificationDate ?? .distantPast))
        }

        var removed: [URL] = []
        guard byteLimit > 0 else {
            for entry in entries {
                try? manager.removeItem(at: entry.url)
                removed.append(entry.url)
            }
            return PruneResult(remainingBytes: 0, removed: removed)
        }

        if total > byteLimit {
            let sorted = entries.sorted { $0.modified < $1.modified }
            let protectedPath = protectedFile.map { canonicalFileURL($0).path }
            for entry in sorted where total > byteLimit {
                if let protectedPath, entry.url.path == protectedPath { continue }
                try? manager.removeItem(at: entry.url)
                removed.append(entry.url)
                total -= entry.size
            }
        }
        return PruneResult(remainingBytes: max(0, total), removed: removed)
    }

    @concurrent
    private static func directorySize(_ directory: URL) async -> Int64 {
        directorySizeSync(directory)
    }

    nonisolated private static func directorySizeSync(_ directory: URL) -> Int64 {
        let manager = FileManager.default
        guard let enumerator = manager.enumerator(
            at: canonicalFileURL(directory),
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        var total: Int64 = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else { continue }
            total += Int64(size)
        }
        return total
    }

    nonisolated private static func collectRegularFilesSync(in directory: URL) -> [URL] {
        let manager = FileManager.default
        let canonical = canonicalFileURL(directory)
        guard let enumerator = manager.enumerator(
            at: canonical,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var files: [URL] = []
        for case let url as URL in enumerator {
            if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                files.append(canonicalFileURL(url))
            }
        }
        return files
    }

    @concurrent
    private static func removeDirectoryCollectingFiles(_ directory: URL) async -> [URL] {
        let files = collectRegularFilesSync(in: directory)
        try? FileManager.default.removeItem(at: directory)
        return files
    }
}
