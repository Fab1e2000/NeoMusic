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
                Task { await clearCache() }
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

    init(directory: URL, defaults: UserDefaults = .standard) {
        self.root = directory
        self.defaults = defaults
        if let stored = defaults.object(forKey: AppDefaultsKey.onlineAudioCacheLimitMB) as? Int,
           let parsed = OnlineAudioCacheLimit(rawValue: stored) {
            self.limit = parsed
        } else {
            self.limit = .mb512
        }
        self.allowsCellular = defaults.object(forKey: AppDefaultsKey.onlineAudioCacheCellular) as? Bool ?? false
    }

    func open(owner: Int64) {
        currentOwner = owner
        let openedAt = Date()
        let root = self.root
        let accountDir = accountDirectory(owner)
        let audioDir = audioDirectory(owner)
        let byteLimit = limit.byteLimit
        enqueueStorage { [weak self] in
            let bytes = await Self.prepareOwnerStorage(
                root: root,
                accountDir: accountDir,
                audioDir: audioDir,
                byteLimit: byteLimit,
                stalePartialCutoff: openedAt
            )
            guard let self, self.currentOwner == owner else { return }
            self.cachedBytes = bytes
        }
    }

    func revoke() {
        pruneTask?.cancel()
        pruneTask = nil
    }

    func remove(owner: Int64) {
        if currentOwner == owner {
            currentOwner = nil
        }
        let accountDir = accountDirectory(owner)
        enqueueStorage { [weak self] in
            await Self.removeDirectory(accountDir)
            guard let self, self.currentOwner == nil else { return }
            let bytes = await Self.directorySize(self.root)
            if self.currentOwner == nil {
                self.cachedBytes = bytes
            }
        }
    }

    func cachedFileURL(owner: Int64, songID: Int64, stream: NeteaseMusicStream) -> URL? {
        guard limit.isEnabled, let ext = Self.fileExtension(for: stream) else { return nil }
        let key = Self.cacheKey(songID: songID, quality: stream.quality, version: stream.contentVersion)
        let file = audioDirectory(owner).appendingPathComponent(key).appendingPathExtension(ext)
        guard Self.isUsableFile(file, expectedBytes: stream.byteCount) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        return file
    }

    /// Creates a single-channel streaming cache configuration shared directly by `FFmpegStreamPlayer`.
    /// No duplicate background download is spawned; playback and disk caching share the same HTTP stream.
    func makeStreamCacheConfiguration(
        owner: Int64,
        songID: Int64,
        stream: NeteaseMusicStream,
        isCellular: Bool
    ) -> OnlineStreamCachePlan {
        guard limit.isEnabled, let ext = Self.fileExtension(for: stream) else {
            return OnlineStreamCachePlan(
                partialFileURL: nil,
                prefetchFullTrack: false,
                expectedByteCount: stream.byteCount,
                onComplete: nil
            )
        }

        let maxBytes = min(limit.byteLimit, Self.maxSingleFileBytes)
        if let expected = stream.byteCount, expected > maxBytes {
            return OnlineStreamCachePlan(
                partialFileURL: nil,
                prefetchFullTrack: false,
                expectedByteCount: stream.byteCount,
                onComplete: nil
            )
        }

        let prefetch = !isCellular || allowsCellular
        let key = Self.cacheKey(songID: songID, quality: stream.quality, version: stream.contentVersion)
        let partialDir = accountDirectory(owner).appendingPathComponent("Partial", isDirectory: true)
        let makePartialURL: @Sendable () -> URL = {
            partialDir.appendingPathComponent(UUID().uuidString + ".part")
        }
        let audioDir = audioDirectory(owner)
        let destination = audioDir.appendingPathComponent(key).appendingPathExtension(ext)
        let expectedBytes = stream.byteCount
        let expectedChecksum = stream.checksum
        let byteLimit = limit.byteLimit

        return OnlineStreamCachePlan(
            makePartialFileURL: makePartialURL,
            prefetchFullTrack: prefetch,
            expectedByteCount: expectedBytes,
            onComplete: { [weak self] completedPartialURL, size in
                Task { @MainActor [weak self] in
                    guard let self, self.currentOwner == owner, self.limit.isEnabled else {
                        try? FileManager.default.removeItem(at: completedPartialURL)
                        return
                    }
                    self.enqueueStorage { [weak self] in
                        guard let self, self.currentOwner == owner, self.limit.isEnabled else {
                            try? FileManager.default.removeItem(at: completedPartialURL)
                            return
                        }
                        let effectiveLimit = self.limit.byteLimit
                        let updatedBytes = await Self.commitCompletedPartial(
                            partialURL: completedPartialURL,
                            audioDir: audioDir,
                            destination: destination,
                            expectedBytes: expectedBytes,
                            expectedChecksum: expectedChecksum,
                            maxSingleFileBytes: min(effectiveLimit, Self.maxSingleFileBytes),
                            byteLimit: min(byteLimit, effectiveLimit),
                            reportedSize: size
                        )
                        if let updatedBytes, self.currentOwner == owner {
                            self.cachedBytes = updatedBytes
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
        if let pending = storageTask {
            await pending.value
        }
        let targetDir = currentOwner.map(audioDirectory) ?? root
        let bytes = await Self.directorySize(targetDir)
        guard targetDir == (currentOwner.map(audioDirectory) ?? root) else { return }
        cachedBytes = bytes
    }

    func clearCache() async {
        guard !isClearing else { return }
        isClearing = true
        defer { isClearing = false }
        pruneTask?.cancel()
        pruneTask = nil
        let target = currentOwner.map(accountDirectory) ?? root
        let task = enqueueStorage { [weak self] in
            await Self.removeDirectory(target)
            guard let self else { return }
            self.cachedBytes = 0
        }
        await task.value
    }

    // MARK: - Private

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

    private func schedulePrune() {
        pruneTask?.cancel()
        guard let owner = currentOwner else { return }
        let audioDir = audioDirectory(owner)
        let byteLimit = limit.byteLimit
        pruneTask = enqueueStorage { [weak self] in
            guard !Task.isCancelled else { return }
            let bytes = await Self.pruneDirectory(audioDir, byteLimit: byteLimit, preserving: nil)
            guard !Task.isCancelled, let self, self.currentOwner == owner else { return }
            self.cachedBytes = bytes
        }
    }

    private func accountDirectory(_ owner: Int64) -> URL {
        root.appendingPathComponent(String(owner), isDirectory: true)
    }

    private func audioDirectory(_ owner: Int64) -> URL {
        accountDirectory(owner).appendingPathComponent("Audio", isDirectory: true)
    }

    nonisolated static func cacheKey(songID: Int64, quality: NeteaseMusicQuality, version: String?) -> String {
        let raw = "\(songID):\(version ?? quality.rawValue)"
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

    @concurrent
    private static func prepareOwnerStorage(
        root: URL,
        accountDir: URL,
        audioDir: URL,
        byteLimit: Int64,
        stalePartialCutoff: Date
    ) async -> Int64 {
        let manager = FileManager.default
        if let entries = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            for entry in entries where entry.standardizedFileURL != accountDir.standardizedFileURL {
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
            try? manager.removeItem(at: audioDir)
            return 0
        }
        return await pruneDirectory(audioDir, byteLimit: byteLimit, preserving: nil)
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
    ) async -> Int64? {
        let manager = FileManager.default
        guard manager.fileExists(atPath: partialURL.path) else { return nil }
        defer { try? manager.removeItem(at: partialURL) }
        do {
            let values = try partialURL.resourceValues(forKeys: [.fileSizeKey])
            let actualSize = Int64(values.fileSize ?? 0)
            guard actualSize > 0, actualSize <= maxSingleFileBytes else {
                return nil
            }
            if reportedSize > 0, actualSize != reportedSize {
                return nil
            }
            if let expectedBytes, expectedBytes > 0, actualSize != expectedBytes {
                return nil
            }
            if let expectedChecksum {
                let digest = try md5Digest(of: partialURL)
                guard digest == expectedChecksum else {
                    return nil
                }
            }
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
    private static func pruneDirectory(_ directory: URL, byteLimit: Int64, preserving protectedFile: URL?) async -> Int64 {
        let manager = FileManager.default
        guard let urls = try? manager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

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
            entries.append(Entry(url: url, size: size64, modified: values.contentModificationDate ?? .distantPast))
        }

        guard byteLimit > 0 else {
            for entry in entries {
                try? manager.removeItem(at: entry.url)
            }
            return 0
        }

        if total > byteLimit {
            let sorted = entries.sorted { $0.modified < $1.modified }
            let protectedPath = protectedFile?.standardizedFileURL.path
            for entry in sorted where total > byteLimit {
                if let protectedPath, entry.url.standardizedFileURL.path == protectedPath { continue }
                try? manager.removeItem(at: entry.url)
                total -= entry.size
            }
        }
        return max(0, total)
    }

    @concurrent
    private static func directorySize(_ directory: URL) async -> Int64 {
        directorySizeSync(directory)
    }

    nonisolated private static func directorySizeSync(_ directory: URL) -> Int64 {
        let manager = FileManager.default
        guard let enumerator = manager.enumerator(
            at: directory,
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

    @concurrent
    private static func removeDirectory(_ directory: URL) async {
        try? FileManager.default.removeItem(at: directory)
    }
}
