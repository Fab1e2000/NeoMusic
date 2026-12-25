import CryptoKit
import Foundation
import Nuke

enum NeteaseArtworkURL {
    static let pixelSize = 1_024
    static let avatarPixelSize = 400
    static let supportedPixelSizes: Set<Int> = [pixelSize, avatarPixelSize]
    static let legacyUnversionedPixelSize = 1_024
    private static let nonSquareAvatar = "5639395138885805.jpg"
    private static let squareAvatar = "https://p1.music.126.net/VnZiScyynLG7atLIZ2YPkw==/18686200114669622.jpg"

    static func artist(img1v1Url: String?, picUrl: String?) -> URL? {
        let square = img1v1Url?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let chosen = square.isEmpty ? picUrl : (square.contains(nonSquareAvatar) ? squareAvatar : square)
        return NeteaseMusicClient.url(chosen)
    }

    static func isDefaultArtistAvatar(_ url: URL) -> Bool {
        url.lastPathComponent == nonSquareAvatar || url.lastPathComponent == URL(string: squareAvatar)?.lastPathComponent
    }

    static func downloadURL(for canonical: URL, pixelSize: Int = pixelSize) -> URL {
        guard storesSizedVariant(canonical),
              var components = URLComponents(url: canonical, resolvingAgainstBaseURL: false) else { return canonical }
        components.query = nil
        components.percentEncodedQuery = nil
        components.queryItems = [URLQueryItem(name: "param", value: "\(pixelSize)y\(pixelSize)")]
        return components.url ?? canonical
    }

    static func storesSizedVariant(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased() else { return false }
        return host == "music.126.net" || host.hasSuffix(".music.126.net")
    }
}

enum NeteaseArtworkPrefetch {
    static let detailSongs = 12
    static let artistSongs = 5
    static let shelfCards = 4
    static let similarArtists = 6
    static let searchResults = 8
}

@MainActor
final class NeteaseArtworkCache {
    enum Demand: Equatable {
        case standard, prefetch, foreground

        var priority: ImageRequest.Priority {
            switch self {
            case .standard: .normal
            case .prefetch: .low
            case .foreground: .high
            }
        }

        var rank: Int {
            switch self {
            case .prefetch: 0
            case .standard: 1
            case .foreground: 2
            }
        }
    }

    static let shared = NeteaseArtworkCache(
        directory: AppStoragePaths.neteaseArtworkCache,
        countLimit: 4_096)
    static let didEvictArtwork = Notification.Name("NeoMusic.NeteaseArtworkCache.didEvictArtwork")

    nonisolated static func eviction(in notification: Notification) -> (scope: String, urls: Set<URL>)? {
        guard let scope = notification.userInfo?["scope"] as? String,
              let urls = notification.userInfo?["urls"] as? Set<URL> else { return nil }
        return (scope, urls)
    }

