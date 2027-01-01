import SwiftUI

struct PinnedOrderID: Hashable, Codable {
    enum Kind: String, Codable { case playlist, album, artist }
    let kind: Kind
    let id: String
    let ownerID: String?

    init(kind: Kind, id: String, ownerID: String? = nil) {
        self.kind = kind
        self.id = id
        self.ownerID = ownerID
    }

}

@MainActor @Observable
final class PinnedOrderStore {
    private(set) var order: [PinnedOrderID] {
        didSet { ranksByID = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset) }) }
    }
    @ObservationIgnored private var ranksByID: [PinnedOrderID: Int] = [:]
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let key: String
    @ObservationIgnored private let canWrite: Bool

    init(defaults: UserDefaults = .standard, key: String = AppDefaultsKey.pinnedShelfOrder) {
        self.defaults = defaults
        self.key = key
        if let stored = defaults.object(forKey: key) {
            if let data = stored as? Data, let decoded = try? JSONDecoder().decode([PinnedOrderID].self, from: data) {
                var seen = Set<PinnedOrderID>()
                order = decoded.filter { seen.insert($0).inserted }
                canWrite = true
            } else {
                order = []
                canWrite = false
            }
        } else {
            order = []
            canWrite = true
        }
        ranksByID = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset) })
    }

    func ordered<T>(_ items: [T], id: (T) -> PinnedOrderID?) -> [T] {
        _ = order
        let ranks = ranksByID
        guard !ranks.isEmpty, items.count > 1 else { return items }
        return items.enumerated().sorted { lhs, rhs in
            let left = id(lhs.element).flatMap { ranks[$0] } ?? Int.max
            let right = id(rhs.element).flatMap { ranks[$0] } ?? Int.max
            return left == right ? lhs.offset < rhs.offset : left < right
        }.map(\.element)
    }

    @discardableResult
    func reorder(visible: [PinnedOrderID], to requested: [PinnedOrderID]) -> Bool {
        let visibleSet = Set(visible)
        guard canWrite, visible.count == visibleSet.count, requested.count == visible.count,
              Set(requested) == visibleSet else { return false }
        let saved = Set(order)
        let all = order + visible.filter { !saved.contains($0) }
        var next = 0
        let updated = all.map { id in
            guard visibleSet.contains(id) else { return id }
            defer { next += 1 }
            return requested[next]
        }
        guard let data = try? JSONEncoder().encode(updated) else { return false }
        defaults.set(data, forKey: key)
        order = updated
        return true
    }
}

@MainActor @Observable
final class LibrarySelectionSet {
    private(set) var ids: Set<String> { didSet { if let key { defaults.set(Array(ids), forKey: key) } } }
    private let key: String?
    private let defaults: UserDefaults

    init(ids: Set<String>, key: String? = nil, defaults: UserDefaults = .standard) {
        self.key = key
        self.defaults = defaults
        self.ids = key.flatMap { defaults.stringArray(forKey: $0) }.map(Set.init) ?? ids
    }

    func toggle(_ id: String) {
        if ids.contains(id) { ids.remove(id) } else { ids.insert(id) }
    }

    func insert(_ id: String) { ids.insert(id) }
    func remove(_ id: String) { ids.remove(id) }
}

@MainActor
final class LocalAlbumIndex {
    let items: [LibraryShelfItem]
    let itemsByID: [String: LibraryShelfItem]
    let songIDsByAlbum: [String: [String]]
    let albumIDsByArtist: [String: [String]]

