import Foundation
import FrontAMCore
import SwiftUI
import XCTest
@testable import NeoMusic

extension NeteaseHomeDynamicFeedTests {
    func testSimilarRoamingFMSendsOfficialSimilarArtistRadioPayload() async throws {
        NeteaseCaptureURLProtocol.captured.withLock { $0 = [] }
        let configuration = NeteaseAccountClient.sessionConfiguration()
        configuration.protocolClasses = [NeteaseCaptureURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let transport = NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
        let client = NeteaseMusicClient(transport: transport)
        let credential = try NeteaseCredential(musicU: "fixture-session")

        let songs = try await client.similarRoamingFM(
            sourceType: .artist,
            sourceIDs: [34758827, 47734911, 31265126],
            credential: credential,
            limit: 9
        )
        XCTAssertEqual(songs.map(\.id), [3360515719])

        let captured = NeteaseCaptureURLProtocol.captured.withLock { $0 }
        let request = try XCTUnwrap(captured.first(where: { $0.url?.path == "/eapi/v1/radio/get" }))
        let payload = try decodeEAPIPayload(request)
        XCTAssertEqual(payload["mode"] as? String, "SIMILAR")
        XCTAssertEqual(payload["sourceType"] as? String, "artist")
        XCTAssertEqual(payload["sourceIds"] as? String, "[34758827,47734911,31265126]")
        XCTAssertEqual(payload["limit"] as? Int, 9)
    }

    func testMusicFMListParsesCoverCardsEnrichesMissingArtworkAndResolvesRoamingStation() throws {
        let json: [String: Any] = [
            "code": 200,
            "data": [
                "blocks": [
                    [
                        "positionCode": "PAGE_RECOMMEND_MUSIC_FM_LIST",
                        "dslData": [
                            "blockResource": [
                                "title": "从你喜欢的歌曲开始漫游",
                                "resources": [
                                    [
                                        "resourceType": "similarSong",
                                        "resourceId": "[\"101\",\"102\",\"103\"]",
                                        "title": "唤晚风",
                                        "subTitle": "唤晚风、花开距离、千金胧梦",
                                        "coverImg": "http://p1.music.126.net/huanwanfeng.jpg?param=300y300"
                                    ],
                                    [
                                        "resourceType": "song",
                                        "resourceId": "201",
                                        "title": "情绪未响应",
                                        "subTitle": "情绪未响应、丑橘、想和你"
                                    ],
                                    [
                                        "resourceType": "fm",
                                        "resourceId": "fm_custom",
                                        "title": "永久に",
                                        "subTitle": "永久に、星空",
                                        "action": "orpheus://radio?mode=SIMILAR&sourceIds=%5B301%2C302%5D"
                                    ]
                                ]
                            ]
                        ]
                    ]
                ],
                "hasMore": false,
                "cursor": "1"
            ]
        ]

        let data = try JSONSerialization.data(withJSONObject: json)
        let parsed = try NeteaseRecommendPageParser.parsePage(from: data)
        XCTAssertEqual(parsed.blocks.count, 1)
        let rawBlock = parsed.blocks[0]
        XCTAssertEqual(rawBlock.title, "从你喜欢的歌曲开始漫游")
        XCTAssertEqual(rawBlock.shelfKind, .covers)
        XCTAssertEqual(rawBlock.resources.count, 3)
        XCTAssertEqual(rawBlock.resources[0].resolvedSeedSongIDs, [101, 102, 103])
        XCTAssertEqual(rawBlock.resources[0].artworkURL?.absoluteString, "https://p1.music.126.net/huanwanfeng.jpg")
        XCTAssertEqual(rawBlock.resources[1].resolvedSeedSongIDs, [201])
        XCTAssertNil(rawBlock.resources[1].artworkURL)
        XCTAssertEqual(rawBlock.resources[2].resolvedSeedSongIDs, [301, 302])

        let enrichedSong = NeteaseMusicSong(
            id: 201,
            title: "情绪未响应",
            artist: "示例歌手",
            album: "示例专辑",
            artworkURL: URL(string: "https://p1.music.126.net/qingxu.jpg"),
            duration: 210
        )
        let enrichedBlocks = NeteaseRecommendPageParser.enrichSongs(in: parsed.blocks, lookup: [201: enrichedSong])
        XCTAssertEqual(enrichedBlocks[0].resources[1].artworkURL?.absoluteString, "https://p1.music.126.net/qingxu.jpg")
        XCTAssertEqual(enrichedBlocks[0].resources[1].song?.id, 201)

        let feed = NeteaseHomeFeed(blocks: enrichedBlocks, hasMore: false, cursor: nil)
        let sections = HomeMusicIntegration.feedSections(feed, ownerID: "7", artwork: { _ in .playlist })
        XCTAssertEqual(sections.count, 1)
        XCTAssertEqual(sections[0].title, "从你喜欢的歌曲开始漫游")
        XCTAssertEqual(sections[0].kind, .covers)
        XCTAssertEqual(sections[0].items.map(\.title), ["唤晚风", "情绪未响应", "永久に"])
        XCTAssertEqual(sections[0].items.map(\.subtitle), ["唤晚风、花开距离、千金胧梦", "情绪未响应、丑橘、想和你", "永久に、星空"])
        XCTAssertEqual(sections[0].items.map(\.action), [.playSong, .playSong, .playSong])

        let station = try XCTUnwrap(HomeMusicIntegration.feedRoamingStation(feed, section: sections[0].id, item: sections[0].items[0].id))
        XCTAssertEqual(station.kind, .similarSong)
        XCTAssertEqual(station.seedIDs, [101, 102, 103])
        XCTAssertEqual(station.title, "从「唤晚风」漫游")
    }

    func testParseMusicFMListBlockPrioritizesActionAndExtInfoSongIDsOverPlaylistResourceID() throws {
        let json: [String: Any] = [
            "code": 200,
            "data": [
                "blocks": [
                    [
                        "positionCode": "PAGE_RECOMMEND_MUSIC_FM_LIST",
                        "dslData": [
                            "blockResource": [
                                "title": "从你喜欢的歌曲开始漫游",
                                "resources": [
                                    [
                                        "resourceType": "playList",
                                        "resourceId": "999999",
                                        "title": "漫游卡片A",
                                        "action": "orpheus://radio?mode=SIMILAR&sourceIds=%5B111%2C222%5D"
                                    ],
                                    [
                                        "resourceType": "playList",
                                        "resourceId": "888888",
                                        "title": "漫游卡片B",
                                        "action": "orpheus://fm/similar",
                                        "extInfo": [
                                            "songIds": [333, 444]
                                        ]
                                    ]
                                ]
                            ]
                        ]
                    ]
                ],
                "hasMore": false,
                "cursor": "1"
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: json)
        let parsed = try NeteaseRecommendPageParser.parsePage(from: data)
        let resources = try XCTUnwrap(parsed.blocks.first?.resources)
        XCTAssertEqual(resources.count, 2)
        XCTAssertEqual(resources[0].resolvedSeedSongIDs, [111, 222])
        XCTAssertEqual(resources[1].resolvedSeedSongIDs, [333, 444])
    }

    func testPerformSimilarSongStationUsesSimiSongGraphExpansionAndOnlyFallsBackToRadioWhenEmpty() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let songDetailJSON: @Sendable ([Int64]) -> String = { ids in
            let items = ids.map { id in
                #"{"id":\#(id),"name":"Song \#(id)","ar":[{"id":1,"name":"Artist 1"}],"al":{"id":10,"name":"Album 1"},"dt":180000}"#
            }.joined(separator: ",")
            return #"{"code":200,"songs":[\#(items)]}"#
        }
        let similarJSON: @Sendable ([Int64]) -> String = { ids in
            let items = ids.map { id in
                #"{"id":\#(id),"name":"Song \#(id)","duration":180000,"artists":[{"id":1,"name":"Artist 1"}],"album":{"id":10,"name":"Album 1"}}"#
            }.joined(separator: ",")
            return #"{"code":200,"songs":[\#(items)]}"#
        }
        let fmJSON: @Sendable ([Int64]) -> String = { ids in
            let items = ids.map { id in
                #"{"id":\#(id),"name":"Song \#(id)","duration":180000,"artists":[{"id":1,"name":"Artist 1"}],"album":{"id":10,"name":"Album 1"}}"#
            }.joined(separator: ",")
            return #"{"code":200,"data":[\#(items)]}"#
        }

        // Case 1: Single seed -> Hop-1 gives 5 tracks (total 6 < 10) -> triggers Hop-2 on first 2 Hop-1 tracks, capped to 14, NO /radio/get
        do {
            let simiMap: [Int64: [Int64]] = [
                101: [201, 202, 203, 204, 205],
                201: [301, 302, 303, 304, 305],
                202: [201, 401, 402, 403, 404, 405]
            ]
            let urlSession = NeteaseCapturedHandlerProtocol.session { request in
                let path = request.url?.path ?? ""
                if path == "/eapi/v3/song/detail" {
                    return songDetailJSON([101])
                }
                if path == "/eapi/v1/discovery/simiSong",
                   let payload = try? Self.decodeEAPIPayloadStatic(request),
                   let songID = (payload["songid"] as? NSNumber)?.int64Value {
                    return similarJSON(simiMap[songID] ?? [])
                }
                return #"{"code":500}"#
            }
            defer { urlSession.invalidateAndCancel() }
            let client = NeteaseMusicClient(
                transport: NeteaseAccountClient(session: urlSession, deviceID: "FIXEDDEVICE12345678901234567890123456")
            )
            let store = NeteaseHomeStore(client: client, directory: directory.appending(path: "single"), artworkSession: self.offlineArtworkSession())
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 7, nickname: "Listener", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "fixture-session")
            )
            await store.activate(saved, refresh: false)

            let songs = try await store.performSimilarSongStation(cardID: "card-single", songIDs: [101])
            XCTAssertEqual(
                songs.map(\.id),
                [101, 201, 202, 203, 204, 205, 301, 401, 302, 402, 303, 403, 304, 404]
            )

            let captured = NeteaseCapturedHandlerProtocol.state.withLock(\.requests)
            XCTAssertFalse(captured.contains { $0.url?.path == "/eapi/v1/radio/get" })
            let queriedSongIDs = Set(captured.compactMap { request -> Int64? in
                guard request.url?.path == "/eapi/v1/discovery/simiSong",
                      let payload = try? decodeEAPIPayload(request) else { return nil }
                return (payload["songid"] as? NSNumber)?.int64Value
            })
            XCTAssertEqual(queriedSongIDs, [101, 201, 202])
        }

