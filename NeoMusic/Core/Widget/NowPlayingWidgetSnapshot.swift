import Foundation

enum NowPlayingWidgetConstants {
    static let appGroupID = "group.com.elsterlee.NeoMusic"
    static let widgetKind = "com.elsterlee.NeoMusic.NowPlayingCover"
}

struct NowPlayingWidgetBackdrop: Codable, Equatable, Sendable {
    let red: Double
    let green: Double
    let blue: Double
}

struct NowPlayingWidgetTrack: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let title: String
    let artist: String
    let artworkFileName: String?
    let backdrop: NowPlayingWidgetBackdrop?
}

enum NowPlayingWidgetSourceKind: String, Codable, Equatable, Sendable {
    case queue
    case dailyFallback
    case favoritesFallback
    case localFallback
    case empty
}

struct NowPlayingWidgetSnapshot: Codable, Equatable, Sendable {
    static let currentVersion = 1

    let version: Int
    let updatedAt: Date
    let sourceKind: NowPlayingWidgetSourceKind
    let current: NowPlayingWidgetTrack?

    static let empty = NowPlayingWidgetSnapshot(
        version: currentVersion,
        updatedAt: .distantPast,
        sourceKind: .empty,
        current: nil
    )

    static let preview = NowPlayingWidgetSnapshot(
        version: currentVersion,
        updatedAt: Date(),
        sourceKind: .queue,
        current: NowPlayingWidgetTrack(
            id: "preview-current",
            title: "星夜巡航",
            artist: "陈粒",
            artworkFileName: nil,
            backdrop: NowPlayingWidgetBackdrop(red: 0.25, green: 0.24, blue: 0.62)
        )
    )
}

enum NowPlayingWidgetStore {
    private static let directoryName = "NowPlayingWidget"
    private static let snapshotFileName = "snapshot.json"
    private static let artworkDirectoryName = "Artwork"
    private final class LegacyCleanupTracker: @unchecked Sendable {
        private let lock = NSLock()
        private var cleanedPaths: Set<String> = []

        func markFirstAttempt(path: String) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return cleanedPaths.insert(path).inserted
        }
    }

    private static let legacyCleanupTracker = LegacyCleanupTracker()

    static func sharedContainerURL(appGroupID: String = NowPlayingWidgetConstants.appGroupID,
                                   fileManager: FileManager = .default) -> URL? {
        fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }

    static func widgetDirectoryURL(baseURL: URL? = nil,
                                   fileManager: FileManager = .default) -> URL? {
        guard let root = baseURL ?? sharedContainerURL(fileManager: fileManager) else { return nil }
        return root
            .appending(path: "Library", directoryHint: .isDirectory)
            .appending(path: "Application Support", directoryHint: .isDirectory)
            .appending(path: directoryName, directoryHint: .isDirectory)
    }

    private static func legacyWidgetDirectoryURL(baseURL: URL? = nil,
                                                 fileManager: FileManager = .default) -> URL? {
        guard let root = baseURL ?? sharedContainerURL(fileManager: fileManager) else { return nil }
        return root
            .appending(path: "Library", directoryHint: .isDirectory)
            .appending(path: "Caches", directoryHint: .isDirectory)
            .appending(path: directoryName, directoryHint: .isDirectory)
    }

    private static func removeLegacyDirectoryIfNeeded(baseURL: URL?, fileManager: FileManager) {
        guard let legacyDirectory = legacyWidgetDirectoryURL(baseURL: baseURL, fileManager: fileManager) else {
            return
        }
        let path = legacyDirectory.standardizedFileURL.path
        let shouldClean = legacyCleanupTracker.markFirstAttempt(path: path)
        guard shouldClean, fileManager.fileExists(atPath: path) else { return }
        try? fileManager.removeItem(at: legacyDirectory)
    }

    static func snapshotURL(baseURL: URL? = nil, fileManager: FileManager = .default) -> URL? {
        widgetDirectoryURL(baseURL: baseURL, fileManager: fileManager)?
            .appending(path: snapshotFileName, directoryHint: .notDirectory)
    }

    static func artworkDirectoryURL(baseURL: URL? = nil, fileManager: FileManager = .default) -> URL? {
        widgetDirectoryURL(baseURL: baseURL, fileManager: fileManager)?
            .appending(path: artworkDirectoryName, directoryHint: .isDirectory)
    }

    static func artworkFileURL(named fileName: String?, baseURL: URL? = nil,
                               fileManager: FileManager = .default) -> URL? {
        guard let fileName, !fileName.isEmpty,
              !fileName.contains("/"), !fileName.contains("\\"), fileName != ".", fileName != "..",
              let dir = artworkDirectoryURL(baseURL: baseURL, fileManager: fileManager) else { return nil }
        let url = dir.appending(path: fileName, directoryHint: .notDirectory)
        return fileManager.fileExists(atPath: url.path) ? url : nil
    }

    static func readSnapshot(baseURL: URL? = nil, fileManager: FileManager = .default) -> NowPlayingWidgetSnapshot {
        guard let url = snapshotURL(baseURL: baseURL, fileManager: fileManager),
              let data = try? Data(contentsOf: url) else {
            return .empty
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let snapshot = try? decoder.decode(NowPlayingWidgetSnapshot.self, from: data),
              snapshot.version == NowPlayingWidgetSnapshot.currentVersion else {
            return .empty
        }
        return snapshot
    }

    @discardableResult
    static func writeSnapshot(_ snapshot: NowPlayingWidgetSnapshot, baseURL: URL? = nil,
                              fileManager: FileManager = .default) -> Bool {
        guard let directory = widgetDirectoryURL(baseURL: baseURL, fileManager: fileManager),
              let url = snapshotURL(baseURL: baseURL, fileManager: fileManager) else {
            return false
        }
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            var dirToExclude = directory
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = true
            try? dirToExclude.setResourceValues(resourceValues)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(snapshot)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            removeLegacyDirectoryIfNeeded(baseURL: baseURL, fileManager: fileManager)
            return true
        } catch {
            return false
        }
    }

    static func pruneArtwork(keeping fileNames: Set<String>, baseURL: URL? = nil,
                             fileManager: FileManager = .default) {
        guard let dir = artworkDirectoryURL(baseURL: baseURL, fileManager: fileManager),
              let files = try? fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return
        }
        for file in files where !fileNames.contains(file.lastPathComponent) {
            try? fileManager.removeItem(at: file)
        }
    }
}
