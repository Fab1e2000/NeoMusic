import Foundation
import Observation

extension LibraryArtistIdentity {
    var onlineRoute: LibraryRoute? {
        guard case .catalog(let id, _) = self, let number = CatalogRouteIdentity.parseArtistID(id), number > 0 else { return nil }
        return .artist(id)
    }

    func belongs(to owner: String?) -> Bool {
        switch self {
        case .local: true
        case .catalog(_, let ownerID): ownerID == owner
        }
    }
}

@MainActor @Observable
final class LibraryArtistPreferences {
    private struct Snapshot: Codable {
        var localIDs: [String: UUID] = [:]
        var favorites: Set<LibraryArtistIdentity> = []
        var pins: [LibraryArtistIdentity: String] = [:]
        var isComplete = true

        private enum CodingKeys: String, CodingKey { case localIDs, favorites, pins }
        init() {}

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let ids = try? fields.decode([String: UUID].self, forKey: .localIDs)
            let likes = try? fields.decode(Set<LibraryArtistIdentity>.self, forKey: .favorites)
            let pinned = try? fields.decode([LibraryArtistIdentity: String].self, forKey: .pins)
            localIDs = ids ?? [:]
            favorites = likes ?? []
            pins = pinned ?? [:]
            isComplete = ids != nil && likes != nil && pinned != nil
        }
    }

    private var snapshot: Snapshot
    private let canSave: Bool
    private let defaults: UserDefaults
    private let key = AppDefaultsKey.libraryArtistPreferences

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.object(forKey: AppDefaultsKey.libraryArtistPreferences)
        let decoded = (stored as? Data).flatMap { try? JSONDecoder().decode(Snapshot.self, from: $0) }
        canSave = stored == nil || decoded?.isComplete == true
        snapshot = decoded ?? Snapshot()
    }

    static func localCredits(for song: LibrarySongItem) -> [String] {
        localCredits(in: song.artist) + localCredits(in: song.albumArtist)
    }

    fileprivate static func localCredits(in field: String) -> [String] {
        field.components(separatedBy: " / ").compactMap { component in
            let credit = component.trimmingCharacters(in: .whitespacesAndNewlines)
            return credit.isEmpty || LibraryMetadataPlaceholder.isMissing(credit) ? nil : credit
        }
    }

    private static let creditLocale = Locale(identifier: "en_US_POSIX")

    static func matchesCredit(_ lhs: String, _ rhs: String) -> Bool {
        creditKey(lhs) == creditKey(rhs)
    }

    private static func creditKey(_ credit: String) -> String {
        credit.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive, .widthInsensitive], locale: creditLocale)
    }

    func registerLocalCredits(in songs: [LibrarySongItem]) {
        var updated = snapshot
        var seenFields = Set<String>()
        func register(_ field: String) {
            guard seenFields.insert(field).inserted else { return }
            for credit in Self.localCredits(in: field) {
                let key = Self.creditKey(credit)
                if updated.localIDs[key] == nil { updated.localIDs[key] = UUID() }
            }
        }
        for song in songs where song.artistReferences.isEmpty {
            register(song.artist)
            register(song.albumArtist)
        }
        if updated.localIDs != snapshot.localIDs { save(updated) }
    }

    func localIdentity(for credit: String) -> LibraryArtistIdentity? {
        snapshot.localIDs[Self.creditKey(credit)].map(LibraryArtistIdentity.local)
    }

    func primaryAlbumArtist(albumCredits: [LibraryArtistReference], tracks: [LibrarySongItem],
                            owner: String?) -> LibraryArtistIdentity? {
        func catalogArtist(_ id: String) -> LibraryArtistIdentity? {
            let identity = LibraryArtistIdentity.catalog(id: id, ownerID: owner)
            return identity.onlineRoute == nil ? nil : identity
        }
        if let first = albumCredits.first { return catalogArtist(first.id) }
        guard let albumArtist = tracks.first?.albumArtist.trimmingCharacters(in: .whitespacesAndNewlines),
              !albumArtist.isEmpty, !LibraryMetadataPlaceholder.isMissing(albumArtist) else { return nil }
        let references = tracks.flatMap(\.artistReferences)
        let credit: String
        if references.contains(where: { Self.matchesCredit($0.name, albumArtist) }) {
            credit = albumArtist
        } else {
            credit = albumArtist.components(separatedBy: " / ")[0].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !credit.isEmpty, !LibraryMetadataPlaceholder.isMissing(credit) else { return nil }
        let catalogIDs = Set(references.filter { Self.matchesCredit($0.name, credit) }.map(\.id))
        if let id = catalogIDs.first { return catalogIDs.count == 1 ? catalogArtist(id) : nil }
        guard tracks.contains(where: {
            $0.artistReferences.isEmpty && Self.localCredits(for: $0).contains { Self.matchesCredit($0, credit) }
        }) else { return nil }
        return localIdentity(for: credit)
    }

    func pins(for owner: String?) -> [LibraryArtistIdentity: String] {
        snapshot.pins.filter { $0.key.belongs(to: owner) }
    }

    func isFavorite(_ id: LibraryArtistIdentity, owner: String?) -> Bool {
        id.belongs(to: owner) && snapshot.favorites.contains(id)
    }

    func toggleFavorite(_ id: LibraryArtistIdentity, owner: String?) {
        guard id.belongs(to: owner) else { return }
        if case .catalog(_, .some) = id { return }
        var updated = snapshot
        if !updated.favorites.insert(id).inserted { updated.favorites.remove(id) }
        save(updated)
    }

    func togglePin(_ id: LibraryArtistIdentity, name: String, owner: String?) {
        guard id.belongs(to: owner) else { return }
        var updated = snapshot
        if updated.pins.removeValue(forKey: id) == nil { updated.pins[id] = name }
        save(updated)
    }

    private func save(_ updated: Snapshot) {
        guard canSave, let data = try? JSONEncoder().encode(updated) else { return }
        defaults.set(data, forKey: key)
        snapshot = updated
    }
}

