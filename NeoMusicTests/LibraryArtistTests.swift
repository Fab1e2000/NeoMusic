import XCTest
@testable import FrontAMPages
@testable import NeoMusic

@MainActor
final class LibraryArtistTests: XCTestCase {
    private func withPreferences(_ body: (UserDefaults, LibraryArtistPreferences) throws -> Void) throws {
        let suite = "LibraryArtistTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults, LibraryArtistPreferences(defaults: defaults))
    }

    private func track(_ id: String, artist: String, album: String = "Album", directory: String? = nil,
                       providerArtist: String? = nil, providerAlbum: Int64? = nil, year: Int? = nil) -> LibrarySongItem {
        LibrarySongItem(id: id, title: id, artist: artist, album: album, albumArtist: artist,
                        trackNumber: 1, artwork: .missing, albumDirectory: directory,
                        onlineAlbumID: providerAlbum, artistReferences: providerArtist.map {
                            [.init(id: $0, name: artist)]
                        } ?? [], year: year)
    }

    func testPickerUsesLibraryArtistIdentityForOfflineAndSameNameArtists() throws {
        let key = AppDefaultsKey.libraryArtistPreferences
        let previous = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        let host = AppContainer()
        let name = "Picker-Artist-\(UUID().uuidString)"
        let a = track("one", artist: name, album: "Local", directory: "one")
        let b = track("two", artist: name, album: "Downloaded", directory: "shared", providerArtist: "catalog:artist:2")
        let c = track("three", artist: name, album: "Downloaded", directory: "shared", providerArtist: "catalog:artist:3")
        host.artistPreferences.registerLocalCredits(in: [a, b, c])
        host.songLibrary.replace([a, b, c])
        let localID = try XCTUnwrap(host.artistPreferences.localIdentity(for: name))
        let picker = MusicPickerSession()
        picker.prepareIfNeeded(using: host.musicPickerSource)
        for (label, track) in [(localID.itemID, a), ("catalog:artist:2", b), ("catalog:artist:3", c)] {
            let artist = try XCTUnwrap(picker.artist(id: label))
            XCTAssertEqual(artist.name, name)
            XCTAssertEqual(picker.songs(for: artist).map(\.id), [track.id])
            XCTAssertEqual(picker.albums(for: artist).map(\.id), [track.albumID])
            XCTAssertEqual(picker.libraryArtistTracks(label, albumID: track.albumID)?.map(\.id), [track.id])
        }
    }