    init(songs: [LibrarySongItem]) {
        let groups = Dictionary(grouping: songs, by: \.albumID)
        var items: [LibraryShelfItem] = []
        var songIDs: [String: [String]] = [:]
        var artistAlbums: [String: [String]] = [:]
        for id in groups.keys.sorted() {
            let members = groups[id, default: []].sorted(by: LibrarySongItem.albumOrder)
            guard let first = members.first, !LibraryMetadataPlaceholder.isMissing(first.album) else { continue }
            var credits: [String] = []
            var seenCredits: Set<String>?
            var ids: [String] = []
            ids.reserveCapacity(members.count)
            var addedOrder = first.addedOrder
            var year: Int?
            for member in members {
                let artist = member.albumArtist
                if seenCredits?.insert(artist).inserted ?? !credits.contains(artist) {
                    credits.append(artist)
                    // Avoid allocating a set for the usual album with only a few artists.
                    if credits.count == 16 { seenCredits = Set(credits) }
                }
                addedOrder = max(addedOrder, member.addedOrder)
                year = year ?? member.year
                ids.append(member.id)
            }
            items.append(LibraryShelfItem(id: id, title: first.album, subtitle: credits.joined(separator: " / "),
                                          artwork: first.artwork, route: .album(id),
                                          addedOrder: addedOrder, year: year,
                                          albumBackdrop: first.artworkBackdrop))
            songIDs[id] = ids
            for artist in credits { artistAlbums[artist, default: []].append(id) }
        }
        self.items = items
        itemsByID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        songIDsByAlbum = songIDs
        albumIDsByArtist = artistAlbums
    }

    static func hasSameMetadata(_ lhs: [LibrarySongItem], _ rhs: [LibrarySongItem]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).allSatisfy { a, b in
            a.id == b.id && a.albumID == b.albumID && a.album == b.album && a.albumArtist == b.albumArtist
                && a.trackNumber == b.trackNumber && a.discNumber == b.discNumber
                && a.artwork == b.artwork && a.artworkBackdrop == b.artworkBackdrop && a.addedOrder == b.addedOrder
                && a.year == b.year
        }
    }
}

@MainActor
private final class SongCatalogPartition: Observable {
    struct Entry: Equatable {
        let song: LibrarySongItem
        let sourceIndex: Int
        var visibleIndex: Int?
        var hasDuplicates = false
    }

    private var observation: ObservationRegistrar?
    private var entries: [String: Entry] = [:]
    private(set) var visible: [LibrarySongItem] = []
    private(set) var favorites: [LibrarySongItem] = []

    subscript(id: String) -> Entry? {
        if observation == nil { observation = ObservationRegistrar() }
        observation?.access(self, keyPath: \.[id])
        return entries[id]
    }

    func sourceIndex(for id: String) -> Int? { entries[id]?.sourceIndex }

    func firstVisibleSong(id: String, excludingAlbums: Set<String>) -> LibrarySongItem? {
        guard let entry = entries[id], let index = entry.visibleIndex else { return nil }
        let song = visible[index]
        if song.isOnline || !excludingAlbums.contains(song.albumID) { return song }
        guard entry.hasDuplicates else { return nil }
        return visible[(index + 1)...].first {
            $0.id == id && ($0.isOnline || !excludingAlbums.contains($0.albumID))
        }
    }

    func replace(_ tracks: [LibrarySongItem], after preceding: SongCatalogPartition? = nil) {
        var next: [String: Entry] = [:]
        var visible: [LibrarySongItem] = []
        var favorites: [LibrarySongItem] = []
        next.reserveCapacity(tracks.count)
        visible.reserveCapacity(tracks.count)
        for (index, track) in tracks.enumerated() where preceding?.entries[track.id] == nil {
            if next[track.id] == nil {
                next[track.id] = Entry(song: track, sourceIndex: index, visibleIndex: visible.count)
                visible.append(track)
                if track.isFavorite { favorites.append(track) }
            } else {
                next[track.id]?.hasDuplicates = true
            }
        }
        replaceEntries(next)
        self.visible = visible
        self.favorites = favorites
    }

    private func replaceEntries(_ next: [String: Entry]) {
        guard let observation else {
            entries = next
            return
        }
        for id in entries.keys where next[id] == nil {
            observation.withMutation(of: self, keyPath: \.[id]) { entries[id] = nil }
        }
        for (id, entry) in next {
            let previous = entries[id]
            if previous?.song != entry.song || previous?.song.artworkIdentity != entry.song.artworkIdentity
                || (previous?.visibleIndex == nil) != (entry.visibleIndex == nil) {
                observation.withMutation(of: self, keyPath: \.[id]) { entries[id] = entry }
            } else if previous != entry {
                entries[id] = entry
            }
        }
    }