@MainActor
enum LibraryArtistCatalog {
    static func make(local: [LibrarySongItem], online: [LibrarySongItem], subscribed: [LibraryArtistItem],
                     albums: [LibraryShelfItem], owner: String?, preferences: LibraryArtistPreferences,
                     downloadedID: (String) -> Int64?) -> [LibraryArtistEntry] {
        let pins = preferences.pins(for: owner)
        var entries = pins.reduce(into: [LibraryArtistIdentity: LibraryArtistEntry]()) { entries, pin in
            entries[pin.key] = .init(id: pin.key, name: pin.value, isPinned: true)
        }
        for artist in subscribed where owner != nil {
            let id = LibraryArtistIdentity.catalog(id: artist.id, ownerID: owner)
            guard id.onlineRoute != nil else { continue }
            entries[id] = .init(id: id, name: artist.name, portrait: artist.artwork,
                                isFavorite: artist.isFavorite, isPinned: pins[id] != nil)
        }
        let downloadedIDs = Set(local.compactMap { downloadedID($0.id) })
        var seenSongs = Set<String>(minimumCapacity: local.count + online.count)
        var localFieldCreditsCache: [String: [(LibraryArtistIdentity, String)]] = [:]
        func resolveLocalField(_ field: String) -> [(LibraryArtistIdentity, String)] {
            if let cached = localFieldCreditsCache[field] { return cached }
            let resolved = LibraryArtistPreferences.localCredits(in: field).compactMap { credit in
                preferences.localIdentity(for: credit).map { ($0, credit) }
            }
            localFieldCreditsCache[field] = resolved
            return resolved
        }
        func processSong(_ song: LibrarySongItem) {
            guard seenSongs.insert(song.id).inserted else { return }
            let onDevice = !song.isOnline
            guard onDevice || (owner != nil && song.onlineOwnerID == owner && song.onlineSongID.map(downloadedIDs.contains) != true) else { return }
            if !song.artistReferences.isEmpty {
                if song.artistReferences.count == 1 {
                    let ref = song.artistReferences[0]
                    let id = LibraryArtistIdentity.catalog(id: ref.id, ownerID: owner)
                    guard id.onlineRoute != nil else { return }
                    if entries[id] == nil { entries[id] = .init(id: id, name: ref.name) }
                    if onDevice { entries[id]?.isDownloaded = true }
                    entries[id]?.songs.append(song)
                } else {
                    var seenArtists = Set<LibraryArtistIdentity>()
                    for ref in song.artistReferences {
                        let id = LibraryArtistIdentity.catalog(id: ref.id, ownerID: owner)
                        guard id.onlineRoute != nil, seenArtists.insert(id).inserted else { continue }
                        if entries[id] == nil { entries[id] = .init(id: id, name: ref.name) }
                        if onDevice { entries[id]?.isDownloaded = true }
                        entries[id]?.songs.append(song)
                    }
                }
            } else if onDevice {
                let artistCredits = resolveLocalField(song.artist)
                let albumArtistCredits = song.albumArtist == song.artist ? [] : resolveLocalField(song.albumArtist)
                if albumArtistCredits.isEmpty && artistCredits.count == 1 {
                    let (id, name) = artistCredits[0]
                    if entries[id] == nil { entries[id] = .init(id: id, name: name) }
                    entries[id]?.isDownloaded = true
                    entries[id]?.songs.append(song)
                } else {
                    var seenArtists = Set<LibraryArtistIdentity>()
                    for (id, name) in artistCredits where seenArtists.insert(id).inserted {
                        if entries[id] == nil { entries[id] = .init(id: id, name: name) }
                        entries[id]?.isDownloaded = true
                        entries[id]?.songs.append(song)
                    }
                    for (id, name) in albumArtistCredits where seenArtists.insert(id).inserted {
                        if entries[id] == nil { entries[id] = .init(id: id, name: name) }
                        entries[id]?.isDownloaded = true
                        entries[id]?.songs.append(song)
                    }
                }
            }
        }
        for song in local { processSong(song) }
        for song in online { processSong(song) }
        let availableAlbums = albums.filter { $0.sourceOwnerID == nil || $0.sourceOwnerID == owner }
        let albumsByID = Dictionary(availableAlbums.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var creditedAlbums: [LibraryArtistIdentity: [LibraryShelfItem]] = [:]
        for album in availableAlbums where album.sourceOwnerID != nil {
            for credit in album.artistReferences {
                let id = LibraryArtistIdentity.catalog(id: credit.id, ownerID: owner)
                guard id.onlineRoute != nil else { continue }
                if entries[id] == nil { entries[id] = .init(id: id, name: credit.name, portrait: credit.artwork) }
                else if entries[id]?.portrait == nil { entries[id]?.portrait = credit.artwork }
                creditedAlbums[id, default: []].append(album)
            }
        }
        return entries.values.map { entry in
            var result = entry
            result.catalogRoute = entry.id.onlineRoute
            result.isFavorite = entry.isFavorite || preferences.isFavorite(entry.id, owner: owner)
            let groups = Dictionary(grouping: entry.songs, by: \.albumID)
            var sortedGroups: [String: [LibrarySongItem]] = Dictionary(minimumCapacity: groups.count)
            for (albumID, tracks) in groups {
                sortedGroups[albumID] = tracks.count > 1 ? tracks.sorted(by: LibrarySongItem.albumOrder) : tracks
            }
            let sortedAlbumKeys = groups.keys.sorted {
                $0.localizedStandardCompare($1) == .orderedAscending
            }
            var orderedSongs: [LibrarySongItem] = []
            orderedSongs.reserveCapacity(entry.songs.count)
            for albumID in sortedAlbumKeys {
                if let tracks = sortedGroups[albumID] {
                    orderedSongs.append(contentsOf: tracks)
                }
            }
            var seenAlbums = Set<String>()
            let trackAlbums: [LibraryShelfItem] = groups.keys.sorted().compactMap { id in
                let known = albumsByID[id]
                guard known != nil || (CatalogRouteIdentity.parseAlbumID(id) ?? 0) > 0 else { return nil }
                let ordered = sortedGroups[id, default: []]
                let addedOrder = ordered.lazy.map {
                    max($0.addedOrder, LibraryRecentAdditions.addedOrder(for: $0.favoriteAddedAt))
                }.max() ?? 0
                if var known {
                    known.addedOrder = max(known.addedOrder, addedOrder)
                    if known.artwork == .missing,
                       let track = ordered.first(where: { $0.artwork != .missing }) {
                        known.artwork = track.artwork
                        known.albumBackdrop = track.artworkBackdrop
                    }
                    return known
                }
                guard let first = ordered.first,
                      !LibraryMetadataPlaceholder.isMissing(first.album) else { return nil }
                let cover = ordered.first { $0.artwork != .missing } ?? first
                return LibraryShelfItem(id: id, title: first.album, subtitle: first.albumArtist,
                    artwork: cover.artwork, route: .album(id), isInLibrary: false,
                    addedOrder: addedOrder, year: first.year,
                    sourceOwnerID: first.onlineOwnerID, albumBackdrop: cover.artworkBackdrop)
            }
            let matches = trackAlbums + creditedAlbums[entry.id, default: []]
            result.albums = matches.filter {
                !LibraryMetadataPlaceholder.isMissing($0.title) && seenAlbums.insert($0.id).inserted
            }.sorted(byName: \.title)
            result.songs = orderedSongs
            return result
        }
    }
}
