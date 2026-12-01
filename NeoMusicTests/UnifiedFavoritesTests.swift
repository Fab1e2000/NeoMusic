import XCTest
import FrontAMPlayer
@testable import NeoMusic

@MainActor
final class UnifiedFavoritesTests: XCTestCase {
    private func song(_ id: String, date: Date? = nil) -> LibrarySongItem {
        var result = LibrarySongItem(id: id, title: id, artist: "Artist", album: "Album", albumArtist: "Artist", trackNumber: 1, artwork: .missing)
        result.isFavorite = true
        result.favoriteAddedAt = date
        return result
    }

    func testKnownDatesPrecedeStableHistory() {
        let local = song("local")
        let online = song("netease:1:1")
        let older = song("netease:1:2", date: Date(timeIntervalSince1970: 10))
        let newer = song("new", date: Date(timeIntervalSince1970: 20))
        XCTAssertEqual(SongLibrary.orderedFavorites([local, newer, online, older]).map(\.id), ["new", "netease:1:2", "local", "netease:1:1"])
    }

    func testOnlineLikeDelegatesWithoutPublishingSuccess() {
        let library = SongLibrary(songs: [song("local")])
        library.replaceOnline([song("netease:1:1"), song("netease:1:1")])
        var request: (String, Bool)?
        library.onlineFavoriteAction = { request = ($0, $1) }
        library.toggleFavorite("netease:1:1")
        XCTAssertEqual(request?.0, "netease:1:1")
        XCTAssertEqual(request?.1, false)
        XCTAssertTrue(library.onlineSongs[0].isFavorite)
        XCTAssertEqual(library.onlineSongs.count, 1)
        library.replaceOnline([])
        XCTAssertEqual(library.allSongs.map(\.id), ["local"])
    }

    func testLocalFavoriteTimePersistsWithoutInventingHistoricalTime() throws {
        let name = "UnifiedFavoritesTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let library = SongLibrary(songs: [song("old")], defaults: defaults)
        XCTAssertNil(library.songs[0].favoriteAddedAt)
        library.setFavorite("old", false)
        library.setFavorite("old", true)
        let time = try XCTUnwrap(library.songs[0].favoriteAddedAt)
        let restored = SongLibrary(songs: [song("old")], defaults: defaults)
        let restoredTime = try XCTUnwrap(restored.songs[0].favoriteAddedAt)
        XCTAssertEqual(restoredTime.timeIntervalSince1970, time.timeIntervalSince1970)
        restored.setFavorite("old", false)
        XCTAssertNil(restored.songs[0].favoriteAddedAt)
    }

    func testRestoredPlayerFavoriteUsesAuthenticatedSnapshotBeforeLibraryPublication() async {
        let container = AppContainer()
        let snapshotURL = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { container.player.shutdownPlayback(); try? FileManager.default.removeItem(at: snapshotURL) }
        container.player.configurePlayback(resolveURL: { _ in nil }, persistenceURL: snapshotURL)
        let track = song("netease:12:34")
        let saved = NowPlayingModel.SavedQueue(ids: [track.id], index: 0, elapsed: 0, repeatMode: .off,
            shuffled: false, songs: [PlaybackSongSnapshot(track)])
        XCTAssertTrue(container.player.restoreQueue(songs: [], restoredState: .success(saved)))
        container.player.restoreOnlineIdentity(ownerID: "12")
        container.playbackAccountID = "12"
        var writes: [Bool] = []
        container.songLibrary.onlineFavoriteAction = { _, liked in writes.append(liked) }
        let actions = container.playerActions(navigate: { _, _ in }, openAudioQualitySettings: nil)
        let current = PlayerTrack(id: track.id, title: track.title, artists: track.artist,
            albumTitle: track.album, coverURL: nil, duration: 100)
        XCTAssertNil(container.songLibrary.song(id: track.id))
        XCTAssertTrue(actions.isFavorite(current))
        actions.toggleFavorite(current)
        XCTAssertEqual(writes, [false])
        await container.player.flushQueuePersistence()
    }

