import XCTest
@testable import NeoMusic

@MainActor final class HomeSongCatalogTests: XCTestCase {
    func testLibrarySongRowSuppressesImpactWhilePlayAllStillEmitsIt() {
        let app = AppContainer()
        let song = LibrarySongItem(id: "song", title: "Song", artist: "Artist", album: "Album",
                                   albumArtist: "Artist", trackNumber: 1, artwork: .missing)
        var impacts = 0
        let feedback = LibraryHaptics.Output { if case .impact = $0 { impacts += 1 } }

        LibraryHaptics.$output.withValue(feedback) {
            app.songActions(for: .category(.songs)).play([song], 0, "歌曲")
            XCTAssertEqual(app.player.queue.map(\.id), [song.id])
            XCTAssertEqual(impacts, 0)

            app.playSongs([song], shuffled: false)
            XCTAssertEqual(impacts, 1)
        }
    }

    func testGuestArtistSongActionsRequestLogin() {
        let account = NeteaseAccount(readSession: { nil }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in throw NeteaseAccountError.authenticationRequired },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {})
        let integration = ArtistMusicIntegration(account: account)
        let song = LibrarySongItem(id: "catalog-guest:7", title: "Song", artist: "Artist", album: "Album", albumArtist: "Artist", trackNumber: 0, artwork: .missing)
        integration.songActions(.album("catalog:album:1")).play([song], 0, "Album")
        XCTAssertTrue(integration.showsLogin)
        integration.showsLogin = false
        integration.songActions(.artist("catalog:artist:1")).playNext(song)
        XCTAssertTrue(integration.showsLogin)
    }
    func testGuestArtistCanPlayAndQueueDownloadedTrackWithoutLogin() {
        let app = AppContainer()
        let account = NeteaseAccount(readSession: { nil }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in throw NeteaseAccountError.authenticationRequired },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {})
        let integration = ArtistMusicIntegration(account: account, container: app)
        let local = LibrarySongItem(id: "Downloads/one.m4a", title: "Song", artist: "Artist", album: "Album",
                                    albumArtist: "Artist", trackNumber: 1, artwork: .missing)
        let guest = LibrarySongItem(id: "catalog-guest:7", title: "Song", artist: "Artist", album: "Album",
                                    albumArtist: "Artist", trackNumber: 1, artwork: .missing)
        app.songLibrary.replace([local])
        XCTAssertEqual(DownloadMusicIntegration.guestDownloadSongID("home-guest:7"), 7)
        XCTAssertNil(DownloadMusicIntegration.guestDownloadSongID("home-guest::7"))
        XCTAssertNil(DownloadMusicIntegration.guestDownloadSongID("local:7"))
        app.songLibrary.downloadedFileID = { DownloadMusicIntegration.guestDownloadSongID($0) == 7 ? local.id : nil }
        app.resolveQueueDownload = { $0.id == guest.id ? local : $0 }
        LibraryNetworkAccess.$override.withValue(.init(isOffline: { true }, reportOffline: { XCTFail() })) {
            let actions = integration.songActions(.artist("catalog:artist:1"))
            var impacts = 0
            let feedback = LibraryHaptics.Output { if case .impact = $0 { impacts += 1 } }
            LibraryHaptics.$output.withValue(feedback) { actions.play([guest], 0, "Artist") }
            XCTAssertEqual(impacts, 0)
            actions.playNext(guest)
            actions.playLater(guest)
            XCTAssertEqual(app.player.queue.map(\.id), [local.id, local.id, local.id])
            XCTAssertFalse(integration.showsLogin)
        }
    }

    func testQueueActionsCheckSessionAndNetworkAcrossAllSongPages() async throws {
        let saved = NeteaseSavedSession(profile: .init(userID: 42, nickname: "Test", avatarURL: nil),
                                        credential: try .init(musicU: "fixture"))
        let account = NeteaseAccount(readSession: { saved }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in throw NeteaseAccountError.authenticationRequired },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {})
        await account.restoreCachedContent()
        let app = AppContainer()
        let home = HomeMusicIntegration(account: account, container: app)
        let artist = ArtistMusicIntegration(account: account, container: app)
        let search = SearchMusicIntegration(account: account, container: app)
        let pages = [home.songActions(forPlaylist: "home:playlist:1"), artist.songActions(.artist("catalog:artist:1")), search.songActions]
        let track = LibrarySongItem(id: "netease:42:7", title: "Song", artist: "A", album: "B",
                                    albumArtist: "A", trackNumber: 1, artwork: .missing)
        var errors = 0
        var feedback: [LibraryHaptics.Feedback] = []
        func invoke(offline: Bool) {
            LibraryNetworkAccess.$override.withValue(.init(isOffline: { offline }, reportOffline: { errors += 1 })) {
                LibraryHaptics.$output.withValue(.init { feedback.append($0) }) {
                    for actions in pages {
                        XCTAssertTrue(actions.defersQueueNotice)
                        actions.playNext(track)
                        actions.playLater(track)
                    }
                }
            }
        }
        invoke(offline: true)
        XCTAssertEqual(errors, 6)
        XCTAssertTrue(app.player.queue.isEmpty)
        XCTAssertTrue(feedback.isEmpty)
        XCTAssertFalse(home.showsLogin || artist.showsLogin || search.showsLogin)

        invoke(offline: false)
        XCTAssertEqual(app.player.queue.map(\.id), Array(repeating: track.id, count: 6))
        XCTAssertEqual(feedback, Array(repeating: .impact, count: 6))

        let previousOwner = LibrarySongItem(id: "netease:17:7", title: "Previous account", artist: "A", album: "B",
                                            albumArtist: "A", trackNumber: 1, artwork: .missing)
        LibraryNetworkAccess.$override.withValue(.init(isOffline: { false }, reportOffline: { XCTFail() })) {
            for actions in pages { actions.playNext(previousOwner) }
        }
        XCTAssertTrue(home.showsLogin && artist.showsLogin && search.showsLogin)
        XCTAssertEqual(app.player.queue.count, 6)
        home.showsLogin = false
        artist.showsLogin = false
        search.showsLogin = false

        // Reuse the menus created while logged in, as an open detail page can.
        await account.revalidate()
        XCTAssertEqual(account.validationState, .requiresLogin)
        invoke(offline: false)
        XCTAssertTrue(home.showsLogin && artist.showsLogin && search.showsLogin)
        XCTAssertEqual(app.player.queue.count, 6)
        XCTAssertEqual(feedback.count, 6)

        func local(_ name: String) -> LibrarySongItem {
            .init(id: name, title: name, artist: "Local", album: "Album", albumArtist: "Local",
                  trackNumber: 1, artwork: .missing)
        }
        let next = local("next.flac"), later = local("later.flac")
        LibraryNetworkAccess.$override.withValue(.init(isOffline: { true }, reportOffline: { XCTFail() })) {
            for actions in pages {
                var expected = app.player.queue.map(\.id)
                expected.insert(next.id, at: 1)
                expected.append(later.id)
                actions.playNext(next)
                actions.playLater(later)
                XCTAssertEqual(app.player.queue.map(\.id), expected)
            }
        }
    }

    func testIndependentExternalSourcesDoNotOverwriteEachOther() {
        let library = SongLibrary(songs: [], defaults: UserDefaults(suiteName: UUID().uuidString)!)
        func song(_ id: Int) -> LibrarySongItem { .init(id: "netease:1:\(id)", title: "Song", artist: "Artist", album: "Album", albumArtist: "Artist", trackNumber: 0, artwork: .missing) }
        library.replaceExternalSongs([song(1)], source: "home")
        library.replaceExternalSongs([song(2)], source: "artists")
        XCTAssertEqual(Set(library.allSongs.map(\.id)), ["netease:1:1", "netease:1:2"])
        library.replaceExternalSongs([], source: "artists")
        XCTAssertEqual(library.allSongs.map(\.id), ["netease:1:1"])
    }
    func testExternalCatalogEnablesActionsWithoutAddingLibrarySongs() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let library = SongLibrary(songs: [], defaults: defaults)
        let song = LibrarySongItem(id: "netease:1:42", title: "Recommended", artist: "Artist", album: "Album", albumArtist: "Artist", trackNumber: 0, artwork: .missing)
        var requested: String?
        library.onlineFavoriteAction = { id, liked in if liked { requested = id } }
        library.replaceExternalSongs([song, song])
        XCTAssertTrue(library.songs.isEmpty)
        XCTAssertTrue(library.onlineSongs.isEmpty)
        XCTAssertEqual(library.allSongs.count, 1)
        library.toggleFavorite(song.id)
        XCTAssertEqual(requested, song.id)
        library.replaceOnline([song])
        XCTAssertEqual(library.allSongs.count, 1)
        library.replaceExternalSongs([])
        library.replaceOnline([])
        XCTAssertTrue(library.allSongs.isEmpty)
    }
}