        // Case 2: Multi-seed -> 2 seeds + 10 interleaved Hop-1 = 12 >= 10 -> no Hop-2 and no /radio/get
        do {
            let simiMap: [Int64: [Int64]] = [
                101: [201, 202, 203, 204, 205],
                102: [301, 302, 303, 304, 305]
            ]
            let urlSession = NeteaseCapturedHandlerProtocol.session { request in
                let path = request.url?.path ?? ""
                if path == "/eapi/v3/song/detail" {
                    return songDetailJSON([101, 102])
                }
                if path == "/eapi/v1/discovery/simiSong",
                   let payload = try? Self.decodeEAPIPayloadStatic(request),
                   let songID = (payload["songid"] as? NSNumber)?.int64Value {
                    return similarJSON(simiMap[songID] ?? [])
                }
                return #"{"code":500}"#
            }
            defer { urlSession.invalidateAndCancel() }
            let client = NeteaseMusicClient(
                transport: NeteaseAccountClient(session: urlSession, deviceID: "FIXEDDEVICE12345678901234567890123456")
            )
            let store = NeteaseHomeStore(client: client, directory: directory.appending(path: "multi"), artworkSession: self.offlineArtworkSession())
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 7, nickname: "Listener", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "fixture-session")
            )
            await store.activate(saved, refresh: false)

            let songs = try await store.performSimilarSongStation(cardID: "card-multi", songIDs: [101, 102])
            XCTAssertEqual(
                songs.map(\.id),
                [101, 102, 201, 301, 202, 302, 203, 303, 204, 304, 205, 305]
            )

            let captured = NeteaseCapturedHandlerProtocol.state.withLock(\.requests)
            XCTAssertFalse(captured.contains { $0.url?.path == "/eapi/v1/radio/get" })
            let queriedSongIDs = Set(captured.compactMap { request -> Int64? in
                guard request.url?.path == "/eapi/v1/discovery/simiSong",
                      let payload = try? decodeEAPIPayload(request) else { return nil }
                return (payload["songid"] as? NSNumber)?.int64Value
            })
            XCTAssertEqual(queriedSongIDs, [101, 102])
        }

        // Case 3: Obscure track with 0 simiSong neighbors -> last-resort fallback to similarRoamingFM
        do {
            let urlSession = NeteaseCapturedHandlerProtocol.session { request in
                let path = request.url?.path ?? ""
                if path == "/eapi/v3/song/detail" {
                    return songDetailJSON([999])
                }
                if path == "/eapi/v1/discovery/simiSong" {
                    return similarJSON([])
                }
                if path == "/eapi/v1/radio/get" {
                    return fmJSON([801, 802])
                }
                return #"{"code":500}"#
            }
            defer { urlSession.invalidateAndCancel() }
            let client = NeteaseMusicClient(
                transport: NeteaseAccountClient(session: urlSession, deviceID: "FIXEDDEVICE12345678901234567890123456")
            )
            let store = NeteaseHomeStore(client: client, directory: directory.appending(path: "obscure"), artworkSession: self.offlineArtworkSession())
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 7, nickname: "Listener", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "fixture-session")
            )
            await store.activate(saved, refresh: false)

            let songs = try await store.performSimilarSongStation(cardID: "card-obscure", songIDs: [999])
            XCTAssertEqual(songs.map(\.id), [999, 801, 802])
            let captured = NeteaseCapturedHandlerProtocol.state.withLock(\.requests)
            XCTAssertTrue(captured.contains { $0.url?.path == "/eapi/v1/discovery/simiSong" })
            XCTAssertTrue(captured.contains { $0.url?.path == "/eapi/v1/radio/get" })
        }
    }

    func testAutoplayFallsBackToSimilarRadioOnlyAfterExcludingQueuedTracks() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let urlSession = NeteaseCapturedHandlerProtocol.session { request in
            let song = #"{"id":101,"name":"Seed","duration":180000,"artists":[{"id":1,"name":"Artist"}],"album":{"id":10,"name":"Album"}}"#
            if request.url?.path == "/eapi/v1/discovery/simiSong" {
                return #"{"code":200,"songs":[\#(song)]}"#
            }
            if request.url?.path == "/eapi/v1/radio/get" {
                let other = song.replacingOccurrences(of: "101", with: "201")
                return #"{"code":200,"data":[\#(song),\#(other)]}"#
            }
            return #"{"code":500}"#
        }
        defer { urlSession.invalidateAndCancel() }
        let client = NeteaseMusicClient(transport: NeteaseAccountClient(session: urlSession,
            deviceID: "FIXEDDEVICE12345678901234567890123456"))
        let store = NeteaseHomeStore(client: client, directory: directory, artworkSession: offlineArtworkSession())
        let session = NeteaseSavedSession(profile: NeteaseProfile(userID: 7, nickname: "Listener", avatarURL: nil),
                                          credential: try NeteaseCredential(musicU: "fixture-session"))
        await store.activate(session, refresh: false)
        let songs = try await store.autoplaySimilarSongs(sourceType: .song, sourceIDs: [101, 101], excluding: [101])
        XCTAssertEqual(songs.map(\.id), [201])
        let requests = NeteaseCapturedHandlerProtocol.state.withLock(\.requests)
        XCTAssertEqual(requests.compactMap { $0.url?.path }, ["/eapi/v1/discovery/simiSong", "/eapi/v1/radio/get"])
    }

    func testSimilarArtistsAutoplayResolvesArtistIDsOrFallsBackWhenSeedLacksArtistReferences() async throws {
        try await Task { @MainActor in
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let suiteName = "SimilarArtistsFallback-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let urlSession = NeteaseCapturedHandlerProtocol.session { request in
                let path = request.url?.path ?? ""
                if path == "/eapi/v3/song/detail" {
                    return #"{"code":200,"songs":[{"id":101,"name":"Cloud Seed","ar":[],"al":{"id":0,"name":""},"dt":180000}]}"#
                }
                if path == "/eapi/v1/discovery/simiSong" {
                    return #"{"code":200,"songs":[{"id":202,"name":"Fallback Similar","duration":180000,"artists":[{"id":9,"name":"Artist 9"}],"album":{"id":20,"name":"Album 20"}}]}"#
                }
                return #"{"code":500}"#
            }
            defer { urlSession.invalidateAndCancel() }

            let client = NeteaseMusicClient(
                transport: NeteaseAccountClient(session: urlSession, deviceID: "FIXEDDEVICE12345678901234567890123456")
            )
            let homeStore = NeteaseHomeStore(client: client, directory: directory, artworkSession: self.offlineArtworkSession())
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 7, nickname: "Listener", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "fixture-session")
            )
            await homeStore.activate(saved, refresh: false)

            let account = NeteaseAccount(
                readSession: { saved },
                saveSession: { _ in },
                deleteSession: {},
                validateCredential: { _ in saved.profile },
                cachedAvatar: { _ in nil },
                loadAvatar: { _ in Data() },
                clearAvatarCache: {},
                home: homeStore
            )
            await account.restoreCachedContent()
            await account.restoreHomeCachedContent()
            let seedSong = LibrarySongItem(
                id: "netease:7:101",
                title: "Cloud Seed",
                artist: "Unknown",
                album: "Cloud",
                albumArtist: "Unknown",
                trackNumber: 1,
                artwork: .missing,
                artistReferences: []
            )
            let player = NowPlayingModel(queue: [seedSong], currentIndex: 0, isPlaying: false, defaults: defaults)
            let integration = HomeMusicIntegration(account: account, container: AppContainer(), player: player)
            integration.connect()
            integration.owner = "7"

            let provider = try XCTUnwrap(player.continuationProvider)
            let fetched = try await provider.fetchRecommendations(for: .init(mode: .similarArtists, current: seedSong, seeds: [seedSong], replacing: false))
            XCTAssertEqual(fetched.map(\.onlineSongID), [202],
                           "When similarArtists seed lacks artistReferences and song detail has no artist IDs, autoplay must fall back to similar songs instead of returning []")
        }.value
    }

    func testNextSimilarRoamingSongsForSongExpandsViaSimiSongOnRelaySeedsWithoutRadioGet() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let similarJSON: @Sendable ([Int64]) -> String = { ids in
            let items = ids.map { id in
                #"{"id":\#(id),"name":"Song \#(id)","duration":180000,"artists":[{"id":1,"name":"Artist 1"}],"album":{"id":10,"name":"Album 1"}}"#
            }.joined(separator: ",")
            return #"{"code":200,"songs":[\#(items)]}"#
        }

        // Case 1: No relay seeds -> expands sourceIDs directly via /api/v1/discovery/simiSong without /radio/get
        do {
            let urlSession = NeteaseCapturedHandlerProtocol.session { request in
                guard request.url?.path == "/eapi/v1/discovery/simiSong" else { return #"{"code":500}"# }
                return similarJSON([101, 201, 202])
            }
            defer { urlSession.invalidateAndCancel() }
            let client = NeteaseMusicClient(
                transport: NeteaseAccountClient(session: urlSession, deviceID: "FIXEDDEVICE12345678901234567890123456")
            )
            let store = NeteaseHomeStore(client: client, directory: directory.appending(path: "source-only"), artworkSession: self.offlineArtworkSession())
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 7, nickname: "Listener", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "fixture-session")
            )
            await store.activate(saved, refresh: false)

            let nextSongs = try await store.nextSimilarRoamingSongs(
                sourceType: .song,
                sourceIDs: [101],
                excluding: [101, 102]
            )
            XCTAssertEqual(nextSongs.map(\.id), [201, 202])
            let captured = NeteaseCapturedHandlerProtocol.state.withLock(\.requests)
            XCTAssertEqual(captured.map { $0.url?.path ?? "" }, ["/eapi/v1/discovery/simiSong"])
            XCTAssertEqual(try decodeEAPIPayload(captured[0])["songid"] as? Int, 101)
        }

        // Case 2: First 3 relay parents overlap excluding -> tries next batch of 3 relay parents, ignores transient 500, interleaves & caps at 12, never calls /radio/get
        do {
            let urlSession = NeteaseCapturedHandlerProtocol.session { request in
                guard request.url?.path == "/eapi/v1/discovery/simiSong",
                      let payload = try? Self.decodeEAPIPayloadStatic(request),
                      let songID = (payload["songid"] as? NSNumber)?.int64Value else {
                    return #"{"code":500}"#
                }
                switch songID {
                case 201, 202, 203:
                    return similarJSON([101, 102, 201])
                case 204:
                    return #"{"code":500}"#
                case 205:
                    return similarJSON(Array<Int64>(401...410))
                case 206:
                    return similarJSON(Array<Int64>(501...510))
                default:
                    return similarJSON([])
                }
            }
            defer { urlSession.invalidateAndCancel() }
            let client = NeteaseMusicClient(
                transport: NeteaseAccountClient(session: urlSession, deviceID: "FIXEDDEVICE12345678901234567890123456")
            )
            let store = NeteaseHomeStore(client: client, directory: directory.appending(path: "relay-batches"), artworkSession: self.offlineArtworkSession())
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 7, nickname: "Listener", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "fixture-session")
            )
            await store.activate(saved, refresh: false)

            let nextSongs = try await store.nextSimilarRoamingSongs(
                sourceType: .song,
                sourceIDs: [101],
                relaySeedIDs: [201, 202, 203, 204, 205, 206],
                excluding: [101, 102, 201, 202, 203, 204, 205, 206]
            )
            XCTAssertEqual(
                nextSongs.map(\.id),
                [401, 501, 402, 502, 403, 503, 404, 504, 405, 505, 406, 506]
            )

            let captured = NeteaseCapturedHandlerProtocol.state.withLock(\.requests)
            XCTAssertFalse(captured.contains { $0.url?.path == "/eapi/v1/radio/get" })
            XCTAssertTrue(captured.allSatisfy { $0.url?.path == "/eapi/v1/discovery/simiSong" })
            let queriedSongIDs = Set(captured.compactMap { request -> Int64? in
                guard let payload = try? decodeEAPIPayload(request) else { return nil }
                return (payload["songid"] as? NSNumber)?.int64Value
            })
            XCTAssertEqual(queriedSongIDs, [201, 202, 203, 204, 205, 206])
        }

        // Case 3: Every parent only yields already-excluded songs -> returns [] cleanly without calling /radio/get
        do {
            let urlSession = NeteaseCapturedHandlerProtocol.session { request in
                guard request.url?.path == "/eapi/v1/discovery/simiSong" else { return #"{"code":500}"# }
                return similarJSON([101, 201])
            }
            defer { urlSession.invalidateAndCancel() }
            let client = NeteaseMusicClient(
                transport: NeteaseAccountClient(session: urlSession, deviceID: "FIXEDDEVICE12345678901234567890123456")
            )
            let store = NeteaseHomeStore(client: client, directory: directory.appending(path: "exhausted"), artworkSession: self.offlineArtworkSession())
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 7, nickname: "Listener", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "fixture-session")
            )
            await store.activate(saved, refresh: false)

            let nextSongs = try await store.nextSimilarRoamingSongs(
                sourceType: .song,
                sourceIDs: [101],
                relaySeedIDs: [201],
                excluding: [101, 201]
            )
            XCTAssertTrue(nextSongs.isEmpty)
            let captured = NeteaseCapturedHandlerProtocol.state.withLock(\.requests)
            XCTAssertFalse(captured.contains { $0.url?.path == "/eapi/v1/radio/get" })
            XCTAssertTrue(captured.allSatisfy { $0.url?.path == "/eapi/v1/discovery/simiSong" })
        }
    }

    func testPerformSimilarArtistStationUsesArtistHotSongsAndSimiArtistWithoutRadioGet() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let artistDetailJSON: @Sendable (Int64, [Int64]) -> String = { artistID, songIDs in
            let songs = songIDs.map { id in
                #"{"id":\#(id),"name":"Song \#(id)","ar":[{"id":\#(artistID),"name":"Artist \#(artistID)"}],"al":{"id":10,"name":"Album 1"},"dt":180000}"#
            }.joined(separator: ",")
            return #"{"code":200,"artist":{"id":\#(artistID),"name":"Artist \#(artistID)"},"hotSongs":[\#(songs)]}"#
        }
        let simiArtistJSON: @Sendable ([Int64]) -> String = { artistIDs in
            let artists = artistIDs.map { id in
                #"{"id":\#(id),"name":"Artist \#(id)"}"#
            }.joined(separator: ",")
            return #"{"code":200,"artists":[\#(artists)]}"#
        }
        let fmJSON: @Sendable ([Int64]) -> String = { ids in
            let items = ids.map { id in
                #"{"id":\#(id),"name":"Song \#(id)","duration":180000,"artists":[{"id":1,"name":"Artist 1"}],"album":{"id":10,"name":"Album 1"}}"#
            }.joined(separator: ",")
            return #"{"code":200,"data":[\#(items)]}"#
        }

        // Case 1: Signed-in station interleaves seed artist hot songs + /api/discovery/simiArtist hot songs, capped at 20, NEVER calls /radio/get
        do {
            let hotMap: [Int64: [Int64]] = [
                10: [1001, 1002, 1003, 1004, 1005],
                20: [2001, 2002, 2003, 2004, 2005],
                30: [3001, 3002, 3003, 3004, 3005],
                40: [4001, 4002, 4003, 4004, 4005],
                50: [5001, 5002, 5003, 5004, 5005]
            ]
            let simiMap: [Int64: [Int64]] = [
                10: [30, 40],
                20: [40, 50]
            ]
            let urlSession = NeteaseCapturedHandlerProtocol.session { request in
                let path = request.url?.path ?? ""
                if path.hasPrefix("/eapi/v1/artist/"),
                   let id = Int64(path.dropFirst("/eapi/v1/artist/".count)) {
                    return artistDetailJSON(id, hotMap[id] ?? [])
                }
                if path == "/eapi/discovery/simiArtist",
                   let payload = try? Self.decodeEAPIPayloadStatic(request),
                   let artistID = (payload["artistid"] as? NSNumber)?.int64Value {
                    return simiArtistJSON(simiMap[artistID] ?? [])
                }
                return #"{"code":500}"#
            }
            defer { urlSession.invalidateAndCancel() }
            let client = NeteaseMusicClient(
                transport: NeteaseAccountClient(session: urlSession, deviceID: "FIXEDDEVICE12345678901234567890123456")
            )
            let store = NeteaseHomeStore(client: client, directory: directory.appending(path: "artist-signed-in"), artworkSession: self.offlineArtworkSession())
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 7, nickname: "Listener", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "fixture-session")
            )
            await store.activate(saved, refresh: false)

            let songs = try await store.performSimilarArtistStation(cardID: "artist-card-1", artistIDs: [10, 20])
            XCTAssertEqual(songs.count, 20)
            XCTAssertEqual(
                Array(songs.prefix(10).map(\.id)),
                [1001, 2001, 3001, 4001, 5001, 1002, 2002, 3002, 4002, 5002]
            )

            let captured = NeteaseCapturedHandlerProtocol.state.withLock(\.requests)
            XCTAssertFalse(captured.contains { $0.url?.path == "/eapi/v1/radio/get" })
            let artistPaths = Set(captured.compactMap { $0.url?.path }.filter { $0.hasPrefix("/eapi/v1/artist/") })
            XCTAssertEqual(artistPaths, ["/eapi/v1/artist/10", "/eapi/v1/artist/20", "/eapi/v1/artist/30", "/eapi/v1/artist/40", "/eapi/v1/artist/50"])
            let simiIDs = Set(captured.compactMap { request -> Int64? in
                guard request.url?.path == "/eapi/discovery/simiArtist",
                      let payload = try? decodeEAPIPayload(request) else { return nil }
                return (payload["artistid"] as? NSNumber)?.int64Value
            })
            XCTAssertEqual(simiIDs, [10, 20])
        }

        // Case 2: Only falls back to /eapi/v1/radio/get when artist station returns 0 songs and signed in
        do {
            let urlSession = NeteaseCapturedHandlerProtocol.session { request in
                let path = request.url?.path ?? ""
                if path.hasPrefix("/eapi/v1/artist/"),
                   let id = Int64(path.dropFirst("/eapi/v1/artist/".count)) {
                    return artistDetailJSON(id, [])
                }
                if path == "/eapi/discovery/simiArtist" {
                    return simiArtistJSON([])
                }
                if path == "/eapi/v1/radio/get" {
                    return fmJSON([9001, 9002])
                }
                return #"{"code":500}"#
            }
            defer { urlSession.invalidateAndCancel() }
            let client = NeteaseMusicClient(
                transport: NeteaseAccountClient(session: urlSession, deviceID: "FIXEDDEVICE12345678901234567890123456")
            )
            let store = NeteaseHomeStore(client: client, directory: directory.appending(path: "artist-fallback"), artworkSession: self.offlineArtworkSession())
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 7, nickname: "Listener", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "fixture-session")
            )
            await store.activate(saved, refresh: false)

            let songs = try await store.performSimilarArtistStation(cardID: "artist-card-empty", artistIDs: [99])
            XCTAssertEqual(songs.map(\.id), [9001, 9002])
            let captured = NeteaseCapturedHandlerProtocol.state.withLock(\.requests)
            XCTAssertTrue(captured.contains { $0.url?.path == "/eapi/v1/artist/99" })
            XCTAssertTrue(captured.contains { $0.url?.path == "/eapi/discovery/simiArtist" })
            XCTAssertTrue(captured.contains { $0.url?.path == "/eapi/v1/radio/get" })
        }
    }

    func testNextSimilarRoamingSongsForArtistExpandsViaSimiArtistAndRelaySeedsWithoutRadioGet() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let artistDetailJSON: @Sendable (Int64, [Int64]) -> String = { artistID, songIDs in
            let songs = songIDs.map { id in
                #"{"id":\#(id),"name":"Song \#(id)","ar":[{"id":\#(artistID),"name":"Artist \#(artistID)"}],"al":{"id":10,"name":"Album 1"},"dt":180000}"#
            }.joined(separator: ",")
            return #"{"code":200,"artist":{"id":\#(artistID),"name":"Artist \#(artistID)"},"hotSongs":[\#(songs)]}"#
        }
        let simiArtistJSON: @Sendable ([Int64]) -> String = { artistIDs in
            let artists = artistIDs.map { id in
                #"{"id":\#(id),"name":"Artist \#(id)"}"#
            }.joined(separator: ",")
            return #"{"code":200,"artists":[\#(artists)]}"#
        }

        // Case 1: Expands relay + source artists via /api/discovery/simiArtist, prioritizes novel artists, interleaves, caps at 12, never calls /radio/get
        do {
            let simiMap: [Int64: [Int64]] = [
                201: [101, 301, 302],
                202: [201, 303]
            ]
            let hotMap: [Int64: [Int64]] = [
                301: Array<Int64>(3101...3106),
                302: Array<Int64>(3201...3206),
                303: Array<Int64>(3301...3306),
                101: [1101, 1102]
            ]
            let urlSession = NeteaseCapturedHandlerProtocol.session { request in
                let path = request.url?.path ?? ""
                if path == "/eapi/discovery/simiArtist",
                   let payload = try? Self.decodeEAPIPayloadStatic(request),
                   let artistID = (payload["artistid"] as? NSNumber)?.int64Value {
                    return simiArtistJSON(simiMap[artistID] ?? [])
                }
                if path.hasPrefix("/eapi/v1/artist/"),
                   let id = Int64(path.dropFirst("/eapi/v1/artist/".count)) {
                    return artistDetailJSON(id, hotMap[id] ?? [])
                }
                return #"{"code":500}"#
            }
            defer { urlSession.invalidateAndCancel() }
            let client = NeteaseMusicClient(
                transport: NeteaseAccountClient(session: urlSession, deviceID: "FIXEDDEVICE12345678901234567890123456")
            )
            let store = NeteaseHomeStore(client: client, directory: directory.appending(path: "artist-relay"), artworkSession: self.offlineArtworkSession())
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 7, nickname: "Listener", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "fixture-session")
            )
            await store.activate(saved, refresh: false)

            let nextSongs = try await store.nextSimilarRoamingSongs(
                sourceType: .artist,
                sourceIDs: [101],
                relaySeedIDs: [201, 202],
                excluding: [3101, 1101]
            )
            XCTAssertEqual(nextSongs.count, 12)
            XCTAssertFalse(nextSongs.contains { $0.id == 3101 || $0.id == 1101 })
            XCTAssertEqual(Array(nextSongs.prefix(4).map(\.id)), [3102, 3301, 3201, 1102])

            let captured = NeteaseCapturedHandlerProtocol.state.withLock(\.requests)
            XCTAssertFalse(captured.contains { $0.url?.path == "/eapi/v1/radio/get" })
            XCTAssertTrue(captured.contains { $0.url?.path == "/eapi/discovery/simiArtist" })
            XCTAssertTrue(captured.contains { $0.url?.path == "/eapi/v1/artist/301" })
            XCTAssertTrue(captured.contains { $0.url?.path == "/eapi/v1/artist/303" })
        }

        // Case 2: Similar artists only return excluded songs -> falls back to remaining parent artist hot songs without /radio/get
        do {
            let urlSession = NeteaseCapturedHandlerProtocol.session { request in
                let path = request.url?.path ?? ""
                if path == "/eapi/discovery/simiArtist" {
                    return simiArtistJSON([301])
                }
                if path == "/eapi/v1/artist/301" {
                    return artistDetailJSON(301, [1001])
                }
                if path == "/eapi/v1/artist/101" {
                    return artistDetailJSON(101, [1001, 1002, 1003])
                }
                return #"{"code":500}"#
            }
            defer { urlSession.invalidateAndCancel() }
            let client = NeteaseMusicClient(
                transport: NeteaseAccountClient(session: urlSession, deviceID: "FIXEDDEVICE12345678901234567890123456")
            )
            let store = NeteaseHomeStore(client: client, directory: directory.appending(path: "artist-parent-fallback"), artworkSession: self.offlineArtworkSession())
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 7, nickname: "Listener", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "fixture-session")
            )
            await store.activate(saved, refresh: false)

            let nextSongs = try await store.nextSimilarRoamingSongs(
                sourceType: .artist,
                sourceIDs: [101],
                relaySeedIDs: [],
                excluding: [1001]
            )
            XCTAssertEqual(nextSongs.map(\.id), [1002, 1003])
            let captured = NeteaseCapturedHandlerProtocol.state.withLock(\.requests)
            XCTAssertFalse(captured.contains { $0.url?.path == "/eapi/v1/radio/get" })
        }
    }
}