    func testDamagedArtistPreferencesSurviveScanAndEdits() throws {
        try withPreferences { defaults, preferences in
            let song = track("first.mp3", artist: "First")
            preferences.registerLocalCredits(in: [song])
            let local = try XCTUnwrap(preferences.localIdentity(for: "First"))
            preferences.toggleFavorite(local, owner: nil)
            for owner in ["42", "43"] {
                preferences.togglePin(.catalog(id: "catalog:artist:7", ownerID: owner), name: owner, owner: owner)
            }
            let key = AppDefaultsKey.libraryArtistPreferences
            let clean = try XCTUnwrap(defaults.data(forKey: key))
            XCTAssertEqual(LibraryArtistPreferences(defaults: defaults).localIdentity(for: "First"), local)
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: clean) as? [String: Any])
            json["favorites"] = 17
            let damaged = try JSONSerialization.data(withJSONObject: json)
            defaults.set(damaged, forKey: key)
            let restored = LibraryArtistPreferences(defaults: defaults)
            XCTAssertEqual(restored.localIdentity(for: "First"), local)
            for owner in ["42", "43"] {
                let id = LibraryArtistIdentity.catalog(id: "catalog:artist:7", ownerID: owner)
                XCTAssertEqual(restored.pins(for: owner)[id], owner)
            }
            restored.registerLocalCredits(in: [track("second.mp3", artist: "Second")])
            restored.toggleFavorite(local, owner: nil)
            restored.togglePin(local, name: "First", owner: nil)
            XCTAssertEqual(defaults.data(forKey: key), damaged)
        }
    }

    func testRepeatedCreditFieldsKeepLocalIdentitiesAndDisplayOrder() throws {
        try withPreferences { defaults, preferences in
            let existing = track("solo.flac", artist: "Café")
            preferences.registerLocalCredits(in: [existing])
            let cafe = try XCTUnwrap(preferences.localIdentity(for: "Café"))
            preferences.toggleFavorite(cafe, owner: nil)

            let collaboration = LibrarySongItem(id: "collaboration.flac", title: "Duet",
                artist: "  Cafe\u{0301} / Guest / \n ", album: "Album", albumArtist: "ＣＡＦÉ / 合唱",
                trackNumber: 1, artwork: .missing)
            let catalogGuest = track("download/guest.flac", artist: "Guest", providerArtist: "catalog:artist:7")
            let catalogOnly = track("download/cloud.flac", artist: "Cloud", providerArtist: "catalog:artist:8")
            preferences.registerLocalCredits(in: [catalogGuest, catalogOnly, collaboration, collaboration])

            XCTAssertEqual(LibraryArtistPreferences.localCredits(for: collaboration), ["Café", "Guest", "ＣＡＦÉ", "合唱"])
            XCTAssertEqual(preferences.localIdentity(for: "ＣＡＦÉ"), cafe)
            let guest = try XCTUnwrap(preferences.localIdentity(for: "guest"))
            let choir = try XCTUnwrap(preferences.localIdentity(for: "合唱"))
            XCTAssertNotEqual(guest, choir)
            XCTAssertNil(preferences.localIdentity(for: "Cloud"))
            XCTAssertNil(preferences.localIdentity(for: ""))

            preferences.registerLocalCredits(in: [collaboration])
            let restored = LibraryArtistPreferences(defaults: defaults)
            XCTAssertEqual(restored.localIdentity(for: "Café"), cafe)
            XCTAssertEqual(restored.localIdentity(for: "Guest"), guest)
            XCTAssertEqual(restored.localIdentity(for: "合唱"), choir)
            XCTAssertTrue(restored.isFavorite(cafe, owner: nil))
        }
    }

    func testFiltersAndPinyinSearchUseLibraryMembership() throws {
        try withPreferences { _, preferences in
            let imported = track("local/track.mp3", artist: "北极圈", directory: "local", year: 2023)
            let downloaded = track("downloads/track.flac", artist: "CIEL",
                                   providerArtist: "catalog:artist:2", providerAlbum: 20)
            let duplicate = track("netease:42:11", artist: "CIEL",
                                  providerArtist: "catalog:artist:2", providerAlbum: 20)
            let online = track("netease:42:12", artist: "Albemuth",
                               providerArtist: "catalog:artist:3", providerAlbum: 30)
            let oldAccount = track("netease:43:12", artist: "Old account",
                                   providerArtist: "catalog:artist:4", providerAlbum: 40)
            preferences.registerLocalCredits(in: [imported, downloaded])
            let localID = try XCTUnwrap(preferences.localIdentity(for: imported.artist))
            preferences.toggleFavorite(localID, owner: "42")

            let result = LibraryArtistCatalog.make(local: [imported, downloaded], online: [duplicate, online, oldAccount],
                subscribed: [], albums: LocalAlbumIndex(songs: [imported]).items, owner: "42",
                preferences: preferences, downloadedID: { $0 == downloaded.id ? 11 : nil })

            XCTAssertEqual(LibraryArtistEntry.visible(result, filter: .all, query: "").map(\.name), ["Albemuth", "北极圈", "CIEL"])
            XCTAssertEqual(LibraryArtistEntry.visible(result, filter: .favorites, query: "").map(\.name), ["北极圈"])
            XCTAssertEqual(LibraryArtistEntry.visible(result, filter: .downloaded, query: "").map(\.name), ["北极圈", "CIEL"])
            XCTAssertEqual(LibraryArtistEntry.visible(result, filter: .all, query: " bei ji ").map(\.name), ["北极圈"])
            XCTAssertEqual(LibraryArtistEntry.visible(result, filter: .all, query: "beiji").map(\.name), ["北极圈"])
            XCTAssertEqual(LibraryArtistEntry.visible(result, filter: .all, query: "ciel").first?.songs.map(\.id), [downloaded.id])
            XCTAssertEqual(result.first { $0.id == localID }?.albums.first?.year, 2023)
            XCTAssertTrue(LibraryArtistEntry.visible(result, filter: .downloaded, query: "Albemuth").isEmpty)
        }
    }

    func testAlbumIdentityAndIndependentPortraitTakePriority() throws {
        try withPreferences { _, preferences in
            let id = "catalog:artist:7"
            let portrait = Artwork.file(URL(fileURLWithPath: "/artist.jpg"))
            let cover = Artwork.file(URL(fileURLWithPath: "/cover.jpg"))
            let album = LibraryShelfItem(id: "catalog:album:9", title: "Release", artwork: cover,
                route: .album("catalog:album:9"), isFavorite: true, year: 2024, sourceOwnerID: "42",
                artistReferences: [.init(id: id, name: "相同名称")])
            var artists = LibraryArtistCatalog.make(local: [], online: [],
                subscribed: [.init(id: id, name: "新名称", artwork: portrait, isFavorite: true),
                             .init(id: "catalog:artist:8", name: "相同名称", artwork: nil, isFavorite: true)],
                albums: [album], owner: "42", preferences: preferences, downloadedID: { _ in nil })

            let first = try XCTUnwrap(artists.firstIndex { $0.id.itemID == id })
            let second = try XCTUnwrap(artists.first { $0.id.itemID == "catalog:artist:8" })
            XCTAssertEqual(artists[first].albums.map(\.id), [album.id])
            XCTAssertTrue(artists[first].isFavorite)
            XCTAssertEqual(artists[first].avatar, .portrait(portrait))
            XCTAssertTrue(second.albums.isEmpty)
            XCTAssertEqual(second.avatar, .missing)
            artists[first].portrait = .missing
            XCTAssertEqual(artists[first].avatar, .album(cover, nil))
        }
    }

    func testAlbumProjectionPreservesCoverPriorityAndTrackOrder() throws {
        try withPreferences { _, preferences in
            let artistID = "catalog:artist:7"
            let albumCover = Artwork.file(URL(fileURLWithPath: "/album.jpg"))
            let trackCover = Artwork.file(URL(fileURLWithPath: "/track.jpg"))
            let laterCover = Artwork.file(URL(fileURLWithPath: "/later.jpg"))
            let backdrop = AlbumArtworkBackdrop(red: 0.2, green: 0.3, blue: 0.4)
            func song(_ id: String, album: Int64, disc: Int, number: Int, cover: Artwork = .missing,
                      addedOrder: Int = 0, favoriteAddedAt: Date? = nil, year: Int? = nil) -> LibrarySongItem {
                LibrarySongItem(id: id, title: id, artist: "Artist", album: "Album \(album)", albumArtist: "Artist",
                                trackNumber: number, artwork: cover, discNumber: disc, artworkBackdrop: backdrop,
                                addedOrder: addedOrder, favoriteAddedAt: favoriteAddedAt, onlineAlbumID: album,
                                artistReferences: [.init(id: artistID, name: "Artist")], year: year)
            }
            let first = song("first", album: 9, disc: 1, number: 1)
            let second = song("second", album: 9, disc: 1, number: 2, cover: trackCover,
                              favoriteAddedAt: Date(timeIntervalSince1970: 80))
            let last = song("last", album: 9, disc: 2, number: 1, cover: laterCover, addedOrder: 60)
            let unknownFirst = song("other-first", album: 10, disc: 1, number: 1,
                                    favoriteAddedAt: Date(timeIntervalSince1970: 1e100), year: 2021)
            let unknownLast = song("other-last", album: 10, disc: 2, number: 1, cover: laterCover,
                                   addedOrder: 65, year: 2025)
            var known = LibraryShelfItem(id: first.albumID, title: "Saved album", artwork: albumCover,
                                         addedOrder: 40, year: 2019, sourceOwnerID: "42")
            @MainActor func project(_ known: LibraryShelfItem) throws -> LibraryArtistEntry {
                try XCTUnwrap(LibraryArtistCatalog.make(local: [unknownLast, last, second, first, unknownFirst],
                    online: [], subscribed: [], albums: [known], owner: "42", preferences: preferences,
                    downloadedID: { _ in nil }).first { $0.id.itemID == artistID })
            }

            let result = try project(known)
            let saved = try XCTUnwrap(result.albums.first { $0.id == first.albumID })
            let synthesized = try XCTUnwrap(result.albums.first { $0.id == unknownFirst.albumID })
            XCTAssertEqual(saved.title, "Saved album")
            XCTAssertEqual(saved.year, 2019)
            XCTAssertEqual(saved.artwork, albumCover)
            XCTAssertEqual(saved.addedOrder, 80)
            XCTAssertEqual(synthesized.year, 2021)
            XCTAssertEqual(synthesized.artwork, laterCover)
            XCTAssertEqual(synthesized.albumBackdrop, backdrop)
            XCTAssertEqual(synthesized.addedOrder, 65)
            XCTAssertEqual(result.songs.map(\.id), [first.id, second.id, last.id, unknownFirst.id, unknownLast.id])

            known.artwork = .missing
            let withoutCover = try project(known)
            let fallback = try XCTUnwrap(withoutCover.albums.first { $0.id == first.albumID })
            XCTAssertEqual(fallback.artwork, trackCover)
            XCTAssertEqual(fallback.albumBackdrop, backdrop)
        }
    }

    func testLocalArtistRetainsTracksWithoutDisplayingAnUnnamedAlbum() throws {
        try withPreferences { _, preferences in
            let track = track("loose.mp3", artist: "Solo", album: "")
            preferences.registerLocalCredits(in: [track])
            let artists = LibraryArtistCatalog.make(local: [track], online: [], subscribed: [],
                albums: LocalAlbumIndex(songs: [track]).items, owner: nil, preferences: preferences,
                downloadedID: { _ in nil })
            let artist = try XCTUnwrap(artists.first)
            XCTAssertTrue(artist.albums.isEmpty)
            XCTAssertEqual(artist.songs.map(\.id), [track.id])
            XCTAssertNil(artist.id.onlineRoute)
            XCTAssertEqual(LibraryArtistIdentity.catalog(id: "catalog:artist:7", ownerID: nil).onlineRoute,
                           .artist("catalog:artist:7"))
            XCTAssertNil(LibraryArtistIdentity.catalog(id: "catalog:album:8", ownerID: "42").onlineRoute)
        }
    }

    func testFavoriteAndPinsSurviveReloadAndRespectAccountBoundaries() throws {
        try withPreferences { defaults, preferences in
            let song = track("track.mp3", artist: "Local Artist")
            preferences.registerLocalCredits(in: [song])
            let local = try XCTUnwrap(preferences.localIdentity(for: "Local Artist"))
            let a = LibraryArtistIdentity.catalog(id: "catalog:artist:7", ownerID: "42")
            let b = LibraryArtistIdentity.catalog(id: a.itemID, ownerID: "43")
            let offline = LibraryArtistIdentity.catalog(id: a.itemID, ownerID: nil)

            preferences.toggleFavorite(local, owner: nil)
            preferences.togglePin(local, name: "Local Artist", owner: nil)
            preferences.toggleFavorite(offline, owner: nil)
            preferences.togglePin(offline, name: "Offline Artist", owner: nil)
            preferences.togglePin(a, name: "A", owner: "42")
            preferences.togglePin(a, name: "Stale action", owner: "43")
            preferences.toggleFavorite(a, owner: "42")

            let restored = LibraryArtistPreferences(defaults: defaults)
            XCTAssertEqual(restored.localIdentity(for: "LOCAL ARTIST"), local)
            XCTAssertTrue(restored.isFavorite(local, owner: "43"))
            XCTAssertTrue(restored.isFavorite(offline, owner: nil))
            XCTAssertFalse(restored.isFavorite(offline, owner: "43"))
            XCTAssertFalse(restored.isFavorite(a, owner: "42"), "Signed-in favorites are provided by the account service.")
            XCTAssertEqual(restored.pins(for: "42"), [local: "Local Artist", a: "A"])
            XCTAssertEqual(restored.pins(for: "43"), [local: "Local Artist"])
            XCTAssertEqual(restored.pins(for: nil), [local: "Local Artist", offline: "Offline Artist"])
            XCTAssertNotEqual(PinnedOrderID(route: .libraryArtist(a)), PinnedOrderID(route: .libraryArtist(b)))

            let shownToB = LibraryArtistCatalog.make(local: [song], online: [], subscribed: [], albums: [],
                owner: "43", preferences: restored, downloadedID: { _ in nil })
            XCTAssertEqual(shownToB.map(\.id), [local])
            restored.togglePin(a, name: "A", owner: "42")
            restored.toggleFavorite(local, owner: nil)
            let reloaded = LibraryArtistPreferences(defaults: defaults)
            XCTAssertEqual(reloaded.pins(for: "42"), [local: "Local Artist"])
            XCTAssertFalse(reloaded.isFavorite(local, owner: "42"))
        }
    }

    func testArtistParticipatesInLegacyMixedPinnedOrder() throws {
        try withPreferences { defaults, _ in
            let key = "pinned"
            defaults.set(Data(#"[{"kind":"playlist","id":"favorites"},{"kind":"album","id":"folder:album"}]"#.utf8), forKey: key)
            let store = PinnedOrderStore(defaults: defaults, key: key)
            let playlist = try XCTUnwrap(PinnedOrderID(route: .playlist("favorites")))
            let album = try XCTUnwrap(PinnedOrderID(route: .album("folder:album")))
            let artist = try XCTUnwrap(PinnedOrderID(route: .libraryArtist(.catalog(id: "catalog:artist:7", ownerID: "42"))))
            XCTAssertEqual(store.order, [playlist, album])
            XCTAssertTrue(store.reorder(visible: [playlist, album, artist], to: [artist, playlist, album]))
            XCTAssertEqual(PinnedOrderStore(defaults: defaults, key: key).order, [artist, playlist, album])
        }
    }

    func testOnlineFavoriteRestoresOnlyForItsOwner() async throws {
        struct Subscriptions: Encodable {
            let artists: [NeteaseArtistReference]
            let albums: [NeteaseArtistAlbum] = []
            let refreshedAt: [String: Date] = [:]
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = NeteasePageCache(directory: directory.appendingPathComponent("Pages"))
        try await cache.save(Subscriptions(artists: [.init(id: 7, name: "Artist", artworkURL: nil)]),
                             scope: "42", key: "subscriptions")
        let credential = try NeteaseCredential(musicU: "fixture")
        let a = NeteaseSavedSession(profile: .init(userID: 42, nickname: "A", avatarURL: nil), credential: credential)
        let b = NeteaseSavedSession(profile: .init(userID: 43, nickname: "B", avatarURL: nil), credential: credential)
        let store = NeteaseArtistStore(directory: directory)
        await store.activate(a, refresh: false)
        XCTAssertEqual(store.subscribedArtists.map(\.id), [7])
        await store.activate(b, refresh: false)
        XCTAssertTrue(store.subscribedArtists.isEmpty)
        await store.activate(nil, refresh: false)
        XCTAssertTrue(store.subscribedArtists.isEmpty)
        await store.activate(a, refresh: false)
        XCTAssertEqual(store.subscribedArtists.map(\.id), [7])
        await store.invalidate()
    }

    func testReleaseYearFromCommonTagFormats() {
        XCTAssertEqual(LocalAudioMetadataReader.releaseYear("2023-09-20"), 2023)
        XCTAssertEqual(LocalAudioMetadataReader.releaseYear(" 2024 "), 2024)
        XCTAssertNil(LocalAudioMetadataReader.releaseYear("unknown"))
    }
}