    func testPlayerUsesQueueFavoriteUntilTheMatchingAccountsMembershipIsKnown() async throws {
        struct EmptyMembership: Encodable {
            let hasCompleteLikes = true
            let playlists: [NeteaseMusicPlaylist] = []
            let liked: Set<Int64> = []
            let times: [Int64: Date] = [:]
        }
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let saved = NeteaseSavedSession(profile: .init(userID: 12, nickname: "Owner", avatarURL: nil),
                                        credential: try .init(musicU: "fixture"))
        let music = NeteaseMusicStore(directory: directory)
        let account = NeteaseAccount(readSession: { saved }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in saved.profile }, cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() },
            clearAvatarCache: {}, music: music)
        let container = AppContainer()
        let integration = OnlineLibraryIntegration(account: account, container: container)
        integration.connect()
        container.player.configurePlayback(resolveURL: { _ in nil }, persistenceURL: directory.appendingPathComponent("queue.json"))
        defer { container.player.shutdownPlayback() }
        let track = song("netease:12:34")
        let snapshot = NowPlayingModel.SavedQueue(ids: [track.id], index: 0, elapsed: 0, repeatMode: .all,
                                                  shuffled: false, songs: [PlaybackSongSnapshot(track)])
        var metadata = track
        metadata.isFavorite = false
        container.player.configureOfflineSongs { $0 == track.id ? metadata : nil }
        XCTAssertTrue(container.player.restoreQueue(songs: [], restoredState: .success(snapshot)))
        container.player.reconcileAvailability(songs: [])
        XCTAssertNil(container.player.current.unavailabilityReason)
        XCTAssertFalse(container.player.current.isFavorite)
        await account.restoreCachedContent()
        container.player.restoreOnlineIdentity(ownerID: "12")
        XCTAssertTrue(container.player.current.isFavorite)
        container.playbackAccountID = "12"
        let actions = container.playerActions(navigate: { _, _ in }, openAudioQualitySettings: nil)
        let projected = PlayerTrack(id: track.id, title: track.title, artists: track.artist, albumTitle: track.album,
                                    coverURL: nil, duration: 100)
        XCTAssertTrue(actions.isFavorite(projected))
        container.player.configureOfflineSongs { _ in nil }
        container.songLibrary.replaceOnline([metadata])
        container.player.reconcileAvailability(songs: [metadata])
        XCTAssertTrue(container.player.current.isFavorite)
        XCTAssertTrue(actions.isFavorite(projected))
        container.songLibrary.replaceOnline([])
        let cache = NeteasePageCache(directory: directory)
        try await cache.save(EmptyMembership(), scope: "12", key: "library")
        await music.invalidate()
        await music.activate(saved, refresh: false)
        container.player.restoreOnlineIdentity(ownerID: "12")
        XCTAssertTrue(container.player.restoreQueue(songs: [], restoredState: .success(snapshot)))
        XCTAssertTrue(container.player.current.isFavorite)
        XCTAssertFalse(actions.isFavorite(projected))
        XCTAssertNil(container.songLibrary.song(id: track.id))
    }

    func testPlayerActionsDefersFavoriteFeedbackForAsynchronousTracks() {
        var feedbackCount = 0
        var notices: [PlayerNotice] = []
        var toggled: [String] = []
        let actions = PlayerActions(
            isFavorite: { _ in false },
            toggleFavorite: { toggled.append($0) },
            addToPlaylist: { _ in },
            openAlbum: { _ in },
            openArtist: { _ in },
            feedback: { feedbackCount += 1 },
            notify: { notices.append($0) },
            completesFavoriteSynchronously: { $0 == "local" }
        )
        let onlineTrack = PlayerTrack(id: "netease:1:1", title: "Online", artists: "Artist", albumTitle: "Album", coverURL: nil, duration: 100)
        let localTrack = PlayerTrack(id: "local", title: "Local", artists: "Artist", albumTitle: "Album", coverURL: nil, duration: 100)

        actions.toggleFavorite(onlineTrack)
        XCTAssertEqual(toggled, ["netease:1:1"])
        XCTAssertEqual(feedbackCount, 0)
        XCTAssertTrue(notices.isEmpty)

        actions.toggleFavorite(localTrack)
        XCTAssertEqual(toggled, ["netease:1:1", "local"])
        XCTAssertEqual(feedbackCount, 1)
        XCTAssertEqual(notices, [.favorited])
    }
}
