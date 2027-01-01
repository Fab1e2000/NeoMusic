import CryptoKit
import Foundation

@MainActor
final class NeteaseAutoMixFiles {
    static let analysisDirectoryName = "BitChord-BeatThis-v1"
    static let fileLimit: Int64 = 96 * 1024 * 1024
    private let root: URL
    private(set) var sessionAccess = AutoMixFileAccess()

    init(directory: URL) { root = OnlineAudioCacheStore.canonicalFileURL(directory) }

    func revoke() {
        sessionAccess.invalidate()
        sessionAccess = AutoMixFileAccess()
    }

    func remove(owner: Int64) {
        try? FileManager.default.removeItem(at: accountDirectory(owner))
    }

    func open(owner: Int64) {
        let account = accountDirectory(owner)
        let manager = FileManager.default
        for directory in (try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        where OnlineAudioCacheStore.canonicalFileURL(directory).path != account.path {
            try? manager.removeItem(at: directory)
        }
        // Retire the old independent downloads and reclaim interrupted sessions.
        for name in ["Audio", "Pending"] {
            try? manager.removeItem(at: account.appendingPathComponent(name, isDirectory: true))
        }
    }

    private func accountDirectory(_ owner: Int64) -> URL {
        OnlineAudioCacheStore.canonicalFileURL(root.appendingPathComponent(String(owner), isDirectory: true))
    }

    static func supports(_ stream: NeteaseMusicStream) -> Bool {
        !stream.isAccompaniment && OnlineAudioCacheStore.fileExtension(for: stream) != nil
            && (stream.byteCount.map { $0 > 0 && $0 <= fileLimit } ?? true)
    }

    /// Pin the validated inode outside the evictable cache. Unlinking or replacing
    /// its cache entry cannot invalidate an analyzer or an already scheduled deck.
    func pin(_ file: URL, owner: Int64, stream: NeteaseMusicStream,
             access: AutoMixFileAccess, completion: OnlineTrackCompletion) {
        guard sessionAccess === access, access.isValid, let ext = OnlineAudioCacheStore.fileExtension(for: stream) else {
            completion.finish(.failure(CancellationError()))
            return
        }
        let directory = accountDirectory(owner)
        let pending = directory.appendingPathComponent("Pending", isDirectory: true)
        let link = pending.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        do {
            let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size > 0, size <= Self.fileLimit else { throw OnlineTrackCompletion.Failure.incomplete }
            try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true)
            try FileManager.default.linkItem(at: file, to: link)
        } catch {
            completion.finish(.failure(error))
            return
        }
        let analysis = directory.appendingPathComponent(Self.analysisDirectoryName, isDirectory: true)
        Task { [weak completion] in
            do {
                let version: String
                if let known = stream.contentVersion {
                    version = known
                } else {
                    version = try await Self.version(of: link, quality: stream.quality.rawValue)
                }
                guard access.isValid, let completion else { throw CancellationError() }
                completion.finish(.success(AutoMixFileLease(url: link, version: version,
                    analysisDirectory: analysis, access: access) {
                    try? FileManager.default.removeItem(at: link)
                }))
            } catch {
                try? FileManager.default.removeItem(at: link)
                completion?.finish(.failure(error))
            }
        }
    }

    @concurrent private static func version(of url: URL, quality: String) async throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 256 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        return quality + ":" + hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
