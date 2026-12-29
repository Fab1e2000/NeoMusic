import Foundation
import FrontAMCore
import SwiftUI
import XCTest
@testable import NeoMusic

extension NeteaseHomeDynamicFeedTests {
    func testPlaylistDetailToleratesCloudDiskMissingFieldsAndMalformedEntries() async throws {
        let playlistResponse = """
        {
            "code": 200,
            "playlist": {
                "id": 457585183,
                "name": "喜爱歌曲",
                "creator": { "userId": 328183782, "nickname": "老假三" },
                "trackCount": 3,
                "specialType": 5,
                "trackIds": [
                    { "id": 101, "at": 1700000000000 },
                    { "id": 102, "at": 1700000001000 },
                    { "id": 103, "at": 1700000002000 }
                ],
                "tracks": [
                    {
                        "id": 101,
                        "name": "repro_no_meta_test",
                        "ar": [{ "id": 0, "name": null }],
                        "al": { "id": 0, "name": null, "picUrl": null },
                        "dt": null,
                        "cd": 1
                    },
                    { "name": "missing-id" },
                    null
                ]
            }
        }
        """
        let songsResponse = """
        {
            "code": 200,
            "songs": [
                {
                    "id": 102,
                    "name": "无标签云盘曲目",
                    "ar": null,
                    "al": null,
                    "dt": 12000
                },
                { "id": "corrupted" },
                {
                    "id": 103,
                    "name": "正常歌曲",
                    "ar": [{ "id": 1, "name": "正常歌手" }],
                    "al": { "id": 2, "name": "正常专辑", "picUrl": "http://p1.music.126.net/ok.jpg" },
                    "dt": 215000
                }
            ]
        }
        """
        let transport = NeteaseAccountClient(
            session: NeteaseReplySequenceProtocol.session([playlistResponse, songsResponse]),
            deviceID: "FIXEDDEVICE12345678901234567890123456"
        )
        let client = NeteaseMusicClient(transport: transport)
        let detail = try await client.detail(id: 457585183, credential: nil)

        XCTAssertEqual(detail.songs.map(\.id), [101, 102, 103])
        XCTAssertEqual(detail.songs[0].title, "repro_no_meta_test")
        XCTAssertEqual(detail.songs[0].artist, "——")
        XCTAssertEqual(detail.songs[0].album, "——")
        XCTAssertNil(detail.songs[0].albumID)
        XCTAssertNil(detail.songs[0].artists)
        XCTAssertEqual(detail.songs[0].duration, 0)
        XCTAssertEqual(detail.songs[0].discNumber, 1)
        XCTAssertEqual(detail.songs[1].title, "无标签云盘曲目")
        XCTAssertEqual(detail.songs[1].artist, "——")
        XCTAssertEqual(detail.songs[1].album, "——")
        XCTAssertNil(detail.songs[1].albumID)
        XCTAssertNil(detail.songs[1].artists)
        XCTAssertEqual(detail.songs[2].title, "正常歌曲")
        XCTAssertEqual(detail.songs[2].artist, "正常歌手")
        XCTAssertEqual(detail.songs[2].album, "正常专辑")
        XCTAssertEqual(detail.songs[2].albumID, 2)
        XCTAssertEqual(detail.songs[2].artists?.map(\.id), [1])
    }

    func testUnmatchedCloudSongWithArtistTextDropsZeroCatalogReferencesAndExcludesPlaceholderFromSummaries() throws {
        let json = """
        {
            "id": 99001,
            "name": "私有录音",
            "ar": [{ "id": 0, "name": "独立乐队" }],
            "al": { "id": 0, "name": "Demo合集", "picUrl": null },
            "dt": 180000
        }
        """
        let decoded = try JSONDecoder().decode(NeteaseSongPayload.Music.self, from: Data(json.utf8)).model
        XCTAssertEqual(decoded.artist, "独立乐队")
        XCTAssertEqual(decoded.album, "Demo合集")
        XCTAssertNil(decoded.albumID)
        XCTAssertNil(decoded.artists)

        let untagged = NeteaseMusicSong(id: 99002, title: "未命名", artist: "——", album: "——", artworkURL: nil, duration: 0)
        XCTAssertEqual(NeteaseHomeStore.uniqueArtistNames(from: [untagged, decoded]), ["独立乐队"])
    }