    func updateFavorite(_ song: LibrarySongItem, entry: Entry, visibleIndex: Int) {
        let replacement = Entry(song: song, sourceIndex: entry.sourceIndex, visibleIndex: visibleIndex)
        if let observation {
            observation.withMutation(of: self, keyPath: \.[song.id]) { entries[song.id] = replacement }
        } else {
            entries[song.id] = replacement
        }
        visible[visibleIndex] = song
        if song.isFavorite {
            let insertion = favorites.firstIndex { (entries[$0.id]?.sourceIndex ?? .max) > entry.sourceIndex }
            favorites.insert(song, at: insertion ?? favorites.endIndex)
        } else {
            favorites.removeAll { $0.id == song.id }
        }
    }
}

@MainActor
protocol ManagedDownloadQuerying: PlaybackOfflineSongProviding {
    func offlineBacking(for songID: String) -> OfflineBacking?
    func hasOfflineBacking(for songID: String) -> Bool
    func isOwnedBackingPath(_ relativePath: String, provenance: LocalTrackProvenance?) -> Bool
}

@MainActor
protocol SongFavoriteHandling {
    func setOnlineSongFavorite(id: String, isFavorite: Bool)
}

@MainActor
protocol SongLibraryObserving: AnyObject {
    func songLibraryDidChangeFavorite(songID: String, isFavorite: Bool)
    func songLibraryDidUpdateArtwork()
}

extension SongLibraryObserving {
    func songLibraryDidChangeFavorite(songID: String, isFavorite: Bool) {}
    func songLibraryDidUpdateArtwork() {}
}

