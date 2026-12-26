import Foundation
import FrontAMCore
import SwiftUI
import XCTest
@testable import NeoMusic

@MainActor
final class NeteaseHomeDynamicFeedTests: XCTestCase {
    func offlineArtworkSession() -> URLSession {
        let s = PlayerTestFixtures.makeOfflineURLSession()
        addTeardownBlock { s.invalidateAndCancel() }
        return s
    }

    func makeSong(_ id: Int64, title: String, artist: String = "Artist") -> NeteaseMusicSong {
        .init(
            id: id,
            title: title,
            artist: artist,
            album: "Album",
            artworkURL: nil,
            duration: 180,
            albumID: id + 1_000
        )
    }

    private func makeBlock(
        code: String,
        title: String,
        creatives: [NeteaseHomeFeed.Creative]
    ) -> NeteaseHomeFeed.Block {
        .init(
            blockCode: code,
            uiElement: .init(mainTitle: nil, subTitle: .init(title: title), image: nil),
            creatives: creatives
        )
    }

    private func makeResource(
        type: String,
        id: Int64,
        title: String,
        subtitle: String = ""
    ) -> NeteaseHomeFeed.Resource {
        .init(
            type: type,
            id: id,
            title: title,
            artist: subtitle,
            image: nil
        )
    }

    func testHomeFeedSendsInitOnInitialLoadAndPullOnlyWhenShufflingLoadedRecommendFeed() async throws {
        NeteaseCaptureURLProtocol.captured.withLock { $0 = [] }
        let configuration = NeteaseAccountClient.sessionConfiguration()
        configuration.protocolClasses = [NeteaseCaptureURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let transport = NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: transport), directory: directory)
        let saved = NeteaseSavedSession(
            profile: NeteaseProfile(userID: 5, nickname: "Tester", avatarURL: nil),
            credential: try NeteaseCredential(musicU: "fixture-session")
        )
        await store.activate(saved, refresh: false)

        await store.retry(.feed)
        await store.refresh(force: true)

