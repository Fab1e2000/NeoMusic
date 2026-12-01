import CryptoKit
import Foundation

@MainActor
final class NeteaseAutoMixFiles {
    private static let fileLimit: Int64 = 96 * 1024 * 1024
    private static let totalLimit: Int64 = 256 * 1024 * 1024
    private static let lifetime: TimeInterval = 24 * 60 * 60

    private let root: URL
    private var access = AutoMixFileAccess()
    private var leases: [URL: Int] = [:]
    private struct SourceURL: Hashable {
        let songID: Int64
        let quality: NeteaseMusicQuality
        let url: URL
    }

    private var unknownVersions: [SourceURL: (id: String, version: String)] = [:]
    private var activeTransfer: NeteaseAutoMixTransfer?
    private var transferWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    init(directory: URL) { root = directory }

    var sessionAccess: AutoMixFileAccess { access }

    func revoke() {
        access.invalidate()
        access = AutoMixFileAccess()
        activeTransfer?.cancel()
        releaseTransferWaiters(.failure(CancellationError()))
        leases.removeAll()
        unknownVersions.removeAll()
    }

    func remove(owner: Int64) {
        try? FileManager.default.removeItem(at: accountDirectory(owner))
    }

    func open(owner: Int64) {
        // An app relaunch can recover a cache for the authenticated account.
        let account = accountDirectory(owner)
        for directory in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        where directory != account {
            try? FileManager.default.removeItem(at: directory)
        }
        try? FileManager.default.removeItem(at: account.appendingPathComponent("Pending", isDirectory: true))
        try? prune(in: audioDirectory(owner), reserving: 0)
    }

    func acquire(owner: Int64, songID: Int64, stream: NeteaseMusicStream, access: AutoMixFileAccess,
                 gate: AutoMixTransferGate) async throws -> AutoMixFileLease {
        try checkCurrent(access)
        let directory = audioDirectory(owner)
        let ext = try Self.fileExtension(for: stream)
        while true {
            if let lease = try cached(owner: owner, songID: songID, stream: stream, extension: ext, access: access) { return lease }
            guard stream.expiresAt > Date() else { throw NeteaseAutoMixFileError.expired }
            guard activeTransfer != nil else { break }
            try await waitForTransfer(until: stream.expiresAt)
        }

        let pending = accountDirectory(owner).appendingPathComponent("Pending", isDirectory: true)
        try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true)
        let scratch = pending.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        let transfer = NeteaseAutoMixTransfer(destination: scratch, expectedBytes: stream.byteCount,
                                              limit: Self.fileLimit, access: access, expiresAt: stream.expiresAt)
        activeTransfer = transfer
        defer {
            try? FileManager.default.removeItem(at: scratch)
            activeTransfer = nil
            releaseTransferWaiters(.success(()))
        }
        try await transfer.fetch(stream.url, gate: gate)
        let digest = try await Self.digest(file: scratch, expectsMD5: stream.checksum != nil)
        try checkCurrent(access)
        if let checksum = stream.checksum, checksum != digest { throw NeteaseAutoMixFileError.incomplete }

