import XCTest
@testable import NeoMusic

@MainActor final class OnlinePlaylistLibraryTests: XCTestCase {
    func testOfflineMixedQueueSkipsMissingLocalAnchorUntilRescan() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = AppContainer()
        let library = host.playlistLibrary
        let url = root.appending(path: "playlists.json")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        XCTAssertTrue(library.configurePersistence(url: url, songs: []))
        var item = LibraryPlaylistItem(id: "cloud:1:42", title: "Mix", artwork: .playlist, sourceOwnerID: "1")
        item.isAccountEditable = true
        let local = LibrarySongItem(id: "B.m4a", title: "B", artist: "", album: "", albumArtist: "", trackNumber: 1, artwork: .missing)
        let downloaded = LibrarySongItem(id: "netease:1:10", title: "A", artist: "", album: "", albumArtist: "", trackNumber: 1, artwork: .missing)
        library.replaceOnlinePlaylists(items: [item], songs: [item.id: [downloaded]], ownerID: "1")
        library.localTrackForPlaylist = { host.songLibrary.song(id: $0) }
        library.completeAccountOrder = { _ in [downloaded.id] }
        try await library.saveLocalTracks([.init(id: local.id, before: downloaded.id)], in: item.id)
        host.player.configureOfflineSongs { $0 == downloaded.id ? downloaded : nil }
        host.player.restoreOnlineIdentity(ownerID: "1")
        let missing = try XCTUnwrap(library.songs(in: item.id).first)
        XCTAssertEqual(missing.id, local.id)
        XCTAssertNotNil(missing.unavailabilityReason)
        LibraryNetworkAccess.$override.withValue(.init(isOffline: { true }, reportOffline: { XCTFail() })) {
            host.player.requestPlay(library.songs(in: item.id), from: item.title, shuffled: false, givesFeedback: false)
            XCTAssertEqual(host.player.queue.map(\.id), [downloaded.id])
            host.songLibrary.replace([local])
            XCTAssertNil(library.songs(in: item.id).first?.unavailabilityReason)
            host.player.requestPlay(library.songs(in: item.id), from: item.title, shuffled: false, givesFeedback: false)
            XCTAssertEqual(host.player.queue.map(\.id), [local.id, downloaded.id])
        }
        host.player.shutdownPlayback()
        await library.flushPersistence()
    }

    func testPickerSelectAllWaitsForCloudPagesAndRejectsFailureAndAccountChange() async {
        @MainActor final class CompletionState {
            enum Outcome { case failure, success, accountChanged }
            var outcome = Outcome.failure
            var revision = UUID()
            var calls: [String] = []
        }
        let host = AppContainer()
        let library = host.playlistLibrary
        let source = host.musicPickerSource
        let state = CompletionState()
        host.catalog.activeArtistSession = { state.revision }
        let item = LibraryPlaylistItem(id: "cloud:1:42", title: "Cloud", artwork: .playlist, sourceOwnerID: "1")
        let local = LibraryPlaylistItem(id: "local", title: "Local", artwork: .playlist)
        let first = LibrarySongItem.unavailable("first"), last = LibrarySongItem.unavailable("last")
        library.setExternalCollection(item: local, songs: [last])
        library.replaceOnlinePlaylists(items: [item], songs: [:], ownerID: "1")
        library.loadOnlinePlaylist = { id in
            state.calls.append("first")
            library.setPlaylistDetailReceived(true, for: id)
            library.contents[id] = [first]
            library.setOnlineHasMore(id, true, totalCount: 2)
        }
        library.completeOnlinePlaylist = { id in
            state.calls.append("next")
            guard state.outcome != .failure else { return false }
            if state.outcome == .accountChanged { state.revision = UUID() }
            library.contents[id] = [first, last]
            library.setOnlineHasMore(id, false, totalCount: 2)
            return true
        }
        let localTracks = await source.completePlaylistTracks(local) { [] }
        XCTAssertEqual(localTracks?.map(\.id), [last.id])
        XCTAssertTrue(state.calls.isEmpty)
        let partial = await source.completePlaylistTracks(item) { [first] }
        XCTAssertNil(partial)
        XCTAssertEqual(state.calls, ["first", "next"])
        state.outcome = .success
        let complete = await source.completePlaylistTracks(item) { [first] }
        XCTAssertEqual(complete?.map(\.id), [first.id, last.id])
        XCTAssertEqual(state.calls, ["first", "next", "next"])
        state.outcome = .accountChanged
        library.setOnlineHasMore(item.id, true)
        let stale = await source.completePlaylistTracks(item) { [first] }
        XCTAssertNil(stale)
    }

    func testRemoteMembershipRetryOnlyFinishesPendingOrderAndRejectsThirdPartyChanges() async throws {
        func detail(_ ids: [Int]) throws -> String {
            let tracks: [[String: Any]] = ids.map {
                ["id": $0, "name": "Song", "ar": [], "al": ["name": "Album"], "dt": 1000]
            }
            let list: [String: Any] = ["id": 2, "name": "List", "specialType": 0, "trackCount": ids.count,
                "creator": ["userId": 1, "nickname": "User"], "trackIds": ids.map { ["id": $0] }, "tracks": tracks]
            return String(decoding: try JSONSerialization.data(withJSONObject: ["code": 200, "playlist": list]), as: UTF8.self)
        }
        let before = try detail([11]), appended = try detail([11, 22]), target = try detail([22, 11])
        let ok = #"{"code":200}"#
        for conflict in [false, true] {
            let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            var replies = [#"{"code":200,"id":2}"#, before, before, ok, appended, #"{"code":500}"#, appended]
            replies += conflict ? [try detail([99, 11, 22])] : [appended, appended, ok, target]
            let network = NeteaseReplySequenceProtocol.session(replies)
            defer { network.invalidateAndCancel() }
            let saved = try NeteaseSavedSession(profile: .init(userID: 1, nickname: "User", avatarURL: nil),
                                               credential: .init(musicU: "fixture"))
            let store = NeteaseMusicStore(client: .init(transport: .init(session: network)), directory: root)
            let account = NeteaseAccount(readSession: { saved }, saveSession: { _ in }, deleteSession: {},
                validateCredential: { _ in saved.profile }, cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() },
                clearAvatarCache: {}, music: store)
            await account.restoreCachedContent()
            let container = AppContainer()
            let writer = OnlineLibraryIntegration(account: account, container: container)
            writer.connect()
            XCTAssertTrue(container.playlistLibrary.configurePersistence(url: root.appendingPathComponent("playlists.json"), songs: []))
            let route = try await writer.createAccountPlaylist(title: "List", isPublic: false, folderID: nil)
            await store.loadPlaylist(id: 2, force: true)
            XCTAssertEqual(store.fullTrackIDs(2), [11], "The server baseline must load before attempting an edit")
            var item = LibraryPlaylistItem(id: route, title: "List", artwork: .playlist, sourceOwnerID: "1")
            item.isAccountEditable = true
            container.playlistLibrary.replaceOnlinePlaylists(items: [item], songs: [route: [.unavailable("netease:1:11")]], ownerID: "1")
            let draft = AccountPlaylistDraft()
            let edit = AccountPlaylistEdit.add([.unavailable("netease:1:22")])
            do { _ = try await writer.apply(edit, to: route, draft: draft); XCTFail("First order write should fail") }
            catch { XCTAssertEqual(store.fullTrackIDs(2), [11, 22]) }
            if conflict {
                do { _ = try await writer.apply(edit, to: route, draft: draft); XCTFail("Foreign change was overwritten") }
                catch { XCTAssertTrue(error is PlaylistWriteFailure) }
            } else {
                let count = try await writer.apply(edit, to: route, draft: draft)
                XCTAssertEqual(count, 1)
                XCTAssertEqual(store.fullTrackIDs(2), [22, 11])
            }
            let writes = NeteaseReplySequenceProtocol.state.withLock { $0.paths.filter { $0.hasSuffix("/manipulate/tracks") } }
            XCTAssertEqual(writes.count, conflict ? 2 : 3)
            await store.invalidate()
        }
    }

    func testInMemoryPreferencesDoNotBecomeTheBaselineWhenPersistenceIsAttached() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appending(path: "playlists.json")
        let preferences = root.appending(path: "online-playlist-preferences-1.json")
        let unreadable = Data("unreadable online preferences".utf8)
        try unreadable.write(to: preferences)
        let item = LibraryPlaylistItem(id: "cloud:1:42", title: "Mix", artwork: .playlist, sourceOwnerID: "1")
        let library = PlaylistLibrary(playlists: [])
        library.replaceOnlinePlaylists(items: [item], songs: [:], ownerID: "1")
        library.togglePin(item.id)
        XCTAssertEqual(library.playlist(item.id)?.isPinned, true)
        XCTAssertFalse(library.canChangeOnlinePreferences)

        XCTAssertTrue(library.configurePersistence(url: url, songs: []))
        XCTAssertFalse(library.canChangeOnlinePreferences)
        XCTAssertNotNil(library.persistenceError)
        library.toggleFavorite(item.id)
        XCTAssertEqual(library.playlist(item.id)?.isFavorite, false)
        await library.flushPersistence()
        XCTAssertEqual(try Data(contentsOf: preferences), unreadable)

        let saved = PlaylistLibrary.OnlinePreference(favorite: true, pinned: false, folder: nil,
            firstSeen: .distantPast, lastPlayed: nil)
        try AtomicJSONStore.write([item.id: saved], to: preferences)
        library.retryOnlinePreferences()
        XCTAssertTrue(library.canChangeOnlinePreferences)
        XCTAssertEqual(library.playlist(item.id)?.isPinned, false)
        XCTAssertEqual(library.playlist(item.id)?.isFavorite, true)
    }

    func testUnreadablePreferencesAreScopedAndRetryRestoresTheSameOwnerAnchors() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appending(path: "playlists.json")
        let preferences = root.appending(path: "online-playlist-preferences-1.json")
        let unreadable = Data("unreadable online preferences".utf8)
        try unreadable.write(to: preferences)
        var item = LibraryPlaylistItem(id: "cloud:1:42", title: "Mix", artwork: .playlist, sourceOwnerID: "1")
        item.isAccountEditable = true
        let remote = ["A", "C"].map(LibrarySongItem.unavailable)
        let local = PlaylistLocalTrack(id: "B.m4a", before: "C")
        let library = PlaylistLibrary(playlists: [])
        XCTAssertTrue(library.configurePersistence(url: url, songs: []))
        library.replaceOnlinePlaylists(items: [item], songs: [item.id: remote], ownerID: "1")
        XCTAssertFalse(library.canChangeOnlinePreferences)
        XCTAssertNotNil(library.persistenceError)
        do {
            try await library.saveLocalTracks([local], in: item.id)
            XCTFail("Unreadable preferences must reject track edits")
        } catch {}
        library.togglePin(item.id)
        XCTAssertEqual(library.playlist(item.id)?.isPinned, false)
        XCTAssertNotNil(library.createPlaylist(named: "Local edit", artwork: .playlist, in: nil))
        library.saveForBackground()
        await library.flushPersistence()
        XCTAssertEqual(try Data(contentsOf: preferences), unreadable)

        var other = LibraryPlaylistItem(id: "cloud:2:42", title: "Other", artwork: .playlist, sourceOwnerID: "2")
        other.isAccountEditable = true
        library.replaceOnlinePlaylists(items: [other], songs: [other.id: remote], ownerID: "2")
        XCTAssertTrue(library.canChangeOnlinePreferences, "Missing file is a writable empty preference store")
        XCTAssertNil(library.persistenceError)
        try await library.saveLocalTracks([.init(id: "other.m4a", before: nil)], in: other.id)
        library.replaceOnlinePlaylists(items: [item], songs: [item.id: remote], ownerID: "1")
        XCTAssertFalse(library.canChangeOnlinePreferences)
        XCTAssertNotNil(library.persistenceError)
        XCTAssertEqual(try Data(contentsOf: preferences), unreadable)

        let restored = PlaylistLibrary.OnlinePreference(favorite: true, pinned: true, folder: nil,
            firstSeen: .distantPast, lastPlayed: nil, localTracks: [local])
        try AtomicJSONStore.write([item.id: restored], to: preferences)
        let good = try Data(contentsOf: preferences)
        library.retryOnlinePreferences()
        await library.flushPersistence()
        XCTAssertTrue(library.canChangeOnlinePreferences)
        XCTAssertNil(library.persistenceError)
        XCTAssertEqual(library.playlist(item.id)?.isPinned, true)
        XCTAssertEqual(library.songs(in: item.id).map(\.id), ["A", local.id, "C"])
        XCTAssertEqual(try Data(contentsOf: preferences), good)
    }

    func testExplicitLocalDeletionPersistsOnlyTheCurrentOwnersAnchors() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "playlists.json")
        let library = PlaylistLibrary(playlists: [])
        XCTAssertTrue(library.configurePersistence(url: url, songs: []))
        var first = LibraryPlaylistItem(id: "cloud:1:42", title: "Mix", artwork: .playlist, sourceOwnerID: "1")
        var second = LibraryPlaylistItem(id: "cloud:2:42", title: "Other", artwork: .playlist, sourceOwnerID: "2")
        first.isAccountEditable = true
        second.isAccountEditable = true
        let remote = ["A", "C"].map(LibrarySongItem.unavailable)
        let local = PlaylistLocalTrack(id: "B.m4a", before: "C")
        let kept = PlaylistLocalTrack(id: "D.m4a", before: nil)
        library.replaceOnlinePlaylists(items: [second], songs: [second.id: remote], ownerID: "2")
        try await library.saveLocalTracks([local], in: second.id)
        let secondURL = try XCTUnwrap(library.onlinePreferencesURL)
        let secondBytes = try Data(contentsOf: secondURL)
        library.replaceOnlinePlaylists(items: [first], songs: [first.id: remote], ownerID: "1")
        try await library.saveLocalTracks([local, kept], in: first.id)
        let localPlaylist = try XCTUnwrap(library.createPlaylist(named: "Local", artwork: .playlist, in: nil))
        library.addSongs([.unavailable(local.id), .unavailable(kept.id)], to: localPlaylist.id)
        library.removeSongsEverywhere([local.id], removingLocalAnchors: [local.id])
        await library.flushPersistence()
        XCTAssertEqual(library.songs(in: localPlaylist.id).map(\.id), [kept.id])
        XCTAssertEqual(library.songs(in: first.id).map(\.id), ["A", "C", kept.id])
        XCTAssertEqual(library.contents[first.id]?.map(\.id), remote.map(\.id))
        XCTAssertEqual(try Data(contentsOf: secondURL), secondBytes)

        let restored = PlaylistLibrary(playlists: [])
        XCTAssertTrue(restored.configurePersistence(url: url, songs: []))
        restored.replaceOnlinePlaylists(items: [first], songs: [first.id: remote], ownerID: "1")
        XCTAssertEqual(restored.songs(in: first.id).map(\.id), ["A", "C", kept.id])
        restored.replaceOnlinePlaylists(items: [second], songs: [second.id: remote], ownerID: "2")
        XCTAssertEqual(restored.songs(in: second.id).map(\.id), ["A", local.id, "C"])
        await restored.flushPersistence()
    }

    func testExplicitLocalDeletionWaitsForUnreadableOwnerPreferencesToRecover() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appending(path: "playlists.json")
        let preferences = root.appending(path: "online-playlist-preferences-1.json")
        let damaged = Data("damaged preferences".utf8)
        try damaged.write(to: preferences)
        let library = PlaylistLibrary(playlists: [])
        XCTAssertTrue(library.configurePersistence(url: url, songs: []))
        var item = LibraryPlaylistItem(id: "cloud:1:42", title: "Mix", artwork: .playlist, sourceOwnerID: "1")
        item.isAccountEditable = true
        let successor = LibrarySongItem.unavailable("C")
        let local = PlaylistLocalTrack(id: "B.m4a", before: successor.id)
        library.replaceOnlinePlaylists(items: [item], songs: [item.id: [successor]], ownerID: "1")
        library.removeSongsEverywhere([local.id], removingLocalAnchors: [local.id])
        await library.flushPersistence()
        XCTAssertEqual(try Data(contentsOf: preferences), damaged)

        let saved = PlaylistLibrary.OnlinePreference(favorite: false, pinned: false, folder: nil,
            firstSeen: .distantPast, lastPlayed: nil, localTracks: [local])
        try AtomicJSONStore.write([item.id: saved], to: preferences)
        library.retryOnlinePreferences()
        await library.flushPersistence()
        XCTAssertEqual(library.songs(in: item.id).map(\.id), [successor.id])
        let recovered = try AtomicJSONStore.read([String: PlaylistLibrary.OnlinePreference].self, from: preferences)
        XCTAssertEqual(recovered?[item.id]?.localTracks, [])
    }

    func testDeviceTracksFollowCloudOrderAndStayWithTheirAccountAcrossRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let audio = root.appendingPathComponent("B.m4a")
        try Data([1]).write(to: audio)
        let url = root.appendingPathComponent("playlists.json")
        var playlist = LibraryPlaylistItem(id: "cloud:1:42", title: "Mix", artwork: .playlist, sourceOwnerID: "1")
        playlist.isAccountEditable = true
        let remote = ["A", "C"].map(LibrarySongItem.unavailable)
        let local = LibrarySongItem.unavailable("B.m4a")
        let first = PlaylistLibrary(playlists: [])
        XCTAssertTrue(first.configurePersistence(url: url, songs: [local]))
        first.replaceOnlinePlaylists(items: [playlist], songs: [playlist.id: remote], ownerID: "1")
        let records = PlaylistLocalTrack.capture(["A", local.id, "C"], localIDs: [local.id])
        try await first.saveLocalTracks(records, in: playlist.id)
        XCTAssertEqual(first.songs(in: playlist.id).map(\.id), ["A", local.id, "C"])
        first.replaceOnlinePlaylists(items: [], songs: [:], ownerID: "2")
        XCTAssertTrue(first.songs(in: playlist.id).isEmpty)
        let restored = PlaylistLibrary(playlists: [])
        XCTAssertTrue(restored.configurePersistence(url: url, songs: [local]))
        restored.replaceOnlinePlaylists(items: [playlist], songs: [playlist.id: Array(remote.reversed())], ownerID: "1")
        XCTAssertEqual(restored.songs(in: playlist.id).map(\.id), [local.id, "C", "A"])
        restored.replaceOnlinePlaylists(items: [], songs: [:], ownerID: "1")
        XCTAssertNil(restored.playlist(playlist.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
        await restored.flushPersistence()
    }

    func testAwaitingInitialOnlineDetailUsesPageAvailabilityIndependentlyOfArtwork() {
        let library = PlaylistLibrary(playlists: [])
        let item = LibraryPlaylistItem(id: "home:playlist:7", title: "Playlist", artwork: .playlist, sourceOwnerID: "1")
        library.setExternalCollection(item: item, songs: [])
        XCTAssertTrue(library.isAwaitingInitialOnlineDetail(for: item))

        func detail(total: Int, loaded: Int) -> NeteasePlaylistDetail {
            let ids = (1...total).map(Int64.init)
            let songs = ids.prefix(loaded).map {
                NeteaseMusicSong(id: $0, title: "Song", artist: "Artist", album: "Album", artworkURL: nil, duration: 60)
            }
            return NeteasePlaylistDetail(playlist: .init(id: 7, title: "Playlist", creator: "Owner", creatorID: 1,
                                                  artworkURL: nil, trackCount: total, isFavorites: false),
                                  songs: songs, addedTimes: [:], trackIDs: ids,
                                  loadedTrackCount: loaded)
        }

        library.setExternalCollection(item: item, songs: [.unavailable("cached")])
        for total in [81, 108] {
            let probe = detail(total: total, loaded: 1)
            library.setPlaylistDetailReceived(probe.hasInitialPage, for: item.id)
            XCTAssertTrue(library.isAwaitingInitialOnlineDetail(for: item))
        }
        XCTAssertFalse(detail(total: 108, loaded: 99).hasInitialPage)
        for total in [1, 81, 108] {
            let firstPage = detail(total: total, loaded: min(total, 100))
            library.setPlaylistDetailReceived(firstPage.hasInitialPage, for: item.id)
            XCTAssertFalse(library.isAwaitingInitialOnlineDetail(for: item))
        }

        library.setPlaylistDetailReceived(false, for: item.id)

        library.setExternalCollection(item: item, songs: [], error: "Offline")
        XCTAssertFalse(library.isAwaitingInitialOnlineDetail(for: item))

        library.setPlaylistDetailReceived(true, for: item.id)
        library.setExternalCollection(item: item, songs: [])
        XCTAssertFalse(library.isAwaitingInitialOnlineDetail(for: item))

        let local = LibraryPlaylistItem(id: "local", title: "Local", artwork: .playlist)
        XCTAssertFalse(library.isAwaitingInitialOnlineDetail(for: local))
    }

    func testOnlineMirrorIsReadOnlyAndLocalReferencesSurviveScan() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let local = LibraryPlaylistItem(id: "local", title: "Local", artwork: .playlist)
        let library = PlaylistLibrary(playlists: [local])
        let url = root.appendingPathComponent("playlists.json")
        XCTAssertTrue(library.configurePersistence(url: url, songs: []))
        let online = LibraryPlaylistItem(id: "netease-playlist:1:2", title: "Online", artwork: .playlist, sourceOwnerID: "1")
        let song = LibrarySongItem(id: "netease:1:3", title: "Song", artist: "Artist", album: "Album", albumArtist: "Artist", trackNumber: 1, artwork: .missing)
        library.replaceOnlinePlaylists(items: [online], songs: [online.id: [song]], ownerID: "1")
        await library.flushPersistence()
        XCTAssertFalse(library.canDelete(online.id))
        XCTAssertEqual(library.addSongs([song], to: online.id), 0)
        await library.flushPersistence()
        XCTAssertEqual(library.addSongs([song], to: local.id), 1)
        await library.flushPersistence()
        library.reconcileSongs([])
        await library.flushPersistence()
        XCTAssertEqual(library.songs(in: local.id).map(\.id), [song.id])
        let saved = try JSONDecoder().decode(PlaylistLibrary.Snapshot.self, from: Data(contentsOf: url))
        XCTAssertEqual(saved.playlists.map(\.id), ["local"])
        library.replaceOnlinePlaylists(items: [], songs: [:], ownerID: nil)
        await library.flushPersistence()
        XCTAssertNil(library.playlist(online.id))
        XCTAssertEqual(library.songs(in: local.id).map(\.id), [song.id])
    }

    func testPreferenceRestoreAndOnlineRefreshPreserveLocalEntries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("playlists.json")
        let item = LibraryPlaylistItem(id: "netease-playlist:1:2", title: "Online", artwork: .playlist, sourceOwnerID: "1")
        let first = PlaylistLibrary(playlists: [])
        XCTAssertTrue(first.configurePersistence(url: url, songs: []))
        first.replaceOnlinePlaylists(items: [item], songs: [:], ownerID: "1")
        await first.flushPersistence()
        first.togglePin(item.id)
        await first.flushPersistence()
        let restored = PlaylistLibrary(playlists: [])
        XCTAssertTrue(restored.configurePersistence(url: url, songs: []))
        restored.replaceOnlinePlaylists(items: [item], songs: [:], ownerID: "1")
        await restored.flushPersistence()
        XCTAssertEqual(restored.playlist(item.id)?.isPinned, true)
        restored.replaceOnlinePlaylists(items: [item], songs: [:], ownerID: "1")
        await restored.flushPersistence()
        XCTAssertEqual(restored.playlist(item.id)?.isPinned, true)
        let local = try XCTUnwrap(restored.createPlaylist(named: "Local", artwork: .playlist, in: nil))
        await restored.flushPersistence()
        let song = LibrarySongItem(id: "file.mp3", title: "Local", artist: "", album: "", albumArtist: "", trackNumber: 1, artwork: .missing)
        restored.addSongs([song], to: local.id)
        await restored.flushPersistence()
        restored.reconcileOnlineSongs([])
        XCTAssertEqual(restored.songs(in: local.id).map(\.id), [song.id])
    }

    func testOnlineDiscoveryAndPlayDatesSurviveRefresh() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = PlaylistLibrary(playlists: [])
        XCTAssertTrue(library.configurePersistence(url: root.appendingPathComponent("playlists.json"), songs: []))
        let item = LibraryPlaylistItem(id: "netease-playlist:1:2", title: "Online", artwork: .playlist, sourceOwnerID: "1")
        library.replaceOnlinePlaylists(items: [item], songs: [:], ownerID: "1")
        await library.flushPersistence()
        let firstSeen = try XCTUnwrap(library.playlist(item.id)?.addedAt)
        library.markPlayed(item.id)
        let played = try XCTUnwrap(library.playlist(item.id)?.lastPlayedAt)
        library.replaceOnlinePlaylists(items: [item], songs: [:], ownerID: "1")
        await library.flushPersistence()
        XCTAssertEqual(library.playlist(item.id)?.addedAt, firstSeen)
        XCTAssertEqual(library.playlist(item.id)?.lastPlayedAt, played)
        library.updateOnlineSongs(playlistID: item.id, songs: [], error: nil, loading: true)
        XCTAssertFalse(library.loadedOnlinePlaylistIDs.contains(item.id))
        library.updateOnlineSongs(playlistID: item.id, songs: [], error: nil, loading: false)
        XCTAssertTrue(library.loadedOnlinePlaylistIDs.contains(item.id))
        library.updateOnlineSongs(playlistID: item.id, songs: [], error: "Failed", loading: false)
        XCTAssertFalse(library.loadedOnlinePlaylistIDs.contains(item.id))
    }

    func testOnlineFolderDeletionAndAccountPreferences() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = PlaylistLibrary(playlists: [])
        XCTAssertTrue(library.configurePersistence(url: root.appendingPathComponent("playlists.json"), songs: []))
        let online = LibraryPlaylistItem(id: "netease-playlist:1:2", title: "Online", artwork: .playlist, sourceOwnerID: "1")
        library.replaceOnlinePlaylists(items: [online], songs: [:], ownerID: "1")
        await library.flushPersistence()
        library.togglePin(online.id)
        await library.flushPersistence()
        let folder = library.createFolder(named: "Folder", in: nil)
        await library.flushPersistence()
        library.move(playlistID: online.id, to: folder.id)
        await library.flushPersistence()
        library.deleteFolder(folder.id)
        await library.flushPersistence()
        XCTAssertNotNil(library.playlist(online.id))
        XCTAssertNil(library.folderID(of: online.id))
        library.replaceOnlinePlaylists(items: [], songs: [:], ownerID: nil)
        await library.flushPersistence()
        library.replaceOnlinePlaylists(items: [online], songs: [:], ownerID: "1")
        await library.flushPersistence()
        XCTAssertEqual(library.playlist(online.id)?.isPinned, true)
        XCTAssertNil(library.folderID(of: online.id))
    }
}