        let feedRequests = NeteaseCaptureURLProtocol.captured.withLock { $0 }.filter {
            $0.url?.path == "/eapi/link/page/rcmd/resource/show"
        }
        XCTAssertEqual(feedRequests.count, 2)
        guard feedRequests.count == 2 else { return }
        let firstPayload = try decodeEAPIPayload(feedRequests[0])
        let secondPayload = try decodeEAPIPayload(feedRequests[1])
        let firstExt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data((firstPayload["extJson"] as? String ?? "").utf8)) as? [String: Any])
        let secondExt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data((secondPayload["extJson"] as? String ?? "").utf8)) as? [String: Any])
        XCTAssertEqual(firstExt["refreshAction"] as? String, "init")
        XCTAssertEqual(secondExt["refreshAction"] as? String, "pull")
    }

    func testDynamicFeedPreservesNativeOrderSplitsDualReleaseBlockAndFiltersNonMusicBlocks() throws {
        let s1 = makeSong(101, title: "before light", artist: "keeno")
        let s2 = makeSong(102, title: "束花线", artist: "花譜")
        let s3 = makeSong(103, title: "雨女", artist: "TsukiP")
        let s4 = makeSong(104, title: "スロウリー", artist: "明透")
        let s5 = makeSong(105, title: "コンパスローズ", artist: "世界電情")
        let s6 = makeSong(106, title: "いつか分かる", artist: "nananinari")
        let s7 = makeSong(107, title: "夜行新曲", artist: "春猿火")
        let s8 = makeSong(108, title: "晨雾新曲", artist: "ヰ世界情緒")

        let feed = NeteaseHomeFeed(
            blocks: [
                makeBlock(code: "HOMEPAGE_BANNER", title: "横幅广告", creatives: [
                    .init(creativeId: "b1", creativeType: nil, uiElement: nil, resources: [makeResource(type: "album", id: 901, title: "广告专辑")])
                ]),
                makeBlock(code: "HOMEPAGE_BLOCK_OLD_DRAGON_BALL", title: "入口", creatives: []),
                makeBlock(code: "HOMEPAGE_BLOCK_PLAYLIST_RCMD", title: "推荐歌单", creatives: [
                    .init(creativeId: "p1", creativeType: nil, uiElement: nil, resources: [makeResource(type: "list", id: 201, title: "夜晚散步")])
                ]),
                makeBlock(code: "HOMEPAGE_BLOCK_STYLE_RCMD", title: "根据你喜欢的歌曲推荐", creatives: [
                    .init(creativeId: "group-a", creativeType: nil, uiElement: nil, resources: [.init(song: s1), .init(song: s2)]),
                    .init(creativeId: "group-b", creativeType: nil, uiElement: nil, resources: [.init(song: s3), .init(song: s4)])
                ]),
                makeBlock(code: "HOMEPAGE_MUSIC_CALENDAR", title: "音乐日历", creatives: [
                    .init(creativeId: "cal-1", creativeType: nil, uiElement: nil, resources: [makeResource(type: "album", id: 902, title: "日历预告专辑")])
                ]),
                makeBlock(code: "HOMEPAGE_BLOCK_MGC_PLAYLIST", title: "你的雷达歌单", creatives: [
                    .init(creativeId: "r1", creativeType: nil, uiElement: nil, resources: [makeResource(type: "list", id: 202, title: "私人雷达", subtitle: "云音乐私人雷达")])
                ]),
                makeBlock(code: "HOMEPAGE_BLOCK_VIDEO_PLAYLIST", title: "视频合辑", creatives: [
                    .init(creativeId: "v1", creativeType: nil, uiElement: nil, resources: [makeResource(type: "list", id: 903, title: "视频歌单伪装")])
                ]),
                makeBlock(code: "HOMEPAGE_BLOCK_STYLE_RCMD", title: "专属你的「放松」精选", creatives: [
                    .init(creativeId: "relax-1", creativeType: nil, uiElement: nil, resources: [.init(song: s5)]),
                    .init(creativeId: "relax-2", creativeType: nil, uiElement: nil, resources: [.init(song: s6)])
                ]),
                makeBlock(code: "HOMEPAGE_VOICELIST_RCMD", title: "热门播客", creatives: [
                    .init(creativeId: "pod-1", creativeType: nil, uiElement: nil, resources: [makeResource(type: "list", id: 904, title: "播客节目")])
                ]),
                makeBlock(code: "HOMEPAGE_BLOCK_NEW_ALBUM_NEW_SONG", title: "新歌新碟", creatives: [
                    .init(creativeId: "new-s1", creativeType: nil, uiElement: nil, resources: [.init(song: s7)]),
                    .init(creativeId: "new-s2", creativeType: nil, uiElement: nil, resources: [.init(song: s8)]),
                    .init(creativeId: "new-a1", creativeType: nil, uiElement: nil, resources: [makeResource(type: "album", id: 301, title: "NEW ROMANCER", subtitle: "RIM")])
                ]),
                makeBlock(code: "HOMEPAGE_BLOCK_NEW_ALBUM_NEW_SONG", title: "每周新热趋势", creatives: [
                    .init(creativeId: "trend-1", creativeType: nil, uiElement: nil, resources: [makeResource(type: "list", id: 203, title: "独立电子新潮")])
                ])
            ],
            hasMore: false,
            cursor: nil
        )

        let sections = HomeMusicIntegration.feedSections(feed, ownerID: "42", artwork: { _ in .playlist })
        XCTAssertEqual(
            sections.map(\.title),
            [
                "推荐歌单",
                "根据你喜欢的歌曲推荐",
                "你的雷达歌单",
                "专属你的「放松」精选",
                "新歌速递",
                "新碟上架",
                "每周新热趋势"
            ]
        )
        XCTAssertEqual(
            sections.map(\.kind),
            [.covers, .songs, .covers, .songs, .songs, .covers, .covers]
        )
        XCTAssertEqual(Set(sections.map(\.id)).count, sections.count)

        let multiSongSection = sections[1]
        XCTAssertEqual(multiSongSection.items.map(\.groupID), ["group-a", "group-a", "group-b", "group-b"])
        let multiPlayback = try XCTUnwrap(
            HomeMusicIntegration.feedPlayback(feed, section: multiSongSection.id, item: "song/104")
        )
        XCTAssertEqual(multiPlayback.songs.map(\.id), [103, 104])
        XCTAssertEqual(multiPlayback.index, 1)

        let singleSongCreativeSection = sections[3]
        XCTAssertEqual(
            singleSongCreativeSection.items.map(\.groupID),
            [singleSongCreativeSection.id, singleSongCreativeSection.id]
        )
        let shelfPlayback = try XCTUnwrap(
            HomeMusicIntegration.feedPlayback(feed, section: singleSongCreativeSection.id, item: "song/106")
        )
        XCTAssertEqual(shelfPlayback.songs.map(\.id), [105, 106])
        XCTAssertEqual(shelfPlayback.index, 1)

        let splitNewSongsSection = sections[4]
        let newSongPlayback = try XCTUnwrap(
            HomeMusicIntegration.feedPlayback(feed, section: splitNewSongsSection.id, item: "song/108")
        )
        XCTAssertEqual(newSongPlayback.songs.map(\.id), [107, 108])
        XCTAssertTrue(newSongPlayback.givesFeedback)
    }

    func testHomeRestoresChartsTogetherAndUpdatesCoverAfterLateDetail() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pages = NeteasePageCache(directory: directory)
        let session = NeteaseSavedSession(
            profile: NeteaseProfile(userID: 7, nickname: "Listener", avatarURL: nil),
            credential: try NeteaseCredential(musicU: "fixture-session")
        )
        let ids: [Int64] = [101, 102, 103]
        let charts = makeBlock(code: "PAGE_RECOMMEND_RANK", title: "排行榜", creatives: [
            .init(creativeId: "rank", creativeType: nil, uiElement: nil, resources: ids.map {
                makeResource(type: "list", id: $0, title: "榜单 \($0)")
            })
        ])
        try await pages.save(NeteaseHomeFeed(blocks: [charts], hasMore: false, cursor: nil),
                             scope: "7", key: "feed")
        func saveDetail(_ id: Int64, cover: URL? = nil) async throws {
            let playlist = NeteaseMusicPlaylist(id: id, title: "榜单", creator: "Creator", creatorID: 1,
                                                artworkURL: nil, trackCount: 1, isFavorites: false)
            let song = NeteaseMusicSong(id: id, title: "Song", artist: "Artist", album: "Album",
                                       artworkURL: cover, duration: 180)
            try await pages.save(NeteasePlaylistDetail(playlist: playlist, songs: [song], addedTimes: [:]),
                                 scope: "7", key: "playlist:\(id)")
        }
        try await saveDetail(101)
        try await saveDetail(102)
        let store = NeteaseHomeStore(directory: directory, artworkSession: self.offlineArtworkSession())
        var published: [Int64] = []
        store.onDetailChange = { published.append($0) }
        await store.activate(session, refresh: false)
        XCTAssertEqual(published.sorted(), [101, 102])
        XCTAssertEqual(store.cachedSongs.map(\.id), [101, 102])
        XCTAssertEqual(store.songCatalogRevision, 1)
        XCTAssertTrue(store.isChartPlaylist(id: 103))
        XCTAssertNil(store.displayFeedBlocks.first?.resources.last?.artworkURL)

        let cover = try XCTUnwrap(URL(string: "https://example.org/cover.jpg"))
        try await saveDetail(103, cover: cover)
        _ = try await store.restoreCachedDetail(id: 103)
        XCTAssertEqual(store.displayFeedBlocks.first?.resources.last?.artworkURL, cover)
        await store.activate(nil, refresh: false)
        XCTAssertFalse(store.isChartPlaylist(id: 103))
        XCTAssertTrue(store.displayFeedBlocks.isEmpty)
    }

    func testDisplayFeedBlocksPreservesNativeFeedWithoutInsertingSupplementals() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = NeteaseProfile(userID: 7, nickname: "Listener", avatarURL: nil)
        let saved = NeteaseSavedSession(profile: profile, credential: try NeteaseCredential(musicU: "fixture-session"))
        let cache = NeteasePageCache(directory: directory)

        let fallbackPlaylist = NeteaseMusicPlaylist(
            id: 501, title: "每日精选歌单", creator: "Creator", creatorID: 1,
            artworkURL: nil, trackCount: 10, isFavorites: false
        )
        let fallbackFollowed = NeteaseHomeSupplemental.block(
            code: "NEOMUSIC_FOLLOWED_RELEASES",
            title: "你关注的艺人新动向",
            resources: [makeResource(type: "album", id: 601, title: "明透", subtitle: "明透")]
        )
        let fallbackNewSongs = NeteaseHomeSupplemental.block(
            code: "NEOMUSIC_NEW_SONGS",
            title: "新歌速递",
            resources: [.init(song: makeSong(701, title: "新歌一号"))]
        )
        let fallbackCharts = NeteaseHomeSupplemental.block(
            code: "NEOMUSIC_CHARTS",
            title: "排行榜",
            resources: [makeResource(type: "list", id: 801, title: "热歌榜")]
        )

        let sparseFeed = NeteaseHomeFeed(
            blocks: [
                makeBlock(code: "HOMEPAGE_BLOCK_STYLE_RCMD", title: "根据你喜欢的歌曲推荐", creatives: [
                    .init(creativeId: "c1", creativeType: nil, uiElement: nil, resources: [.init(song: makeSong(11, title: "Song A"))])
                ]),
                makeBlock(code: "HOMEPAGE_BLOCK_MGC_PLAYLIST", title: "你的雷达歌单", creatives: [
                    .init(creativeId: "c2", creativeType: nil, uiElement: nil, resources: [makeResource(type: "list", id: 12, title: "私人雷达")])
                ]),
                makeBlock(code: "HOMEPAGE_BLOCK_STYLE_RCMD", title: "专属你的「夜晚」精选", creatives: [
                    .init(creativeId: "c3", creativeType: nil, uiElement: nil, resources: [.init(song: makeSong(13, title: "Song B"))])
                ])
            ],
            hasMore: false,
            cursor: nil
        )

        try await cache.save(sparseFeed, scope: "7", key: "feed")
        try await cache.save([fallbackPlaylist], scope: "7", key: "recommendations")
        try await cache.save(fallbackFollowed, scope: "7", key: "home-followed")
        try await cache.save(fallbackNewSongs, scope: "7", key: "home-new-songs")
        try await cache.save(fallbackCharts, scope: "7", key: "home-charts")

        let sparseStore = NeteaseHomeStore(directory: directory, artworkSession: self.offlineArtworkSession())
        await sparseStore.activate(saved, refresh: false)
        XCTAssertEqual(
            sparseStore.displayFeedBlocks.map(\.title),
            [
                "根据你喜欢的歌曲推荐",
                "你的雷达歌单",
                "专属你的「夜晚」精选"
            ]
        )
        XCTAssertEqual(sparseStore.heroReleaseCandidates.map(\.resource.numericID), [601])
        XCTAssertEqual(sparseStore.hotChartID, 801)
        XCTAssertEqual(sparseStore.officialPlaylistCategory(id: 12), .radarPlaylists)
        XCTAssertNil(sparseStore.officialPlaylistCategory(id: 13))
        await sparseStore.activate(nil, refresh: false)
        XCTAssertNil(sparseStore.officialPlaylistCategory(id: 12))

        let richNativeFeed = NeteaseHomeFeed(
            blocks: [
                makeBlock(code: "HOMEPAGE_BLOCK_PLAYLIST_RCMD", title: "甄选歌单", creatives: [
                    .init(creativeId: "n1", creativeType: nil, uiElement: nil, resources: [makeResource(type: "list", id: 21, title: "原生歌单")])
                ]),
                makeBlock(code: "HOMEPAGE_BLOCK_OLD_SUBSCRIBE_ARTIST_NEW", title: "关注歌手新碟", creatives: [
                    .init(creativeId: "n2", creativeType: nil, uiElement: nil, resources: [makeResource(type: "album", id: 22, title: "原生新碟", subtitle: "RIM")])
                ]),
                makeBlock(code: "HOMEPAGE_BLOCK_NEW_ALBUM_NEW_SONG", title: "新歌速递", creatives: [
                    .init(creativeId: "n3", creativeType: nil, uiElement: nil, resources: [.init(song: makeSong(23, title: "原生新歌"))])
                ]),
                makeBlock(code: "HOMEPAGE_BLOCK_TOPLIST", title: "官方榜单", creatives: [
                    .init(creativeId: "n4", creativeType: nil, uiElement: nil, resources: [makeResource(type: "list", id: 24, title: "飙升榜")])
                ])
            ],
            hasMore: false,
            cursor: nil
        )
        try await cache.save(richNativeFeed, scope: "7", key: "feed")

        let richStore = NeteaseHomeStore(directory: directory, artworkSession: self.offlineArtworkSession())
        await richStore.activate(saved, refresh: false)
        XCTAssertEqual(
            richStore.displayFeedBlocks.map(\.title),
            ["甄选歌单", "关注歌手新碟", "新歌速递", "官方榜单"]
        )
    }

    func testHeroDeckInterleavesFluidCardsWithLatestReleaseSimilarSeedAndLiveNowPlayingUpdates() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixedNow = Date(timeIntervalSince1970: 1_765_440_000)
        let today = NeteaseHomeStore.day(fixedNow)
        let profile = NeteaseProfile(userID: 9, nickname: "Elster", avatarURL: nil)
        let saved = NeteaseSavedSession(profile: profile, credential: try NeteaseCredential(musicU: "fixture-session"))
        let cache = NeteasePageCache(directory: directory)

        let dailySeed = makeSong(301, title: "スロウリー", artist: "明透")
        let dailySnapshot = NeteaseDailySnapshot(date: today, songs: [dailySeed], id: today)
        let followedBlock = NeteaseHomeSupplemental.block(
            code: "NEOMUSIC_FOLLOWED_RELEASES",
            title: "你关注的艺人新动向",
            resources: [makeResource(type: "album", id: 401, title: "NEW ROMANCER", subtitle: "RIM")]
        )
        let nativeFeed = NeteaseHomeFeed(
            blocks: [
                makeBlock(code: "HOMEPAGE_BLOCK_MGC_PLAYLIST", title: "你的雷达歌单", creatives: [
                    .init(creativeId: "r1", creativeType: nil, uiElement: nil, resources: [
                        makeResource(type: "list", id: 501, title: "私人雷达", subtitle: "云音乐私人雷达")
                    ])
                ])
            ],
            hasMore: false,
            cursor: nil
        )

        try await cache.save(dailySnapshot, scope: "9", key: "daily:" + today)
        try await cache.save(followedBlock, scope: "9", key: "home-followed")
        try await cache.save(nativeFeed, scope: "9", key: "feed")

        let homeStore = NeteaseHomeStore(directory: directory, artworkSession: self.offlineArtworkSession(), now: { fixedNow })
        let account = NeteaseAccount(
            readSession: { saved },
            saveSession: { _ in },
            deleteSession: {},
            validateCredential: { _ in profile },
            cachedAvatar: { _ in nil },
            loadAvatar: { _ in Data() },
            clearAvatarCache: {},
            home: homeStore
        )
        await account.restoreCachedContent()
        await account.restoreHomeCachedContent()

        let radar = NeteaseMusicPlaylist(id: 501, title: "私人雷达", creator: "云音乐私人雷达", creatorID: 1,
                                         artworkURL: nil, trackCount: 0, isFavorites: false, updateFrequency: "每周五更新")
        homeStore.setDetail(.init(playlist: radar, songs: [], addedTimes: [:]), id: 501)

        let firstPlaying = LibrarySongItem(
            id: "netease:9:901",
            title: "束花线",
            artist: "花譜",
            album: "观测",
            albumArtist: "花譜",
            trackNumber: 1,
            artwork: .missing
        )
        let secondPlaying = LibrarySongItem(
            id: "netease:9:902",
            title: "before light",
            artist: "keeno",
            album: "before light",
            albumArtist: "keeno",
            trackNumber: 2,
            artwork: .missing
        )
        let emptyPlayer = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        let app = AppContainer()
        let integrationWithFallbackSeed = HomeMusicIntegration(account: account, container: app, player: emptyPlayer)
        integrationWithFallbackSeed.connect()

        let fallbackDeck = integrationWithFallbackSeed.heroDeckModel.items
        XCTAssertEqual(fallbackDeck.map(\.id), [
            "quick:dailySongs",
            "cover:album:401",
            "quick:heartMode",
            "cover:similar:301",
            "quick:privateRoaming",
            "cover:playlist:501",
            "quick:hotSongs"
        ])
        if case .coverCard(let radarCard) = fallbackDeck[5] {
            XCTAssertEqual(radarCard.subtitle, "每周五更新 · 发现与你合拍的旋律")
        } else {
            XCTFail("Expected fallback radar card")
        }
        if case .coverCard(let releaseCard) = fallbackDeck[1] {
            XCTAssertEqual(releaseCard.eyebrow, "最新发行")
            XCTAssertEqual(releaseCard.title, "NEW ROMANCER")
            XCTAssertEqual(releaseCard.subtitle, "RIM")
        } else {
            XCTFail("Expected latest release hero card at index 1")
        }
        if case .coverCard(let similarCard) = fallbackDeck[3] {
            XCTAssertEqual(similarCard.eyebrow, "从「スロウリー」听起")
            XCTAssertEqual(similarCard.title, "相似歌曲推荐")
        } else {
            XCTFail("Expected fallback similar-song hero card at index 3")
        }

        let livePlayer = NowPlayingModel(queue: [firstPlaying, secondPlaying], currentIndex: 0, isPlaying: false)
        let liveIntegration = HomeMusicIntegration(account: account, container: AppContainer(), player: livePlayer)
        liveIntegration.connect()
        XCTAssertEqual(liveIntegration.heroDeckModel.items[3].id, "cover:similar:901")

        livePlayer.select(1)
        await Task.yield()
        XCTAssertEqual(liveIntegration.heroDeckModel.items[3].id, "cover:similar:902")
        if case .coverCard(let updatedSimilar) = liveIntegration.heroDeckModel.items[3] {
            XCTAssertEqual(updatedSimilar.eyebrow, "从「before light」听起")
            XCTAssertEqual(updatedSimilar.subtitle, "keeno 与相似曲风")
        } else {
            XCTFail("Expected live similar-song hero card to track current online song")
        }

        livePlayer.isPlaying = true
        let entry = livePlayer.currentEntryID
        let key = "similarSong:902"
        let response = [makeSong(902, title: "before light"), makeSong(903, title: "Next"), makeSong(904, title: "Later")]
        liveIntegration.applySimilarStation(response, songIDs: [902], stationKey: key,
                                            stationTitle: "", requestedAt: livePlayer.playbackToken)
        XCTAssertNotEqual(livePlayer.currentEntryID, entry)
        XCTAssertEqual(livePlayer.queue.compactMap(\.onlineSongID), [902, 903, 904])
        XCTAssertEqual(livePlayer.current.onlineSongID, 903)
        XCTAssertEqual(livePlayer.upcoming.compactMap(\.onlineSongID), [904])
        XCTAssertEqual(liveIntegration.activeHeroStation?.key, key)
        XCTAssertEqual(liveIntegration.activeHeroStation?.queueGeneration, livePlayer.queueGeneration)
        XCTAssertEqual(liveIntegration.heroStationSessions[key]?.sourceTitle, "相似歌曲")
        XCTAssertEqual(liveIntegration.heroStationSessions[key]?.continuation, livePlayer.continuation)
    }

    func testRecommendPageParserFiltersPodcastsAdsShortcutKeepsDynamicSongTitleAndBuildsPlaceholders() throws {
        let json = #"""
        {
          "code": 200,
          "data": {
            "hasMore": false,
            "cursor": 18,
            "blocks": [
              {
                "positionCode": "PAGE_RECOMMEND_DAILY_RECOMMEND",
                "dslData": {
                  "blockResource": {
                    "title": "每日推荐",
                    "resources": [
                      {"resourceType": "dailySongs", "resourceId": "1540959188", "title": "每日推荐", "singleLineTitle": "今日限定好歌推荐", "subTitle": "每日推荐"},
                      {"resourceType": "similarArtist", "resourceId": "[\"1\",\"2\"]", "title": "wotaku、syudou", "singleLineTitle": "从你喜欢的艺人听起", "subTitle": "相似艺人", "resourceExtInfo": {"artists": [{"id": 1, "name": "wotaku", "imgUrl": "http://p1.music.126.net/a1.jpg"}, {"id": 2, "name": "syudou", "imgUrl": "http://p1.music.126.net/a2.jpg"}]}},
                      {"resourceType": "fm", "resourceId": "2749390432", "title": "魔女(真)", "singleLineTitle": "多样频道无限畅听", "subTitle": "漫游"},
                      {"resourceType": "star", "resourceId": "7800125682", "title": "心动模式", "singleLineTitle": "红心歌曲和相似推荐", "subTitle": "心动模式"},
                      {"resourceType": "playList", "moduleType": "radar", "resourceId": "3136952023", "title": "今天从《暗闇》听起", "singleLineTitle": "反复聆听你爱的歌", "subTitle": "雷达歌单"},
                      {"resourceType": "similarSong", "moduleType": "song_fm", "resourceId": "[\"10\",\"11\"]", "title": "とめどなき白情、ARCADIA", "singleLineTitle": "从你喜欢的歌听起", "subTitle": "相似歌曲"},
                      {"resourceType": "ad_card", "moduleType": "home_ad", "resourceId": "888", "title": "活动推广", "subTitle": "推广"},
                      {"resourceType": "podcast", "resourceId": "999", "title": "每日播客", "subTitle": "每日播客", "moduleType": "daily_podcast"}
                    ]
                  }
                }
              },
              {
                "positionCode": "PAGE_RECOMMEND_BANNER_1",
                "nativeData": {"banners": [{"typeTitle": "活动", "showAdTag": true}]}
              },
              {
                "positionCode": "PAGE_RECOMMEND_PRIVATE_RCMD_SONG",
                "dslData": {
                  "home_common_rcmd_songs_module_in_test_a72pm4gprt": {
                    "header": {"title": "猜你喜欢的日文好歌"},
                    "content": {
                      "items": [
                        {"items": [
                          {"resourceType": "song", "resourceId": "2129586762", "title": "零和Zero-Sum", "artistName": "平行四界", "coverUrl": "http://p1.music.126.net/a.jpg?imageView=1&thumbnail=150y150"},
                          {"resourceType": "song", "resourceId": "2040000970", "title": "かたちなきもの", "artistName": "ヰ世界情緒", "coverUrl": "http://p1.music.126.net/b.jpg"}
                        ]}
                      ]
                    }
                  }
                }
              },
              {
                "positionCode": "PAGE_RECOMMEND_SHORTCUT",
                "dslData": {"data": {"title": "最近常听", "resources": [{"resourceType": "list", "resourceId": "405569177", "title": "肖邦"}]}}
              },
              {
                "positionCode": "PAGE_RECOMMEND_RADAR",
                "dslData": {
                  "home_radar_playlist_module_0ptbr73ni1": {
                    "blockResource": {
                      "title": "你的雷达歌单",
                      "resources": [
                        {"resourceType": "playList", "resourceId": "3136952023", "title": "今天从《暗闇》听起", "resourceExtInfo": {"coverText": ["私人", "雷达"]}}
                      ]
                    }
                  }
                }
              },
              {
                "positionCode": "PAGE_RECOMMEND_RANK",
                "dslData": {
                  "rcmd_rank_module_l0hao53bru": {
                    "title": "排行榜",
                    "resources": [
                      {"resourceType": "toplist", "resourceId": "71385702", "title": "ACG榜", "subTitle": "无中生有"}
                    ]
                  }
                }
              },
              {
                "positionCode": "PAGE_RECOMMEND_ARTIST_TREND",
                "dslData": {
                  "home_artist_new_trends_title_8lb5pwsdoe": {"blockTitle": "你关注的艺人新动向"},
                  "artist_new_trends_list_v2_zywcdj9tlh": {
                    "items": [
                      {"resourceType": "album", "resourceId": "413614581", "title": "r e v e l a t 1 0 n s", "subTitle": "STARSET", "tagText": "新专辑"},
                      {"resourceType": "song", "resourceId": "3465168506", "title": "ジェスチャ", "subTitle": "DECO*27", "tagText": "新单曲"}
                    ]
                  }
                }
              },
              {
                "positionCode": "PAGE_RECOMMEND_PODCAST_RADIO_PROGRAM",
                "dslData": {"title": "根据你听过的热门节目推荐", "items": []}
              }
            ]
          }
        }
        """#

        let parsed = try NeteaseRecommendPageParser.parsePage(from: Data(json.utf8))
        XCTAssertEqual(parsed.heroCards.map(\.kind), [.dailySongs, .similarArtist, .privateRoaming, .heartMode, .playlist, .similarSong])
        XCTAssertEqual(parsed.heroCards[1].artists?.map(\.name), ["wotaku", "syudou"])
        XCTAssertEqual(parsed.heroCards[1].artists?.first?.artworkURL?.absoluteString, "https://p1.music.126.net/a1.jpg")
        XCTAssertEqual(parsed.blocks.map(\.title), ["猜你喜欢的日文好歌", "你的雷达歌单", "排行榜", "你关注的艺人新动向"])
        XCTAssertEqual(parsed.blocks.map(\.shelfKind), [.songs, .covers, .covers, .covers])
        XCTAssertEqual(parsed.blocks[0].resources.first?.song?.artworkURL?.absoluteString, "https://p1.music.126.net/a.jpg")
        XCTAssertEqual(parsed.blocks[1].resources.first?.title, "私人雷达")
        XCTAssertEqual(parsed.blocks[2].resources.first?.resourceType, "list")
        XCTAssertEqual(parsed.blocks[3].resources.map(\.title), ["r e v e l a t 1 0 n s", "ジェスチャ"])
        XCTAssertEqual(parsed.blocks[3].resources.first?.uiElement?.subTitle?.title, "STARSET")

        let sections = HomeMusicIntegration.feedSections(
            NeteaseHomeFeed(blocks: parsed.blocks, hasMore: false, cursor: nil, heroCards: parsed.heroCards),
            ownerID: "7",
            artwork: { _ in .playlist }
        )
        XCTAssertEqual(sections.map(\.title), ["猜你喜欢的日文好歌", "你的雷达歌单", "排行榜", "你关注的艺人新动向"])
        XCTAssertEqual(sections[0].kind, .songs)
        XCTAssertEqual(sections[3].items.count, 2)
    }

    func testHomeRecommendFeedKeepsPageOneOnTransientPageTwoErrorAndThrowsOnAuthRequired() async throws {
        let pageOne = #"{"code":200,"data":{"blocks":[{"positionCode":"PAGE_RECOMMEND_DAILY_RECOMMEND","dslData":{"blockResource":{"title":"每日推荐","resources":[{"resourceType":"dailySongs","resourceId":"1","title":"每日推荐","subTitle":"每日推荐"}]}}},{"positionCode":"PAGE_RECOMMEND_SPECIAL_CLOUD_VILLAGE_PLAYLIST","dslData":{"blockResource":{"title":"推荐歌单","resources":[{"resourceType":"playList","resourceId":"101","title":"精选歌单"}]}}}],"hasMore":true,"cursor":"page2"}}"#
        let credential = try NeteaseCredential(musicU: "fixture-token")

        let transientSession = NeteaseReplySequenceProtocol.session([
            pageOne,
            #"{"code":500}"#
        ])
        defer { transientSession.invalidateAndCancel() }
        let transientClient = NeteaseMusicClient(
            transport: NeteaseAccountClient(session: transientSession, deviceID: "FIXEDDEVICE12345678901234567890123456")
        )
        let feed = try await transientClient.homeRecommendFeed(credential: credential)
        XCTAssertEqual(feed.heroCards?.count, 1)
        XCTAssertEqual(feed.blocks.map(\.title), ["推荐歌单"])
        XCTAssertEqual(NeteaseReplySequenceProtocol.state.withLock(\.paths).count, 2)

        let authSession = NeteaseReplySequenceProtocol.session([
            pageOne,
            #"{"code":301}"#
        ])
        defer { authSession.invalidateAndCancel() }
        let authClient = NeteaseMusicClient(
            transport: NeteaseAccountClient(session: authSession, deviceID: "FIXEDDEVICE12345678901234567890123456")
        )
        do {
            _ = try await authClient.homeRecommendFeed(credential: credential)
            XCTFail("Expected authenticationRequired when page 2 returns 301")
        } catch let error as NeteaseAccountError {
            XCTAssertEqual(error, .authenticationRequired)
        }
    }

    func testHeartModeCanRequestRecommendationsFromHeroPlaylistBeforeLikedPlaylistLoads() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let session = NeteaseSavedSession(
            profile: NeteaseProfile(userID: 7, nickname: "Listener", avatarURL: nil),
            credential: try NeteaseCredential(musicU: "fixture-session")
        )
        let store = NeteaseHomeStore(directory: directory, artworkSession: self.offlineArtworkSession())
        await store.activate(session, refresh: false)
        XCTAssertFalse(store.canRequestHeartRecommendations)

        let heartCard = NeteaseHomeFeed.HeroCard(
            id: "heart-hero",
            kind: .heartMode,
            eyebrow: "心动模式",
            title: "心动模式",
            subtitle: "",
            resourceID: "987654",
            artworkURL: nil
        )
        store.feed = NeteaseHomeFeed(blocks: [], hasMore: false, cursor: nil, heroCards: [heartCard])
        XCTAssertEqual(store.heroHeartPlaylistID, 987654)
        XCTAssertTrue(store.canRequestHeartRecommendations)
    }

    func testFeedPlaybackNormalizesBrandTextInQueueTitle() throws {
        let songA = makeSong(701, title: "星海", artist: "Artist A")
        let songB = makeSong(702, title: "微风", artist: "Artist B")
        let block = makeBlock(
            code: "HOMEPAGE_BLOCK_STYLE_RCMD",
            title: "网易云音乐私人定制",
            creatives: [
                .init(creativeId: "g1", creativeType: nil, uiElement: nil, resources: [.init(song: songA), .init(song: songB)])
            ]
        )
        let feed = NeteaseHomeFeed(blocks: [block], hasMore: false, cursor: nil)
        let sections = HomeMusicIntegration.feedSections(feed, ownerID: "7", artwork: { _ in .playlist })
        let section = try XCTUnwrap(sections.first)
        let playback = try XCTUnwrap(HomeMusicIntegration.feedPlayback(feed, section: section.id, item: "song/701"))
        XCTAssertEqual(playback.title, NeteaseBrandText.display("网易云音乐私人定制"))
        XCTAssertEqual(playback.title, "NeoMusic 私人定制")
        XCTAssertFalse(playback.title.contains("云音乐"))
    }
}