        let version = stream.contentVersion ?? stream.quality.rawValue + ":" + digest
        let key = Self.key(songID: songID, version: version)
        let url = directory.appendingPathComponent(key).appendingPathExtension(ext)
        let size = try scratch.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        try prune(in: directory, reserving: 0)
        if !FileManager.default.fileExists(atPath: url.path) {
            try prune(in: directory, reserving: Int64(size))
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: scratch, to: url)
        }
        if stream.contentVersion == nil {
            unknownVersions[SourceURL(songID: songID, quality: stream.quality, url: stream.url)] = (key, version)
        }
        return lease(for: url, version: version, owner: owner, access: access)
    }

    private func waitForTransfer(until expiry: Date) async throws {
        let id = UUID()
        let deadline = ContinuousClock.now.advanced(by: .seconds(expiry.timeIntervalSinceNow))
        let expiration = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            self?.transferWaiters.removeValue(forKey: id)?.resume(throwing: NeteaseAutoMixFileError.expired)
        }
        defer { expiration.cancel() }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { transferWaiters[id] = $0 }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.transferWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
            }
        }
    }

    private func releaseTransferWaiters(_ result: Result<Void, Error>) {
        let waiters = transferWaiters.values
        transferWaiters.removeAll()
        for waiter in waiters { waiter.resume(with: result) }
    }

    private func cached(owner: Int64, songID: Int64, stream: NeteaseMusicStream, extension ext: String,
                        access: AutoMixFileAccess) throws -> AutoMixFileLease? {
        try checkCurrent(access)
        let identity = stream.contentVersion.map { (Self.key(songID: songID, version: $0), $0) }
            ?? unknownVersions[SourceURL(songID: songID, quality: stream.quality, url: stream.url)].map { ($0.id, $0.version) }
        guard let (key, version) = identity else { return nil }
        let url = audioDirectory(owner).appendingPathComponent(key).appendingPathExtension(ext)
        guard let values = try? url.resourceValues(forKeys: [.creationDateKey, .fileSizeKey]),
              let size = values.fileSize, size > 0, Int64(size) <= Self.fileLimit,
              stream.byteCount == nil || stream.byteCount == Int64(size),
              Date().timeIntervalSince(values.creationDate ?? .distantPast) < Self.lifetime else { return nil }
        return lease(for: url, version: version, owner: owner, access: access)
    }

    private func lease(for url: URL, version: String, owner: Int64, access: AutoMixFileAccess) -> AutoMixFileLease {
        leases[url, default: 0] += 1
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        let analysis = accountDirectory(owner).appendingPathComponent("BeatNet-4934cc9-v1", isDirectory: true)
        return AutoMixFileLease(url: url, version: version, analysisDirectory: analysis, access: access) { [weak self] in
            Task { @MainActor in
                guard let self, self.access === access, let count = self.leases[url] else { return }
                self.leases[url] = count > 1 ? count - 1 : nil
                try? self.prune(in: self.audioDirectory(owner), reserving: 0)
            }
        }
    }

    private func prune(in directory: URL, reserving bytes: Int64) throws {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .creationDateKey, .contentModificationDateKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? []
        var files = urls.compactMap { url in
            (try? url.resourceValues(forKeys: keys)).map { (url, $0) }
        }.sorted { ($0.1.contentModificationDate ?? .distantPast) < ($1.1.contentModificationDate ?? .distantPast) }
        for (url, values) in files where leases[url] == nil
            && Date().timeIntervalSince(values.creationDate ?? .distantPast) >= Self.lifetime {
            try FileManager.default.removeItem(at: url)
            files.removeAll { $0.0 == url }
        }
        let maximumCount = bytes > 0 ? 2 : 3
        var total = files.reduce(bytes) { $0 + Int64($1.1.fileSize ?? 0) }
        while files.count > maximumCount || total > Self.totalLimit {
            guard let index = files.firstIndex(where: { leases[$0.0] == nil }) else { throw NeteaseAutoMixFileError.busy }
            let (url, values) = files.remove(at: index)
            try FileManager.default.removeItem(at: url)
            total -= Int64(values.fileSize ?? 0)
        }
    }

    private func checkCurrent(_ access: AutoMixFileAccess) throws {
        try Task.checkCancellation()
        guard self.access === access, access.isValid else { throw CancellationError() }
    }

    private func accountDirectory(_ owner: Int64) -> URL { root.appendingPathComponent(String(owner), isDirectory: true) }
    private func audioDirectory(_ owner: Int64) -> URL { accountDirectory(owner).appendingPathComponent("Audio", isDirectory: true) }

    static func supports(_ stream: NeteaseMusicStream) -> Bool {
        (try? fileExtension(for: stream)) != nil
    }

    private static func fileExtension(for stream: NeteaseMusicStream) throws -> String {
        if let bytes = stream.byteCount, bytes > fileLimit { throw NeteaseAutoMixFileError.oversized }
        let types = [stream.fileExtension, stream.url.pathExtension].compactMap { $0?.lowercased() }
        for type in types {
            if type == "mp4" { return "m4a" }
            if ["flac", "mp3", "m4a", "aac", "wav"].contains(type) { return type }
        }
        throw NeteaseAutoMixFileError.unsupported
    }

    private static func key(songID: Int64, version: String) -> String {
        SHA256.hash(data: Data((String(songID) + ":" + version).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    @concurrent private static func digest(file: URL, expectsMD5: Bool) async throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var md5 = Insecure.MD5()
        var sha = SHA256()
        while let data = try handle.read(upToCount: 256 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            if expectsMD5 { md5.update(data: data) } else { sha.update(data: data) }
        }
        let bytes = expectsMD5 ? Array(md5.finalize()) : Array(sha.finalize())
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