@MainActor @Observable
final class SongLibrary {
    private(set) var songs: [LibrarySongItem]
    var localSongs: [LibrarySongItem] { songs }
    private(set) var albumIndex = LocalAlbumIndex(songs: [])
    @ObservationIgnored private var onlineSongsByID: [String: LibrarySongItem] = [:]
    private(set) var onlineSongs: [LibrarySongItem] = [] {
        didSet {
            onlineSongsByID = Dictionary(onlineSongs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            rebuildCatalog()
        }
    }
    @ObservationIgnored private var offlineBackedSongsByID: [String: LibrarySongItem] = [:]
    private(set) var offlineBackedSongs: [LibrarySongItem] = []
    private(set) var externalSongs: [LibrarySongItem] = []
    private struct ExternalSongSource {
        let songs: [LibrarySongItem]
        let indexes: [String: [Int]]

        init(_ songs: [LibrarySongItem]) {
            self.songs = songs
            indexes = Dictionary(grouping: songs.indices, by: { songs[$0].id })
        }
    }
    @ObservationIgnored private var externalSources: [String: ExternalSongSource] = [:]
    @ObservationIgnored private var observers: [WeakSongLibraryObserver] = []
    private let retained = SongCatalogPartition()
    private let browsing = SongCatalogPartition()
    @ObservationIgnored private var mergedSongs: [LibrarySongItem]?
    var allSongs: [LibrarySongItem] {
        access(keyPath: \.allSongs)
        if let mergedSongs { return mergedSongs }
        let combined = retained.visible + browsing.visible
        mergedSongs = combined
        return combined
    }
    private(set) var favoriteSongs: [LibrarySongItem] = []
    @ObservationIgnored private(set) var catalogRevision = 0
    @ObservationIgnored private var downloadQueries: (any ManagedDownloadQuerying)?
    @ObservationIgnored private var favoriteHandler: (any SongFavoriteHandling)?

    private struct WeakSongLibraryObserver {
        let id: ObjectIdentifier
        weak var value: (any SongLibraryObserving)?
    }

    func addObserver(_ observer: any SongLibraryObserving) {
        let id = ObjectIdentifier(observer)
        observers.removeAll { $0.value == nil || $0.id == id }
        observers.append(WeakSongLibraryObserver(id: id, value: observer))
    }

    func removeObserver(_ observer: any SongLibraryObserving) {
        let id = ObjectIdentifier(observer)
        observers.removeAll { $0.value == nil || $0.id == id }
    }

    private func notifyFavoriteChange(songID: String, isFavorite: Bool) {
        observers.removeAll { $0.value == nil }
        for box in observers {
            box.value?.songLibraryDidChangeFavorite(songID: songID, isFavorite: isFavorite)
        }
    }

    private func notifyArtworkUpdated() {
        observers.removeAll { $0.value == nil }
        for box in observers {
            box.value?.songLibraryDidUpdateArtwork()
        }
    }

    func offlineBacking(for songID: String) -> OfflineBacking? {
        downloadQueries?.offlineBacking(for: songID)
    }

    func hasOfflineBacking(for songID: String) -> Bool {
        downloadQueries?.hasOfflineBacking(for: songID) ?? false
    }

    /// Atomically binds managed-download and favorite services and explicitly refreshes
    /// catalog partitions without relying on property `didSet` side effects.
    func configureServices(
        downloads: (any ManagedDownloadQuerying)?,
        favorites: (any SongFavoriteHandling)?
    ) {
        let hadDownloads = downloadQueries != nil
        downloadQueries = downloads
        favoriteHandler = favorites
        if hadDownloads || downloads != nil, !songs.isEmpty || !onlineSongs.isEmpty || !offlineBackedSongs.isEmpty || !externalSongs.isEmpty {
            rebuildCatalog()
        }
    }

    func refreshDownloadPresentation() { rebuildCatalog() }

    private func localAlbumSongs(local: [LibrarySongItem], offlineBacked: [LibrarySongItem]) -> [LibrarySongItem] {
        let downloads = downloadQueries
        let pureLocal = local.filter {
            $0.onlineAlbumID == nil
                && !(downloads?.isOwnedBackingPath($0.id, provenance: nil) ?? false)
                && !LibraryMetadataPlaceholder.isMissing($0.album)
        }
        let unmatchedCloud = offlineBacked.filter {
            $0.onlineAlbumID == nil && !LibraryMetadataPlaceholder.isMissing($0.album)
        }
        return pureLocal + unmatchedCloud
    }

    private func setLocalSongs(_ updated: [LibrarySongItem]) -> Bool {
        guard songs != updated else { return false }
        let previousLocalAlbumSongs = localAlbumSongs(local: songs, offlineBacked: offlineBackedSongs)
        let updatedLocalAlbumSongs = localAlbumSongs(local: updated, offlineBacked: offlineBackedSongs)
        let albumMetadataChanged = !LocalAlbumIndex.hasSameMetadata(previousLocalAlbumSongs, updatedLocalAlbumSongs)
        songs = updated
        if albumMetadataChanged {
            albumIndex = LocalAlbumIndex(songs: updatedLocalAlbumSongs)
        }
        return true
    }

    private func setOfflineBackedSongs(_ updated: [LibrarySongItem]) -> Bool {
        var seen = Set<String>()
        let deduplicated = updated.filter { $0.isOnline && seen.insert($0.id).inserted }
        guard offlineBackedSongs != deduplicated else { return false }
        let previousLocalAlbumSongs = localAlbumSongs(local: songs, offlineBacked: offlineBackedSongs)
        let updatedLocalAlbumSongs = localAlbumSongs(local: songs, offlineBacked: deduplicated)
        let albumMetadataChanged = !LocalAlbumIndex.hasSameMetadata(previousLocalAlbumSongs, updatedLocalAlbumSongs)
        offlineBackedSongs = deduplicated
        offlineBackedSongsByID = Dictionary(deduplicated.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if albumMetadataChanged {
            albumIndex = LocalAlbumIndex(songs: updatedLocalAlbumSongs)
        }
        return true
    }

    func replaceOfflineBacked(_ songs: [LibrarySongItem]) {
        applyBatch(offlineBackedSongs: songs)
    }

    func removeLocalSongs(ids: Set<String>, forceCatalogRefresh: Bool = false) {
        guard !ids.isEmpty || forceCatalogRefresh else { return }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            let updated = ids.isEmpty ? songs : songs.filter { !ids.contains($0.id) }
            if setLocalSongs(updated) || forceCatalogRefresh { rebuildCatalog() }
        }
    }

    func applyBatch(offlineBackedSongs backedValues: [LibrarySongItem]? = nil,
                    externalSongs externalValues: [LibrarySongItem]? = nil,
                    externalSource: String = "home",
                    forceCatalogRefresh: Bool = false) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            var retainedChanged = forceCatalogRefresh
            if let backedValues {
                retainedChanged = setOfflineBackedSongs(backedValues) || retainedChanged
            }
            var externalChanged = false
            if let externalValues, externalSources[externalSource]?.songs != externalValues {
                externalSources[externalSource] = ExternalSongSource(externalValues)
                var seen = Set<String>()
                let updated = externalSources.keys.sorted().flatMap { externalSources[$0]?.songs ?? [] }
                    .filter { $0.isOnline && seen.insert($0.id).inserted }
                if externalSongs != updated {
                    externalSongs = updated
                    externalChanged = true
                }
            }
            if retainedChanged || externalChanged { rebuildCatalog(retainedChanged: retainedChanged) }
        }
    }

    func song(id: String) -> LibrarySongItem? {
        (retained[id] ?? browsing[id])?.song
    }

    func localSong(id: String) -> LibrarySongItem? {
        guard let index = retained.sourceIndex(for: id), songs.indices.contains(index) else { return nil }
        return songs[index]
    }

    func visibleSong(id: String) -> LibrarySongItem? {
        guard let entry = retained[id] ?? browsing[id], entry.visibleIndex != nil else { return nil }
        return entry.song
    }

    func firstVisibleSong(id: String, excludingAlbums: Set<String>) -> LibrarySongItem? {
        retained.firstVisibleSong(id: id, excludingAlbums: excludingAlbums)
            ?? browsing.firstVisibleSong(id: id, excludingAlbums: excludingAlbums)
    }

    private static func mergingOfflineBacking(_ backed: LibrarySongItem, into online: LibrarySongItem) -> LibrarySongItem {
        var merged = online
        merged.unavailabilityReason = nil
        if let url = backed.artworkURL, url.isFileURL {
            merged.artwork = backed.artwork
            merged.artworkURL = url
            merged.artworkData = backed.artworkData
            if let backdrop = backed.artworkBackdrop { merged.artworkBackdrop = backdrop }
        } else if let data = backed.artworkData, !data.isEmpty, merged.artworkURL == nil {
            merged.artwork = backed.artwork
            merged.artworkData = data
            if let backdrop = backed.artworkBackdrop { merged.artworkBackdrop = backdrop }
        }
        if merged.year == nil { merged.year = backed.year }
        if merged.albumDirectory == nil { merged.albumDirectory = backed.albumDirectory }
        if merged.onlineAlbumID == nil { merged.onlineAlbumID = backed.onlineAlbumID }
        if merged.artistReferences.isEmpty { merged.artistReferences = backed.artistReferences }
        if merged.addedOrder == 0 { merged.addedOrder = backed.addedOrder }
        return merged
    }

    private func mergedRetainedOnlineSongs() -> [LibrarySongItem] {
        guard !offlineBackedSongs.isEmpty else { return onlineSongs }
        var result: [LibrarySongItem] = []
        result.reserveCapacity(onlineSongs.count + offlineBackedSongs.count)
        var seen = Set<String>()
        for song in onlineSongs {
            seen.insert(song.id)
            if let backed = offlineBackedSongsByID[song.id] {
                result.append(Self.mergingOfflineBacking(backed, into: song))
            } else {
                result.append(song)
            }
        }
        for backed in offlineBackedSongs where seen.insert(backed.id).inserted {
            result.append(backed)
        }
        return result
    }

    private func rebuildCatalog(retainedChanged: Bool = true) {
        let oldRetained = retained.visible
        let oldBrowsing = browsing.visible
        let oldRetainedFavorites = retained.favorites
        let oldBrowsingFavorites = browsing.favorites
        if retainedChanged {
            retained.replace(songs + mergedRetainedOnlineSongs())
        }
        browsing.replace(externalSongs, after: retained)
        if (retainedChanged && oldRetained != retained.visible) || oldBrowsing != browsing.visible {
            withMutation(keyPath: \.allSongs) { mergedSongs = nil }
            catalogRevision &+= 1
        }
        if (retainedChanged && oldRetainedFavorites != retained.favorites) || oldBrowsingFavorites != browsing.favorites {
            favoriteSongs = Self.orderedFavorites(retained.favorites + browsing.favorites)
        }
    }

    func replaceExternalSongs(_ values: [LibrarySongItem], source: String = "home") {
        applyBatch(externalSongs: values, externalSource: source)
    }

    private let defaults: UserDefaults
    init(songs: [LibrarySongItem], defaults: UserDefaults = .standard) {
        self.songs = []
        self.defaults = defaults
        replace(songs)
    }

    func replace(_ songs: [LibrarySongItem]) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            let dates = defaults.dictionary(forKey: AppDefaultsKey.favoriteSongDates) as? [String: Double] ?? [:]
            let updated = songs.map { song in
                var song = song
                if song.isFavorite { song.favoriteAddedAt = dates[song.id].map(Date.init(timeIntervalSince1970:)) }
                return song
            }
            if setLocalSongs(updated) { rebuildCatalog() }
        }
    }

    @discardableResult
    func replaceOnline(_ songs: [LibrarySongItem]) -> Bool {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        return withTransaction(transaction) {
            var seen: Set<String> = []
            let updated = songs.filter { $0.isOnline && seen.insert($0.id).inserted }
            guard onlineSongs != updated else { return false }
            onlineSongs = updated
            return true
        }
    }

    func updateOnlineFavorites(_ replacements: [String: LibrarySongItem], order: [String]) {
        guard !onlineSongs.isEmpty || !replacements.isEmpty else { return }
        let existingIDs = Set(onlineSongs.map(\.id))
        var changed: [LibrarySongItem] = []
        changed.reserveCapacity(onlineSongs.count + replacements.count)
        for song in onlineSongs { changed.append(replacements[song.id] ?? song) }
        for song in replacements.values where song.isOnline && !existingIDs.contains(song.id) {
            changed.append(song)
        }
        let positions = Dictionary(order.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
        let updated = changed.sorted { lhs, rhs in
            let a = positions[lhs.id], b = positions[rhs.id]
            if let a, let b { return a < b }
            if a != nil { return true }
            if b != nil { return false }
            return (lhs.onlineSongID ?? 0) < (rhs.onlineSongID ?? 0)
        }
        if onlineSongs != updated { onlineSongs = updated }
    }

    func updateOnlineArtwork(_ replacements: [String: LibrarySongItem], source: String? = nil) {
        guard !replacements.isEmpty else { return }
        var changed = false
        if let source {
            if let snapshot = externalSources[source] {
                for (id, replacement) in replacements {
                    for index in snapshot.indexes[id] ?? [] {
                        changed = snapshot.songs[index].publishArtwork(from: replacement) || changed
                    }
                    changed = browsing[id]?.song.publishArtwork(from: replacement) == true || changed
                    changed = retained[id]?.song.publishArtwork(from: replacement) == true || changed
                    changed = onlineSongsByID[id]?.publishArtwork(from: replacement) == true || changed
                }
            } else {
                for (id, replacement) in replacements {
                    changed = browsing[id]?.song.publishArtwork(from: replacement) == true || changed
                    changed = retained[id]?.song.publishArtwork(from: replacement) == true || changed
                    changed = onlineSongsByID[id]?.publishArtwork(from: replacement) == true || changed
                }
            }
            if changed { notifyArtworkUpdated() }
            return
        }
        for (id, replacement) in replacements {
            changed = onlineSongsByID[id]?.publishArtwork(from: replacement) == true || changed
            if let backed = offlineBackedSongsByID[id], backed.artworkURL == nil {
                changed = backed.publishArtwork(from: replacement) || changed
            }
            changed = retained[id]?.song.publishArtwork(from: replacement) == true || changed
            changed = browsing[id]?.song.publishArtwork(from: replacement) == true || changed
        }
        if changed { notifyArtworkUpdated() }
    }

    static func orderedFavorites(_ songs: [LibrarySongItem]) -> [LibrarySongItem] {
        songs.enumerated().filter { $0.element.isFavorite }.sorted { lhs, rhs in
            switch (lhs.element.favoriteAddedAt, rhs.element.favoriteAddedAt) {
            case let (a?, b?) where a != b: return a > b
            case (_?, nil): return true
            case (nil, _?): return false
            default: return lhs.offset < rhs.offset
            }
        }.map(\.element)
    }

    func setFavorite(_ id: String, _ value: Bool) {
        if OnlineSongIdentity.parse(id) != nil {
            favoriteHandler?.setOnlineSongFavorite(id: id, isFavorite: value)
            return
        }
        guard let entry = retained[id], songs.indices.contains(entry.sourceIndex),
              entry.song.isFavorite != value else { return }
        var updated = entry.song
        updated.isFavorite = value
        var ids = Set(defaults.stringArray(forKey: AppDefaultsKey.favoriteSongs) ?? [])
        if value { ids.insert(id) } else { ids.remove(id) }
        defaults.set(Array(ids), forKey: AppDefaultsKey.favoriteSongs)
        var dates = defaults.dictionary(forKey: AppDefaultsKey.favoriteSongDates) as? [String: Double] ?? [:]
        let date = value ? Date() : nil
        dates[id] = date?.timeIntervalSince1970
        defaults.set(dates, forKey: AppDefaultsKey.favoriteSongDates)
        updated.favoriteAddedAt = date
        songs[entry.sourceIndex] = updated
        guard !entry.hasDuplicates, let index = entry.visibleIndex else {
            rebuildCatalog()
            notifyFavoriteChange(songID: id, isFavorite: value)
            return
        }
        retained.updateFavorite(updated, entry: entry, visibleIndex: index)
        withMutation(keyPath: \.allSongs) { mergedSongs?[index] = updated }
        catalogRevision &+= 1
        if let date {
            let insertion = favoriteSongs.firstIndex { other in
                guard let otherDate = other.favoriteAddedAt else { return true }
                if date != otherDate { return date > otherDate }
                return entry.sourceIndex < (retained[other.id]?.sourceIndex ?? .max)
            }
            favoriteSongs.insert(updated, at: insertion ?? favoriteSongs.endIndex)
        } else {
            favoriteSongs.removeAll { $0.id == id }
        }
        notifyFavoriteChange(songID: id, isFavorite: value)
    }

    func toggleFavorite(_ id: String) {
        guard let song = song(id: id) else { return }
        setFavorite(id, !song.isFavorite)
    }

    func togglePin(_ id: String) {
        guard let index = songs.firstIndex(where: { $0.id == id }) else { return }
        songs[index].isPinned.toggle()
        rebuildCatalog()
        LocalLibraryRuntime.setFlag(id, value: songs[index].isPinned, key: AppDefaultsKey.pinnedSongs, defaults: defaults)
    }

    func delete(_ id: String) {
        LocalLibraryRuntime.setFlag(id, value: true, key: AppDefaultsKey.hiddenSongs, defaults: defaults)
        if setLocalSongs(songs.filter { $0.id != id }) { rebuildCatalog() }
    }
}
