import Foundation
import Observation

struct ScannedBackingAsset: Equatable, Sendable {
    let relativePath: String
    let artworkURL: URL?
    let artworkBackdrop: AlbumArtworkBackdrop?
    let duration: Int
    let year: Int?
    let provenance: LocalTrackProvenance?
}

struct OfflineBacking: Equatable {
    let logicalID: String
    let ownerID: String
    let remoteSongID: Int64
    let relativePath: String
    let lyricsRelativePath: String?
    let qualityRawValue: String?
    let downloadedAt: Date
    let song: LibrarySongItem
}

/// Orthogonal store mapping stable logical song IDs (`netease:<owner>:<song>`) to their physical
/// offline backing files without mutating `LibrarySongItem.id`.
///
/// Enforces strict account isolation: only backings belonging to `activeOwnerID` are exposed for
/// playback/UI/downloaded views, while `ownedBackingPaths` tracks all owned download files across
/// accounts so `LocalLibraryRuntime` never leaks another user's downloaded files into `localSongs`.
@MainActor @Observable
final class OfflineBackingRegistry {
    @ObservationIgnored private var perIDObservation = ObservationRegistrar()
    private(set) var activeOwnerID: String?
    @ObservationIgnored private var backingStorage: [String: OfflineBacking] = [:]
    private(set) var activeBackingsRevision: UInt64 = 0
    private(set) var activeSongs: [LibrarySongItem] = []
    private(set) var ownedBackingPaths: Set<String> = []
    private(set) var legacyPathToLogicalID: [String: String] = [:]
    private(set) var scannedAssetsByPath: [String: ScannedBackingAsset] = [:]
    @ObservationIgnored private var recordOwnedPathToLogicalID: [String: String] = [:]
    @ObservationIgnored private var scannedOwnedPathToLogicalID: [String: String] = [:]

    var activeBackingsByID: [String: OfflineBacking] {
        _ = activeBackingsRevision
        return backingStorage
    }

    subscript(logicalID: String) -> OfflineBacking? {
        perIDObservation.access(self, keyPath: \.[logicalID])
        return backingStorage[logicalID]
    }

    func backing(for logicalID: String) -> OfflineBacking? {
        self[logicalID]
    }

    func hasBacking(for logicalID: String) -> Bool {
        self[logicalID] != nil
    }

    func song(for logicalID: String) -> LibrarySongItem? {
        self[logicalID]?.song
    }

    func relativePath(for logicalID: String) -> String? {
        self[logicalID]?.relativePath
    }

    func audioURL(for logicalID: String, root: URL) -> URL? {
        guard let path = backingStorage[logicalID]?.relativePath else { return nil }
        let url = root.appending(path: path)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func lyricsURL(for logicalID: String, root: URL) -> URL? {
        guard let path = backingStorage[logicalID]?.lyricsRelativePath else { return nil }
        let url = root.appending(path: path)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func isOwnedBackingPath(_ relativePath: String, provenance: LocalTrackProvenance? = nil) -> Bool {
        if ownedBackingPaths.contains(relativePath) { return true }
        if provenance?.canonicalOnlineID != nil { return true }
        if let scanned = scannedAssetsByPath[relativePath], scanned.provenance?.canonicalOnlineID != nil {
            return true
        }
        return false
    }

    func scannedAsset(at relativePath: String) -> ScannedBackingAsset? {
        scannedAssetsByPath[relativePath]
    }

    func updateScannedAssets(_ assets: [String: ScannedBackingAsset]) {
        guard scannedAssetsByPath != assets else { return }
        scannedAssetsByPath = assets
        var nextScannedOwned: [String: String] = [:]
        for (path, asset) in assets {
            if let canonicalID = asset.provenance?.canonicalOnlineID {
                nextScannedOwned[path] = canonicalID
            }
        }
        scannedOwnedPathToLogicalID = nextScannedOwned
        rebuildOwnedPathIndexes()
    }

    func update(
        activeOwnerID: String?,
        activeBackings: [String: OfflineBacking],
        allOwnedPathToLogicalID: [String: String]
    ) {
        if self.activeOwnerID != activeOwnerID {
            self.activeOwnerID = activeOwnerID
        }
        recordOwnedPathToLogicalID = allOwnedPathToLogicalID
        rebuildOwnedPathIndexes()

        let filtered = activeBackings.filter { key, value in
            guard let activeOwnerID else { return false }
            return key == value.logicalID && value.ownerID == activeOwnerID
        }
        applyActiveBackings(filtered)
    }

    func removeBackings(logicalIDs: Set<String>, removedPaths: Set<String>) {
        guard !logicalIDs.isEmpty || !removedPaths.isEmpty else { return }
        if !removedPaths.isEmpty {
            for path in removedPaths {
                recordOwnedPathToLogicalID.removeValue(forKey: path)
                scannedOwnedPathToLogicalID.removeValue(forKey: path)
                scannedAssetsByPath.removeValue(forKey: path)
            }
            rebuildOwnedPathIndexes()
        }
        guard !logicalIDs.isEmpty else { return }
        var next = backingStorage
        var changed = false
        for id in logicalIDs where next.removeValue(forKey: id) != nil {
            changed = true
        }
        if changed {
            applyActiveBackings(next)
        }
    }

    private func applyActiveBackings(_ next: [String: OfflineBacking]) {
        let old = backingStorage
        let removedKeys = old.keys.filter { next[$0] == nil }
        let updatedKeys = next.keys.filter { old[$0] != next[$0] }
        guard !removedKeys.isEmpty || !updatedKeys.isEmpty else { return }
        for id in removedKeys {
            _ = perIDObservation.withMutation(of: self, keyPath: \.[id]) {
                backingStorage.removeValue(forKey: id)
            }
        }
        for id in updatedKeys {
            perIDObservation.withMutation(of: self, keyPath: \.[id]) {
                backingStorage[id] = next[id]
            }
        }
        activeBackingsRevision &+= 1
        let sortedSongs = backingStorage.values.sorted { lhs, rhs in
            if lhs.downloadedAt != rhs.downloadedAt { return lhs.downloadedAt > rhs.downloadedAt }
            return lhs.logicalID < rhs.logicalID
        }.map(\.song)
        if activeSongs != sortedSongs {
            activeSongs = sortedSongs
        }
    }

    private func rebuildOwnedPathIndexes() {
        var combined = scannedOwnedPathToLogicalID
        // Authoritative download index records take precedence over scanned tags.
        for (path, logicalID) in recordOwnedPathToLogicalID {
            combined[path] = logicalID
        }
        if legacyPathToLogicalID != combined {
            legacyPathToLogicalID = combined
        }
        let nextPaths = Set(combined.keys)
        if ownedBackingPaths != nextPaths {
            ownedBackingPaths = nextPaths
        }
    }
}