    func testUnlikingUnmatchedCloudSongFallsBackToPlaylistManipulateTracks() async throws {
        try await Task { @MainActor in
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let suiteName = "NeteaseFavoriteFallback-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let session = NeteaseFavoriteRouteProtocol.session(routes: [
                "/eapi/user/playlist": Self.favoriteTestPlaylistsResponse,
                "/eapi/song/like/get": #"{"code":200,"ids":[88001]}"#,
                "/eapi/v6/playlist/detail": Self.favoriteTestDetailResponse,
                "/eapi/radio/like": #"{"code":400}"#,
                "/weapi/playlist/manipulate/tracks": #"{"code":200}"#
            ])
            defer { session.invalidateAndCancel() }
            let transport = NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
            let store = NeteaseMusicStore(client: NeteaseMusicClient(transport: transport), directory: tempDir, defaults: defaults)
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 1, nickname: "Tester", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "token", csrf: "csrf")
            )
            await store.activate(saved)
            XCTAssertTrue(store.likedIDs.contains(88001))
            XCTAssertEqual(store.playlistTracks[900], [88001])

            try await store.setLiked(songID: 88001, liked: false)

            XCTAssertFalse(store.likedIDs.contains(88001))
            XCTAssertEqual(store.playlistTracks[900], [])
            let paths = NeteaseFavoriteRouteProtocol.state.withLock(\.paths)
            XCTAssertEqual(Array(paths.suffix(2)), ["/eapi/radio/like", "/weapi/playlist/manipulate/tracks"])
        }.value
    }

    func testUnlikingRiskControlledErrorDoesNotFallBackToPlaylistManipulateTracks() async throws {
        try await Task { @MainActor in
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let suiteName = "NeteaseFavoriteRisk-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let session = NeteaseFavoriteRouteProtocol.session(routes: [
                "/eapi/user/playlist": Self.favoriteTestPlaylistsResponse,
                "/eapi/song/like/get": #"{"code":200,"ids":[88001]}"#,
                "/eapi/v6/playlist/detail": Self.favoriteTestDetailResponse,
                "/eapi/radio/like": #"{"code":-460}"#,
                "/weapi/playlist/manipulate/tracks": #"{"code":200}"#
            ])
            defer { session.invalidateAndCancel() }
            let transport = NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
            let store = NeteaseMusicStore(client: NeteaseMusicClient(transport: transport), directory: tempDir, defaults: defaults)
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 1, nickname: "Tester", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "token", csrf: "csrf")
            )
            await store.activate(saved)

            do {
                try await store.setLiked(songID: 88001, liked: false)
                XCTFail("Expected -460 error")
            } catch let error as NeteaseAccountError {
                XCTAssertEqual(error, .server(-460))
            }

            XCTAssertTrue(store.likedIDs.contains(88001))
            let paths = NeteaseFavoriteRouteProtocol.state.withLock(\.paths)
            XCTAssertFalse(paths.contains("/weapi/playlist/manipulate/tracks"))
        }.value
    }

    func testUnlikingFallbackFailureRollsBackOptimisticState() async throws {
        try await Task { @MainActor in
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let suiteName = "NeteaseFavoriteRollback-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let session = NeteaseFavoriteRouteProtocol.session(routes: [
                "/eapi/user/playlist": Self.favoriteTestPlaylistsResponse,
                "/eapi/song/like/get": #"{"code":200,"ids":[88001]}"#,
                "/eapi/v6/playlist/detail": Self.favoriteTestDetailResponse,
                "/eapi/radio/like": #"{"code":400}"#,
                "/weapi/playlist/manipulate/tracks": #"{"code":500}"#
            ])
            defer { session.invalidateAndCancel() }
            let transport = NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
            let store = NeteaseMusicStore(client: NeteaseMusicClient(transport: transport), directory: tempDir, defaults: defaults)
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 1, nickname: "Tester", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "token", csrf: "csrf")
            )
            await store.activate(saved)

            do {
                try await store.setLiked(songID: 88001, liked: false)
                XCTFail("Expected fallback failure to throw")
            } catch let error as NeteaseAccountError {
                XCTAssertEqual(error, .server(400))
            }

            XCTAssertTrue(store.likedIDs.contains(88001))
            XCTAssertEqual(store.playlistTracks[900], [88001])
        }.value
    }

    func testWEAPIRetriesEmptyResponseUpToThreeTimesAndSongsFallsBackOnEmptyEAPI() async throws {
        let songReply = #"{"code":200,"songs":[{"id":103,"name":"正常歌曲","ar":[{"id":1,"name":"歌手"}],"al":{"id":2,"name":"专辑"},"dt":200000}]}"#
        let session = NeteaseReplySequenceProtocol.session([
            "",
            "",
            "",
            songReply
        ])
        defer { session.invalidateAndCancel() }
        let transport = NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
        let client = NeteaseMusicClient(transport: transport)
        let songs = try await client.songs(ids: [103], credential: nil)
        XCTAssertEqual(songs.map(\.id), [103])
        XCTAssertEqual(NeteaseReplySequenceProtocol.state.withLock(\.paths), [
            "/eapi/v3/song/detail",
            "/weapi/v3/song/detail",
            "/weapi/v3/song/detail",
            "/weapi/v3/song/detail"
        ])
    }

    func testSubscriptionWritesTrustServerSuccessWithoutFailingOnStaleListCache() async throws {
        try await Task { @MainActor in
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let suiteName = "NeteaseSubTrust-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let session = NeteaseFavoriteRouteProtocol.session(routes: [
                "/eapi/user/playlist": Self.favoriteTestPlaylistsResponse,
                "/eapi/song/like/get": #"{"code":200,"ids":[]}"#,
                "/eapi/v6/playlist/detail": Self.favoriteTestDetailResponse,
                "/weapi/playlist/subscribe": #"{"code":200}"#,
                "/eapi/artist/sublist": #"{"code":200,"data":[],"hasMore":false}"#,
                "/eapi/album/sublist": #"{"code":200,"data":[],"hasMore":false}"#,
                "/weapi/artist/sub": #"{"code":200}"#,
                "/weapi/album/sub": #"{"code":200}"#,
                "/eapi/v1/artist/77": #"{"code":200,"artist":{"id":77,"name":"花譜","picUrl":"https://p1.music.126.net/kaf.jpg"},"hotSongs":[]}"#,
                "/eapi/v1/album/88": #"{"code":200,"album":{"id":88,"name":"観測","picUrl":"https://p1.music.126.net/obs.jpg","size":12,"artists":[{"id":77,"name":"花譜"}]},"songs":[]}"#
            ])
            defer { session.invalidateAndCancel() }
            let transport = NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
            let client = NeteaseMusicClient(transport: transport)
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 1, nickname: "Tester", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "token", csrf: "csrf")
            )

            let musicStore = NeteaseMusicStore(client: client, directory: tempDir.appending(path: "music"), defaults: defaults)
            await musicStore.activate(saved, refresh: false)
            try await musicStore.setPlaylistSubscribed(id: 555, subscribed: true)

            let artistStore = NeteaseArtistStore(client: client, directory: tempDir.appending(path: "artists"), artworkSession: self.offlineArtworkSession())
            await artistStore.activate(saved, refresh: false)
            try await artistStore.setArtistSubscribed(id: 77, subscribed: true)
            XCTAssertEqual(artistStore.subscribedArtists.first?.id, 77)
            XCTAssertEqual(artistStore.subscribedArtists.first?.name, "花譜")
            try await artistStore.setAlbumSubscribed(id: 88, subscribed: true)
            XCTAssertEqual(artistStore.subscribedAlbums.first?.id, 88)
            XCTAssertEqual(artistStore.subscribedAlbums.first?.title, "観測")
        }.value
    }

    func testUncachedSubscriptionNeverInsertsOrPersistsBlankRowWhenMetadataUnavailable() async throws {
        try await Task { @MainActor in
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let session = NeteaseFavoriteRouteProtocol.session(routes: [
                "/eapi/artist/sublist": #"{"code":200,"data":[],"hasMore":false}"#,
                "/eapi/album/sublist": #"{"code":200,"data":[],"hasMore":false}"#,
                "/weapi/artist/sub": #"{"code":200}"#,
                "/weapi/album/sub": #"{"code":200}"#,
                "/eapi/v1/artist/77": #"{"code":500}"#,
                "/eapi/v1/album/88": #"{"code":500}"#
            ])
            defer { session.invalidateAndCancel() }
            let transport = NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
            let client = NeteaseMusicClient(transport: transport)
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 1, nickname: "Tester", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "token", csrf: "csrf")
            )

            let dir = tempDir.appending(path: "artists")
            let artistStore = NeteaseArtistStore(client: client, directory: dir, artworkSession: self.offlineArtworkSession())
            await artistStore.activate(saved, refresh: false)
            try await artistStore.setArtistSubscribed(id: 77, subscribed: true)
            try await artistStore.setAlbumSubscribed(id: 88, subscribed: true)
            await artistStore.waitForCacheWrites()

            XCTAssertTrue(artistStore.subscribedArtists.isEmpty)
            XCTAssertTrue(artistStore.subscribedAlbums.isEmpty)
            XCTAssertTrue(artistStore.isArtistSubscribed(77))
            XCTAssertTrue(artistStore.isAlbumSubscribed(88))

            let reloaded = NeteaseArtistStore(client: client, directory: dir, artworkSession: self.offlineArtworkSession())
            await reloaded.activate(saved, refresh: false)
            XCTAssertTrue(reloaded.subscribedArtists.isEmpty)
            XCTAssertTrue(reloaded.subscribedAlbums.isEmpty)
        }.value
    }

    func testPlaylistRenamePreservesCachedSongsAndDiskCacheWhenPostWriteDetailFails() async throws {
        try await Task { @MainActor in
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let suiteName = "NeteasePlaylistRenamePreserve-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let initialDetail = """
            {
                "code": 200,
                "playlist": {
                    "id": 901,
                    "name": "旧歌单",
                    "creator": { "userId": 1, "nickname": "Tester" },
                    "trackCount": 2,
                    "specialType": 0,
                    "privacy": 0,
                    "subscribed": false,
                    "trackIds": [
                        { "id": 101, "at": 1700000000000 },
                        { "id": 102, "at": 1700000001000 }
                    ],
                    "tracks": [
                        { "id": 101, "name": "Song A", "ar": [{ "id": 1, "name": "Artist A" }], "al": { "id": 10, "name": "Album A" }, "dt": 180000 },
                        { "id": 102, "name": "Song B", "ar": [{ "id": 2, "name": "Artist B" }], "al": { "id": 20, "name": "Album B" }, "dt": 200000 }
                    ]
                }
            }
            """
            let beforeDetail = """
            {
                "code": 200,
                "playlist": {
                    "id": 901,
                    "name": "旧歌单",
                    "creator": { "userId": 1, "nickname": "Tester" },
                    "trackCount": 2,
                    "specialType": 0,
                    "privacy": 0,
                    "subscribed": false,
                    "trackIds": [
                        { "id": 101, "at": 1700000000000 },
                        { "id": 102, "at": 1700000001000 }
                    ],
                    "tracks": []
                }
            }
            """
            let session = NeteaseReplySequenceProtocol.session([
                initialDetail,
                beforeDetail,
                #"{"code":200}"#,
                #"{"code":500}"#
            ])
            defer { session.invalidateAndCancel() }
            let transport = NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
            let store = NeteaseMusicStore(client: NeteaseMusicClient(transport: transport), directory: tempDir, defaults: defaults)
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 1, nickname: "Tester", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "token", csrf: "csrf")
            )
            await store.activate(saved, refresh: false)
            store.playlists = [
                NeteaseMusicPlaylist(id: 901, title: "旧歌单", creator: "Tester", creatorID: 1,
                                     artworkURL: nil, trackCount: 2, isFavorites: false,
                                     isSubscribed: false, privacy: 0, specialType: 0)
            ]
            await store.loadPlaylist(id: 901, force: true)
            XCTAssertEqual(store.playlistTracks[901], [101, 102])

            try await store.changeAccountPlaylist(901, change: .name("新歌单"))
            await store.waitForCacheWrites()

            XCTAssertEqual(store.playlists.first(where: { $0.id == 901 })?.title, "新歌单")
            XCTAssertEqual(store.playlistTracks[901], [101, 102])
            XCTAssertEqual(store.details[901]?.songs.map(\.id), [101, 102])
            XCTAssertEqual(store.details[901]?.loadedTrackCount, 2)
            let cached = try await store.pages.load(NeteasePlaylistDetail.self, scope: "1", key: "playlist:901")
            XCTAssertEqual(cached?.playlist.title, "新歌单")
            XCTAssertEqual(cached?.songs.map(\.id), [101, 102])
        }.value
    }

    func testPlaylistPrependResolvesAddedSongAndPreservesCachedSongsOnStaleDetail() async throws {
        try await Task { @MainActor in
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let suiteName = "NeteasePlaylistStaleAdd-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let initialDetail = """
            {
                "code": 200,
                "playlist": {
                    "id": 902,
                    "name": "测试歌单",
                    "creator": { "userId": 1, "nickname": "Tester" },
                    "trackCount": 2,
                    "specialType": 0,
                    "privacy": 0,
                    "subscribed": false,
                    "trackIds": [
                        { "id": 101, "at": 1700000000000 },
                        { "id": 102, "at": 1700000001000 }
                    ],
                    "tracks": [
                        { "id": 101, "name": "Song A", "ar": [{ "id": 1, "name": "Artist A" }], "al": { "id": 10, "name": "Album A" }, "dt": 180000 },
                        { "id": 102, "name": "Song B", "ar": [{ "id": 2, "name": "Artist B" }], "al": { "id": 20, "name": "Album B" }, "dt": 200000 }
                    ]
                }
            }
            """
            let staleBefore = """
            {
                "code": 200,
                "playlist": {
                    "id": 902,
                    "name": "测试歌单",
                    "creator": { "userId": 1, "nickname": "Tester" },
                    "trackCount": 2,
                    "specialType": 0,
                    "privacy": 0,
                    "subscribed": false,
                    "trackIds": [
                        { "id": 101, "at": 1700000000000 },
                        { "id": 102, "at": 1700000001000 }
                    ],
                    "tracks": []
                }
            }
            """
            let addedSongReply = """
            {
                "code": 200,
                "songs": [
                    { "id": 103, "name": "Song C", "ar": [{ "id": 3, "name": "Artist C" }], "al": { "id": 30, "name": "Album C" }, "dt": 210000 }
                ]
            }
            """
            let session = NeteaseReplySequenceProtocol.session([
                initialDetail,
                staleBefore,
                #"{"code":200}"#,
                initialDetail,
                addedSongReply
            ])
            defer { session.invalidateAndCancel() }
            let transport = NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
            let store = NeteaseMusicStore(client: NeteaseMusicClient(transport: transport), directory: tempDir, defaults: defaults)
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 1, nickname: "Tester", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "token", csrf: "csrf")
            )
            await store.activate(saved, refresh: false)
            store.playlists = [
                NeteaseMusicPlaylist(id: 902, title: "测试歌单", creator: "Tester", creatorID: 1,
                                     artworkURL: nil, trackCount: 2, isFavorites: false,
                                     isSubscribed: false, privacy: 0, specialType: 0)
            ]
            await store.loadPlaylist(id: 902, force: true)
            XCTAssertEqual(store.playlistTracks[902], [101, 102])

            try await store.changeAccountPlaylist(902, change: .tracks(.prepend([103])))
            await store.waitForCacheWrites()

            XCTAssertEqual(store.playlistTracks[902], [103, 101, 102])
            XCTAssertEqual(store.details[902]?.orderedTrackIDs, [103, 101, 102])
            XCTAssertEqual(store.details[902]?.songs.map(\.id), [103, 101, 102])
            XCTAssertEqual(store.details[902]?.loadedTrackCount, 3)
            XCTAssertTrue(store.details[902]?.isComplete == true)

            // Companion verification: if /api/v3/song/detail omits "songs" (empty {"code":200}),
            // the unresolved prepended ID must NOT be marked loaded or make isComplete == true.
            let emptySongDetailDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: emptySongDetailDir) }
            let emptySession = NeteaseReplySequenceProtocol.session([
                initialDetail,
                staleBefore,
                #"{"code":200}"#,
                initialDetail,
                #"{"code":200}"#
            ])
            defer { emptySession.invalidateAndCancel() }
            let emptyStore = NeteaseMusicStore(
                client: NeteaseMusicClient(transport: NeteaseAccountClient(session: emptySession, deviceID: "FIXEDDEVICE12345678901234567890123456")),
                directory: emptySongDetailDir,
                defaults: defaults
            )
            await emptyStore.activate(saved, refresh: false)
            emptyStore.playlists = store.playlists
            await emptyStore.loadPlaylist(id: 902, force: true)
            try await emptyStore.changeAccountPlaylist(902, change: .tracks(.prepend([104])))
            await emptyStore.waitForCacheWrites()

            XCTAssertEqual(emptyStore.details[902]?.orderedTrackIDs, [104, 101, 102])
            XCTAssertEqual(emptyStore.details[902]?.songs.map(\.id), [101, 102])
            XCTAssertEqual(emptyStore.details[902]?.loadedTrackCount, 2)
            XCTAssertEqual(emptyStore.details[902]?.isComplete, false)
        }.value
    }

    func testArtistDiscographyRoutesSinglesAndEPsSeparatelyFromAlbumsAndCompilations() async throws {
        // Direct classification checks
        XCTAssertTrue(ArtistMusicIntegration.isSingleOrEPRelease("Single"))
        XCTAssertTrue(ArtistMusicIntegration.isSingleOrEPRelease("EP"))
        XCTAssertTrue(ArtistMusicIntegration.isSingleOrEPRelease("EP/Single"))
        XCTAssertTrue(ArtistMusicIntegration.isSingleOrEPRelease("  ep/single "))
        XCTAssertFalse(ArtistMusicIntegration.isSingleOrEPRelease("专辑"))
        XCTAssertFalse(ArtistMusicIntegration.isSingleOrEPRelease("Album"))
        XCTAssertFalse(ArtistMusicIntegration.isSingleOrEPRelease("精选集"))
        XCTAssertFalse(ArtistMusicIntegration.isSingleOrEPRelease("合集"))
        XCTAssertFalse(ArtistMusicIntegration.isSingleOrEPRelease(""))

        // End-to-end ArtistMusicIntegration.artistDetail(_:) routing check
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let urlSession = NeteaseCapturedHandlerProtocol.session { request in
            let path = request.url?.path ?? ""
            if path == "/eapi/v1/artist/500" {
                return #"{"code":200,"artist":{"id":500,"name":"Test Artist"},"hotSongs":[{"id":1,"name":"Track 1","ar":[{"id":500,"name":"Test Artist"}],"al":{"id":10,"name":"Main Album"},"dt":180000}]}"#
            }
            if path == "/eapi/artist/albums/500" {
                return """
                {
                  "code": 200,
                  "more": false,
                  "hotAlbums": [
                    {"id": 101, "name": "Studio Album", "type": "专辑", "size": 12, "publishTime": 1700000000000},
                    {"id": 102, "name": "Best Of Collection", "type": "精选集", "size": 20, "publishTime": 1690000000000},
                    {"id": 103, "name": "Live Recording", "type": "Live", "size": 10, "publishTime": 1680000000000},
                    {"id": 104, "name": "Hit Single", "type": "Single", "size": 1, "publishTime": 1670000000000},
                    {"id": 105, "name": "Mini EP", "type": "EP", "size": 4, "publishTime": 1660000000000},
                    {"id": 106, "name": "Combo Single", "type": "EP/Single", "size": 2, "publishTime": 1650000000000}
                  ]
                }
                """
            }
            if path == "/eapi/artist/introduction" {
                return #"{"code":200,"briefDesc":"Bio","introduction":[]}"#
            }
            if path == "/eapi/discovery/simiArtist" {
                return #"{"code":200,"artists":[]}"#
            }
            return #"{"code":200}"#
        }
        defer { urlSession.invalidateAndCancel() }

        let client = NeteaseMusicClient(
            transport: NeteaseAccountClient(session: urlSession, deviceID: "FIXEDDEVICE12345678901234567890123456")
        )
        let artistStore = NeteaseArtistStore(client: client, directory: directory, artworkSession: self.offlineArtworkSession())
        let account = NeteaseAccount(
            readSession: { nil },
            saveSession: { _ in },
            deleteSession: {},
            validateCredential: { _ in NeteaseProfile(userID: 1, nickname: "User", avatarURL: nil) },
            cachedAvatar: { _ in nil },
            loadAvatar: { _ in Data() },
            clearAvatarCache: {},
            artists: artistStore
        )
        let container = AppContainer()
        let integration = ArtistMusicIntegration(account: account, container: container)
        integration.connect()
        await artistStore.activate(nil, refresh: false)
        await artistStore.loadArtist(id: 500, force: true)

        let detail = try XCTUnwrap(integration.artistDetail(500))
        XCTAssertEqual(detail.singles.map(\.title), ["Hit Single", "Mini EP", "Combo Single"])
        XCTAssertEqual(detail.albums.map(\.title), ["Studio Album", "Best Of Collection", "Live Recording"])
    }

    func testOwnPlaylistCannotBeMutatedToSubscribedAndHomeDetailTreatsItAsInLibrary() async throws {
        try await Task { @MainActor in
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let suiteName = "NeteaseOwnPlaylistGuard-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let session = NeteaseFavoriteRouteProtocol.session(routes: [
                "/eapi/playlist/subscribe": #"{"code":200}"#,
                "/eapi/user/playlist": #"{"code":200,"more":false,"playlist":[]}"#
            ])
            defer { session.invalidateAndCancel() }
            let client = NeteaseMusicClient(
                transport: NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
            )
            let musicStore = NeteaseMusicStore(client: client, directory: tempDir.appending(path: "music"), defaults: defaults)
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 1, nickname: "Tester", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "token", csrf: "csrf")
            )
            await musicStore.activate(saved, refresh: false)
            musicStore.playlists = [
                NeteaseMusicPlaylist(id: 901, title: "我的自建歌单", creator: "Tester", creatorID: 1,
                                     artworkURL: nil, trackCount: 2, isFavorites: false,
                                     isSubscribed: false, privacy: 0, specialType: 0),
                NeteaseMusicPlaylist(id: 902, title: "收藏歌单", creator: "Other", creatorID: 2,
                                     artworkURL: nil, trackCount: 2, isFavorites: false,
                                     isSubscribed: true, privacy: 0, specialType: 0)
            ]

            // Attempting to subscribe an already-owned playlist must not flip isSubscribed to true.
            try await musicStore.setPlaylistSubscribed(id: 901, subscribed: true)
            XCTAssertEqual(musicStore.playlists.first(where: { $0.id == 901 })?.isSubscribed, false)

            // Verify offersCollection semantics for owned, subscribed, uncollected, and guest items.
            let account = NeteaseAccount(
                readSession: { saved },
                saveSession: { _ in },
                deleteSession: {},
                validateCredential: { _ in saved.profile },
                cachedAvatar: { _ in nil },
                loadAvatar: { _ in Data() },
                clearAvatarCache: {},
                music: musicStore
            )
            await account.restoreCachedContent()
            musicStore.playlists = [
                NeteaseMusicPlaylist(id: 901, title: "我的自建歌单", creator: "Tester", creatorID: 1,
                                     artworkURL: nil, trackCount: 2, isFavorites: false,
                                     isSubscribed: false, privacy: 0, specialType: 0),
                NeteaseMusicPlaylist(id: 902, title: "收藏歌单", creator: "Other", creatorID: 2,
                                     artworkURL: nil, trackCount: 2, isFavorites: false,
                                     isSubscribed: true, privacy: 0, specialType: 0)
            ]
            let container = AppContainer()
            let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false, defaults: defaults)
            let homeIntegration = HomeMusicIntegration(account: account, container: container, player: player)
            homeIntegration.connect()
            homeIntegration.owner = "1"

            _ = homeIntegration.destination(for: .playlist("home:playlist:901"))
            let ownPlaceholder = try XCTUnwrap(homeIntegration.detailLibrary.playlist("home:playlist:901"))
            XCTAssertTrue(ownPlaceholder.isInLibrary)
            XCTAssertFalse(ownPlaceholder.isSubscribed)
            XCTAssertFalse(ownPlaceholder.offersCollection)

            _ = homeIntegration.destination(for: .playlist("home:playlist:902"))
            let subscribedPlaceholder = try XCTUnwrap(homeIntegration.detailLibrary.playlist("home:playlist:902"))
            XCTAssertTrue(subscribedPlaceholder.isInLibrary)
            XCTAssertTrue(subscribedPlaceholder.isSubscribed)
            XCTAssertFalse(subscribedPlaceholder.offersCollection)

            _ = homeIntegration.destination(for: .playlist("home:playlist:999"))
            let uncollectedPlaceholder = try XCTUnwrap(homeIntegration.detailLibrary.playlist("home:playlist:999"))
            XCTAssertEqual(uncollectedPlaceholder.sourceOwnerID, "1")
            XCTAssertFalse(uncollectedPlaceholder.isInLibrary)
            XCTAssertFalse(uncollectedPlaceholder.isSubscribed)
            XCTAssertTrue(uncollectedPlaceholder.offersCollection)

            // Guest viewing an online playlist must see offersCollection == true (shows + -> login).
            homeIntegration.owner = nil
            _ = homeIntegration.destination(for: .playlist("home:playlist:888"))
            let guestPlaceholder = try XCTUnwrap(homeIntegration.detailLibrary.playlist("home:playlist:888"))
            XCTAssertNil(guestPlaceholder.sourceOwnerID)
            XCTAssertFalse(guestPlaceholder.isInLibrary)
            XCTAssertTrue(guestPlaceholder.offersCollection)
        }.value
    }

    private static let favoriteTestPlaylistsResponse = """
    {
        "code": 200,
        "more": false,
        "playlist": [
            {
                "id": 900,
                "name": "我喜欢的音乐",
                "creator": { "userId": 1, "nickname": "Tester" },
                "trackCount": 1,
                "specialType": 5
            }
        ]
    }
    """

    private static let favoriteTestDetailResponse = """
    {
        "code": 200,
        "playlist": {
            "id": 900,
            "name": "我喜欢的音乐",
            "creator": { "userId": 1, "nickname": "Tester" },
            "trackCount": 1,
            "specialType": 5,
            "trackIds": [{ "id": 88001, "at": 1700000000000 }],
            "tracks": [{ "id": 88001, "name": "纯云盘曲目", "ar": [], "al": { "id": 0, "name": null }, "dt": 180000 }]
        }
    }
    """
}