    private struct LoadingScope {
        let pipeline: ImagePipeline
        var consumers: Int
    }
    private struct Resource {
        let scope: String
        let remote: URL
    }
    private let dataLoader: DataLoader
    private let storage: NeteaseArtworkFiles
    private let usesCustomSession: Bool
    private let keys: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 4_096
        return cache
    }()
    private var index = FileIndex()
    private var resources: [String: Resource] = [:]
    private var restored = false
    private var restoreTasks: [String: Task<Void, Never>] = [:]
    private var activeRestoreTask: Task<Void, Never>?
    private var loading: [String: LoadingScope] = [:]
    private var prefetches: [String: Int] = [:]

    init(directory: URL, session: URLSession? = nil,
         byteLimit: Int = 192 * 1_024 * 1_024, countLimit: Int = 512) {
        usesCustomSession = session != nil
        let configuration = session?.configuration ?? NeteaseAccountClient.sessionConfiguration()
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpMaximumConnectionsPerHost = max(configuration.httpMaximumConnectionsPerHost, 8)
        dataLoader = DataLoader(configuration: configuration, validate: { response in
            guard let response = response as? HTTPURLResponse,
                  (200..<300).contains(response.statusCode) else { return URLError(.badServerResponse) }
            return nil
        })
        storage = NeteaseArtworkFiles(directory: directory, byteLimit: byteLimit, countLimit: countLimit)
    }

    func restore(scope: String) async {
        guard !restored, !Task.isCancelled else { return }
        let task: Task<Void, Never>
        if let existing = restoreTasks[scope] ?? activeRestoreTask {
            task = existing
        } else {
            let work = Task { [weak self] in
                guard let self else { return }
                defer {
                    self.restoreTasks[scope] = nil
                    if self.activeRestoreTask != nil { self.activeRestoreTask = nil }
                }
                guard let snapshot = try? await self.storage.snapshot() else { return }
                self.apply(snapshot)
                self.restored = true
            }
            restoreTasks[scope] = work
            activeRestoreTask = work
            task = work
        }
        await task.value
    }

    func cachedURL(for remote: URL, scope: String, maxPixelSize: Int? = nil) -> URL? {
        guard !index.files.isEmpty else { return nil }
        for candidate in compatibleKeys(for: remote, scope: scope, maxPixelSize: maxPixelSize) {
            guard let file = index.files[candidate] else { continue }
            resources[candidate] = Resource(scope: scope, remote: remote)
            return file
        }
        return nil
    }

    func cachedFileURL(for remote: URL, scope: String, maxPixelSize: Int? = nil) async -> URL? {
        guard !Task.isCancelled, remote.scheme == "https" else { return nil }
        if let file = cachedURL(for: remote, scope: scope, maxPixelSize: maxPixelSize) { return file }
        guard !restored else { return nil }
        for key in compatibleKeys(for: remote, scope: scope, maxPixelSize: maxPixelSize) {
            if let snapshot = try? await storage.cachedFile(key: key), !Task.isCancelled { apply(snapshot) }
            guard !Task.isCancelled else { return nil }
            if let url = cachedURL(for: remote, scope: scope, maxPixelSize: maxPixelSize) { return url }
        }
        return nil
    }

    func imageURL(for remote: URL, scope: String, demand: Demand = .standard, maxPixelSize: Int? = nil) async throws -> URL {
        try Task.checkCancellation()
        guard remote.scheme == "https" else { throw URLError(.unsupportedURL) }
        await restore(scope: scope)
        try Task.checkCancellation()
        if let cached = cachedURL(for: remote, scope: scope, maxPixelSize: maxPixelSize) { return cached }
        if !usesCustomSession, Self.isReservedDocumentationHost(remote.host) {
            throw URLError(.unsupportedURL)
        }

        let targetSize = resolvedPixelSize(maxPixelSize)
        let key = key(remote, scope: scope, pixelSize: targetSize)
        let joinedPrefetch = demand == .foreground && prefetches[key] != nil
        if demand == .prefetch { prefetches[key, default: 0] += 1 }
        let pipeline: ImagePipeline
        if let existing = loading[scope] {
            pipeline = existing.pipeline
        } else {
            var settings = ImagePipeline.Configuration(dataLoader: dataLoader)
            settings.imageCache = nil
            settings.dataCache = nil
            settings.isResumableDataEnabled = false
            settings.dataLoadingQueue.maxConcurrentOperationCount = 10
            pipeline = ImagePipeline(configuration: settings)
            loading[scope] = LoadingScope(pipeline: pipeline, consumers: 1)
        }
        defer {
            if demand == .prefetch, let count = prefetches[key] {
                prefetches[key] = count == 1 ? nil : count - 1
            }
        }

        let data: Data
        do {
            data = try await Self.downloadArtwork(remote, pixelSize: targetSize, pipeline: pipeline, priority: demand.priority)
        } catch {
            try Task.checkCancellation()
            guard joinedPrefetch, !(error is CancellationError) else { throw error }
            if let cached = cachedURL(for: remote, scope: scope, maxPixelSize: maxPixelSize) { return cached }
            data = try await Self.downloadArtwork(remote, pixelSize: targetSize, pipeline: pipeline, priority: demand.priority)
        }
        try Task.checkCancellation()
        let snapshot = try await storage.store(data, key: key)
        apply(snapshot)
        try Task.checkCancellation()
        guard let url = index.files[key] else { throw URLError(.cannotWriteToFile) }
        resources[key] = Resource(scope: scope, remote: remote)
        return url
    }

    private nonisolated static func isReservedDocumentationHost(_ host: String?) -> Bool {
        guard let lower = host?.lowercased() else { return false }
        return lower == "example.com" || lower.hasSuffix(".example.com")
            || lower == "example.org" || lower.hasSuffix(".example.org")
            || lower == "example.net" || lower.hasSuffix(".example.net")
            || lower.hasSuffix(".invalid") || lower.hasSuffix(".test")
    }

    struct FileIndex {
        enum Snapshot: Sendable {
            case full(revision: Int, files: [String: URL])
            case delta(revision: Int, added: (String, URL)?, removed: [String])
        }

        private(set) var files: [String: URL] = [:]
        private var keyRevisions: [String: Int] = [:]
        private var fullRevision = -1

        mutating func apply(_ snapshot: Snapshot) -> Set<String> {
            var evicted = Set<String>()
            switch snapshot {
            case .full(let revision, let complete):
                guard revision > fullRevision else { return [] }
                for key in files.keys where complete[key] == nil && (keyRevisions[key] ?? -1) <= revision {
                    evicted.insert(key)
                }
                for key in evicted { files[key] = nil }
                for (key, url) in complete where (keyRevisions[key] ?? -1) <= revision {
                    files[key] = url
                }
                keyRevisions = keyRevisions.filter { $0.value > revision }
                fullRevision = revision
            case .delta(let revision, let added, let removed):
                guard revision > fullRevision else { return [] }
                if let (key, url) = added, revision > (keyRevisions[key] ?? -1) {
                    files[key] = url
                    keyRevisions[key] = revision
                }
                for key in removed where revision >= (keyRevisions[key] ?? -1) {
                    keyRevisions[key] = revision
                    if files.removeValue(forKey: key) != nil { evicted.insert(key) }
                }
            }
            return evicted
        }
    }

    private func apply(_ snapshot: FileIndex.Snapshot) {
        var evicted: [String: Set<URL>] = [:]
        for key in index.apply(snapshot) {
            if let resource = resources.removeValue(forKey: key) {
                evicted[resource.scope, default: []].insert(resource.remote)
            }
        }
        for (scope, urls) in evicted {
            NotificationCenter.default.post(name: Self.didEvictArtwork, object: self,
                userInfo: ["scope": scope, "urls": urls])
        }
    }

    private static func downloadArtwork(_ remote: URL, pixelSize: Int, pipeline: ImagePipeline,
                                        priority: ImageRequest.Priority) async throws -> Data {
        let download = NeteaseArtworkURL.downloadURL(for: remote, pixelSize: pixelSize)
        do {
            return try await loadArtworkData(from: download, pipeline: pipeline, priority: priority)
        } catch {
            try Task.checkCancellation()
            guard download != remote, !(error is CancellationError) else { throw error }
            return try await loadArtworkData(from: remote, pipeline: pipeline, priority: priority)
        }
    }

    private static func loadArtworkData(from url: URL, pipeline: ImagePipeline,
                                        priority: ImageRequest.Priority) async throws -> Data {
        let data: Data
        let response: URLResponse?
        do { (data, response) = try await pipeline.data(for: ImageRequest(url: url, priority: priority)) }
        catch {
            try Task.checkCancellation()
            switch error {
            case .dataLoadingFailed(let underlying): throw underlying
            case .dataIsEmpty: throw URLError(.badServerResponse)
            case .cancelled: throw CancellationError()
            default: throw error
            }
        }
        try Task.checkCancellation()
        guard let response = response as? HTTPURLResponse,
              (200..<300).contains(response.statusCode), !data.isEmpty else { throw URLError(.badServerResponse) }
        guard await canDecodeArtwork(data) else {
            throw URLError(.cannotDecodeContentData)
        }
        return data
    }

    @concurrent private static func canDecodeArtwork(_ data: Data) async -> Bool {
        ImageRequest.ThumbnailOptions(maxPixelSize: 64).makeThumbnail(with: data) != nil
    }

    private func resolvedPixelSize(_ maxPixelSize: Int?) -> Int {
        guard let maxPixelSize, maxPixelSize > 0 else { return NeteaseArtworkURL.pixelSize }
        return min(maxPixelSize, NeteaseArtworkURL.pixelSize)
    }

    private func compatibleKeys(for remote: URL, scope: String, maxPixelSize: Int?) -> [String] {
        let target = resolvedPixelSize(maxPixelSize)
        let primary = key(remote, scope: scope, pixelSize: target)
        guard NeteaseArtworkURL.storesSizedVariant(remote) else { return [primary] }
        var candidates = [primary]
        let fullKey = key(remote, scope: scope, pixelSize: NeteaseArtworkURL.pixelSize)
        if target < NeteaseArtworkURL.pixelSize, fullKey != primary {
            candidates.append(fullKey)
        }
        let suffix = ".v\(NeteaseArtworkURL.legacyUnversionedPixelSize).image"
        if NeteaseArtworkURL.pixelSize == NeteaseArtworkURL.legacyUnversionedPixelSize,
           fullKey.hasSuffix(suffix) {
            candidates.append(String(fullKey.dropLast(suffix.count)) + ".image")
        }
        return candidates
    }

    private var scopeDigests: [String: String] = [:]

    private func key(_ remote: URL, scope: String, pixelSize: Int = NeteaseArtworkURL.pixelSize) -> String {
        let variant = NeteaseArtworkURL.storesSizedVariant(remote) ? ":\(pixelSize)" : ""
        let identity = "\(scope):\(remote.absoluteString)\(variant)" as NSString
        if let cached = keys.object(forKey: identity) { return cached as String }
        let scopeDigest: String
        if let cachedScope = scopeDigests[scope] {
            scopeDigest = cachedScope
        } else {
            let computed = SHA256.hexDigest(of: Data(scope.utf8))
            scopeDigests[scope] = computed
            scopeDigest = computed
        }
        let suffix = variant.isEmpty ? ".image" : ".v\(pixelSize).image"
        let filename = scopeDigest + "-"
            + SHA256.hexDigest(of: Data(remote.absoluteString.utf8)) + suffix
        keys.setObject(filename as NSString, forKey: identity)
        return filename
    }
}

actor NeteaseArtworkFiles {
    typealias Snapshot = NeteaseArtworkCache.FileIndex.Snapshot

    private struct File {
        let url: URL
        let bytes: Int
        let updated: Date
    }
    private let directory: URL
    private let byteLimit: Int
    private let countLimit: Int
    private var files: [String: File] = [:]
    private var totalBytes = 0
    private var loaded = false
    private var revision = 0
    private var lastFullRevision = -1

    init(directory: URL, byteLimit: Int, countLimit: Int) {
        self.directory = directory
        self.byteLimit = max(1, byteLimit)
        self.countLimit = max(1, countLimit)
    }

    func snapshot() throws -> Snapshot {
        try load()
        return fullSnapshot()
    }

    private func fullSnapshot() -> Snapshot {
        lastFullRevision = revision
        return .full(revision: revision, files: files.mapValues(\.url))
    }

    func cachedFile(key: String) throws -> Snapshot? {
        try Task.checkCancellation()
        if let existing = files[key] { return .delta(revision: revision, added: (key, existing.url), removed: []) }
        guard !loaded else { return nil }
        let url = directory.appendingPathComponent(key)
        let attributes = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey])
        try Task.checkCancellation()
        guard attributes.isRegularFile == true, attributes.isSymbolicLink == false,
              let bytes = attributes.fileSize, bytes > 0 else { return nil }
        files[key] = File(url: url, bytes: bytes, updated: attributes.contentModificationDate ?? .distantPast)
        totalBytes += bytes
        revision += 1
        return .delta(revision: revision, added: (key, url), removed: [])
    }

    private var directoryPrepared = false

    func store(_ data: Data, key: String) throws -> Snapshot {
        let wasLoaded = loaded
        try load()
        try Task.checkCancellation()
        if let existing = files[key] {
            return wasLoaded
                ? .delta(revision: revision, added: (key, existing.url), removed: [])
                : fullSnapshot()
        }
        guard data.count <= byteLimit else { throw URLError(.dataLengthExceedsMaximum) }
        let url = directory.appendingPathComponent(key)
        if !directoryPrepared {
            if !FileManager.default.fileExists(atPath: directory.path) {
                try AppStoragePaths.prepareCacheDirectory(directory)
            }
            directoryPrepared = true
        }
        try Task.checkCancellation()
        try data.write(to: url, options: .atomic)
        do { try Task.checkCancellation() }
        catch { try? FileManager.default.removeItem(at: url); throw error }
        files[key] = File(url: url, bytes: data.count, updated: Date())
        totalBytes += data.count
        revision += 1
        let removed = trim(keeping: key)
        if !wasLoaded { return fullSnapshot() }
        return .delta(revision: revision, added: (key, url), removed: removed)
    }

    private func load() throws {
        try Task.checkCancellation()
        guard !loaded else { return }
        let manager = FileManager.default
        if manager.fileExists(atPath: directory.path) {
            AppStoragePaths.excludeFromBackup(directory)
            let properties: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
            let urls = try manager.contentsOfDirectory(at: directory,
                includingPropertiesForKeys: Array(properties), options: [.skipsHiddenFiles])
            var verified: [String: File] = [:]
            var obsolete: [URL] = []
            for url in urls {
                try Task.checkCancellation()
                guard let identity = Self.fileIdentity(url) else { continue }
                let attributes = try url.resourceValues(forKeys: properties)
                guard attributes.isRegularFile == true, attributes.isSymbolicLink == false,
                      let bytes = attributes.fileSize, bytes > 0 else { continue }
                if let version = identity.version, !NeteaseArtworkURL.supportedPixelSizes.contains(version) {
                    if version < NeteaseArtworkURL.pixelSize { obsolete.append(url) }
                    continue
                }
                verified[identity.key] = File(url: url, bytes: bytes, updated: attributes.contentModificationDate ?? .distantPast)
            }
            try Task.checkCancellation()
            files = verified
            totalBytes = verified.values.reduce(0) { $0 + $1.bytes }
            for url in obsolete { try? manager.removeItem(at: url) }
            _ = trim()
        }
        revision += 1
        loaded = true
    }

    private static func fileIdentity(_ url: URL) -> (key: String, version: Int?)? {
        guard url.pathExtension == "image" else { return nil }
        let parts = url.deletingPathExtension().lastPathComponent.split(separator: ".", omittingEmptySubsequences: false)
        guard let base = parts.first, parts.count <= 2 else { return nil }
        let digests = base.split(separator: "-", omittingEmptySubsequences: false)
        guard digests.count == 2, digests.allSatisfy({ digest in
            digest.utf8.count == 64 && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }) else { return nil }
        if parts.count == 1 { return (url.lastPathComponent, nil) }
        guard parts[1].hasPrefix("v"), let version = Int(parts[1].dropFirst()), version > 0 else { return nil }
        return (url.lastPathComponent, version)
    }

    private var exceedsLimits: Bool { files.count > countLimit || totalBytes > byteLimit }

    @discardableResult
    private func trim(keeping key: String? = nil) -> [String] {
        guard exceedsLimits else { return [] }
        var failedKey: String?
        if let key, files.count - countLimit <= 1,
           let oldest = files.lazy.filter({ $0.key != key }).min(by: Self.isOlder),
           totalBytes - oldest.value.bytes <= byteLimit {
            if removeFile(oldest) { return [oldest.key] }
            failedKey = oldest.key
        }

        let candidates = files.lazy.filter { $0.key != key && $0.key != failedKey }.sorted(by: Self.isOlder)
        var removed: [String] = []
        for candidate in candidates {
            guard exceedsLimits else { break }
            if removeFile(candidate) { removed.append(candidate.key) }
        }
        return removed
    }

    private static func isOlder(_ lhs: (key: String, value: File), _ rhs: (key: String, value: File)) -> Bool {
        lhs.value.updated == rhs.value.updated ? lhs.key < rhs.key : lhs.value.updated < rhs.value.updated
    }

    private func removeFile(_ entry: (key: String, value: File)) -> Bool {
        do {
            try FileManager.default.removeItem(at: entry.value.url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
        } catch {
            return false
        }
        files[entry.key] = nil
        totalBytes -= entry.value.bytes
        revision += 1
        return true
    }
}
