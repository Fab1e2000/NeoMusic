import Foundation
import FrontAMCore
import SwiftUI
import XCTest
@testable import NeoMusic

extension NeteaseHomeDynamicFeedTests {
    func testForegroundRestoresExpiredDailyCoverOnlyOnce() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = NeteaseReplySequenceProtocol.session([
            #"{"code":200,"data":{"dailySongs":[{"id":42,"name":"Today","al":{"id":3,"picUrl":"https://example.org/today.jpg"}}]}}"#
        ])
        defer { session.invalidateAndCancel() }
        let client = NeteaseMusicClient(transport: NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456"))
        let home = NeteaseHomeStore(client: client, directory: root, artworkSession: offlineArtworkSession())
        let saved = NeteaseSavedSession(profile: .init(userID: 9, nickname: "Test", avatarURL: nil),
                                        credential: try NeteaseCredential(musicU: "fixture-session"))
        await home.activate(saved, refresh: false)
        home.daily = .init(date: NeteaseHomeStore.day(Date().addingTimeInterval(-86400)), songs: [makeSong(1, title: "Yesterday")])
        XCTAssertNil(home.quickActionArtwork(.dailySongs))
        for _ in 0..<2 {
            await home.activate(saved, refresh: false)
            await home.refreshMissingDailyOnForeground()
        }
        XCTAssertEqual(home.quickActionArtwork(.dailySongs)?.lastPathComponent, "today.jpg")
        XCTAssertEqual(NeteaseReplySequenceProtocol.state.withLock(\.paths).count, 1)
    }

    func testDailyQuickActionSharesForegroundRefresh() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [NeteaseAccountURLProtocol.self]
        let session = URLSession(configuration: config)
        defer {
            session.invalidateAndCancel()
            NeteaseAccountURLProtocol.state.withLock { $0 = .init() }
        }
        let client = NeteaseMusicClient(transport: NeteaseAccountClient(session: session, deviceID: "daily-test"))
        let home = NeteaseHomeStore(client: client, directory: root, artworkSession: offlineArtworkSession())
        let saved = NeteaseSavedSession(profile: .init(userID: 9, nickname: "Test", avatarURL: nil),
                                        credential: try NeteaseCredential(musicU: "fixture-session"))
        await home.activate(saved, refresh: false)
        let started = expectation(description: "Foreground request started")
        let body = Data(#"{"code":200,"data":{"dailySongs":[{"id":42,"name":"Today"}]}}"#.utf8)
        NeteaseAccountURLProtocol.state.withLock { $0 = .init(body: body, wait: true, started: started) }
        let foreground = Task { await home.refreshMissingDailyOnForeground() }
        await fulfillment(of: [started], timeout: 3)
        NeteaseAccountURLProtocol.state.withLock { $0.wait = false; $0.started = nil }
        let opened = expectation(description: "Daily action started")
        home.onChange = { [weak home] in
            guard home?.quickActionStates[.dailySongs] == .loading else { return }
            home?.onChange = nil
            opened.fulfill()
        }
        let action = Task { try await home.performQuickAction(.dailySongs) }
        await fulfillment(of: [opened], timeout: 3)
        NeteaseAccountURLProtocol.finishPending()
        await foreground.value
        guard case .daily(let snapshot) = try await action.value else { return XCTFail("Expected daily songs") }
        XCTAssertEqual(snapshot.songs.map(\.id), [42])
        XCTAssertEqual(snapshot.id, home.currentDailySnapshotID)
        XCTAssertEqual(NeteaseAccountURLProtocol.state.withLock { $0.sentCookies.count }, 1)
    }

    private func dailyRibbonFixture() async throws -> (NeteaseHomeStore, HomeMusicIntegration) {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [NeteaseAccountURLProtocol.self]
        let session = URLSession(configuration: config)
        addTeardownBlock {
            session.invalidateAndCancel()
            NeteaseAccountURLProtocol.state.withLock { $0 = .init() }
        }
        let home = NeteaseHomeStore(directory: root, artworkSession: session)
        let profile = NeteaseProfile(userID: 9, nickname: "Test", avatarURL: nil)
        let saved = NeteaseSavedSession(profile: profile, credential: try NeteaseCredential(musicU: "fixture-session"))
        let account = NeteaseAccount(readSession: { saved }, saveSession: { _ in }, deleteSession: {},
                                     validateCredential: { _ in profile }, cachedAvatar: { _ in nil },
                                     loadAvatar: { _ in Data() }, clearAvatarCache: {}, home: home)
        await account.restoreCachedContent()
        await account.restoreHomeCachedContent()
        let integration = HomeMusicIntegration(account: account, container: AppContainer())
        integration.connect()

        let cover = try XCTUnwrap(URL(string: "https://example.org/\(UUID()).png"))
        let image = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).pngData { context in
            UIColor.systemRed.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
        NeteaseAccountURLProtocol.state.withLock { $0 = .init(body: image, error: URLError(.timedOut)) }
        home.artworkLoader.onFailure = { url in
            XCTAssertEqual(url, cover)
            NeteaseAccountURLProtocol.state.withLock { $0.error = nil }
        }
        let song = NeteaseMusicSong(id: 42, title: "Test", artist: "Artist", album: "Album", artworkURL: cover, duration: 60)
        home.daily = NeteaseDailySnapshot(date: NeteaseHomeStore.day(), songs: [song])
        return (home, integration)
    }

    func testDailyRibbonRecoversAfterCoverFailureWithoutOpeningDetail() async throws {
        let (_, integration) = try await dailyRibbonFixture()
        integration.publishQuickActions()
        XCTAssertEqual(integration.ribbonPaletteState.daily, .graphiteSilver)
        await integration.ribbonPaletteTasks[.dailySongs]?.task.value
        XCTAssertEqual(NeteaseAccountURLProtocol.state.withLock { $0.sentCookies.count }, 2)
        XCTAssertNotEqual(integration.ribbonPaletteState.daily, .graphiteSilver)
        guard case .quickAction(let card) = integration.heroDeckModel.items.first else {
            return XCTFail("Missing daily recommendation")
        }
        XCTAssertEqual(card.action, .dailySongs)
        XCTAssertEqual(card.ribbonPalette, integration.ribbonPaletteState.daily)
    }

    func testDailyRibbonDoesNotRetryRemovedCover() async throws {
        let (home, integration) = try await dailyRibbonFixture()
        home.artworkLoader.onFailure = { [weak home, weak integration] _ in
            home?.daily = nil
            integration?.publishQuickActions()
        }
        integration.publishQuickActions()
        await integration.ribbonPaletteTasks[.dailySongs]?.task.value
        XCTAssertNil(home.daily)
        XCTAssertEqual(NeteaseAccountURLProtocol.state.withLock { $0.sentCookies.count }, 1)
        XCTAssertNil(integration.ribbonPaletteTasks[.dailySongs])
        XCTAssertEqual(integration.ribbonPaletteState.daily, .graphiteSilver)
    }

    func testSimilarArtistCardPalettePreservesHueCapsBrightYellowAndHandlesNeutral() throws {
        func makeSolidImage(r: CGFloat, g: CGFloat, b: CGFloat) throws -> CGImage {
            let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
            let ctx = try XCTUnwrap(CGContext(
                data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [r, g, b, 1])!)
            ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
            return try XCTUnwrap(ctx.makeImage())
        }

        let vividRed = SimilarArtistCardPalette.extract(from: try makeSolidImage(r: 0.92, g: 0.10, b: 0.12))
        XCTAssertGreaterThan(vividRed.bottomRed, vividRed.topRed)
        XCTAssertGreaterThan(vividRed.bottomRed, 0.80)
        XCTAssertLessThan(vividRed.topRed, 0.55)

        let brightYellow = SimilarArtistCardPalette.extract(from: try makeSolidImage(r: 0.99, g: 0.95, b: 0.10))
        let yellowBottom = AlbumArtworkBackdrop(red: brightYellow.bottomRed, green: brightYellow.bottomGreen, blue: brightYellow.bottomBlue)
        XCTAssertEqual(yellowBottom.colorScheme, .dark)

        let neutralGray = SimilarArtistCardPalette.extract(from: try makeSolidImage(r: 0.22, g: 0.22, b: 0.23))
        XCTAssertEqual(neutralGray, SimilarArtistCardPalette.neutralGraphite)
    }

    func testRadarWaveRingsExpandOutwardAndFadeBeforeCardEdge() {
        let width: Double = 248
        let t0 = RadarHeroWaveGeometry.rings(elapsed: 0.4, width: width, reduceMotion: false)
        let t1 = RadarHeroWaveGeometry.rings(elapsed: 1.0, width: width, reduceMotion: false)
        XCTAssertEqual(t0.count, 4)
        XCTAssertEqual(t1.count, 4)
        XCTAssertGreaterThan(t1[0].radius, t0[0].radius)
        XCTAssertGreaterThan(t1[1].radius, t0[1].radius)
        XCTAssertEqual(RadarHeroWaveGeometry.opacity(radiusFraction: 0.46), 0, accuracy: 0.001)
        XCTAssertEqual(RadarHeroWaveGeometry.opacity(radiusFraction: 0.24), 1.0, accuracy: 0.001)
        let staticRings = RadarHeroWaveGeometry.rings(elapsed: 5.0, width: width, reduceMotion: true)
        XCTAssertEqual(staticRings.count, 3)
        XCTAssertTrue(staticRings.allSatisfy { $0.opacity > 0.95 })
    }

    func testRadarHeroThemeDefaultsToPrivateRadarBeforeDetailLoads() {
        let initial = RadarPlaylistTheme.heroTheme(
            playlistID: 3136952023,
            cardTitle: "今天从《大石碎胸口》听起",
            cardEyebrow: "雷达歌单",
            detailTitle: nil,
            detailCreator: nil,
            category: nil
        )
        XCTAssertEqual(initial, .privateRadar)

        let rotated = RadarPlaylistTheme.heroTheme(
            playlistID: 999999,
            cardTitle: "时光雷达",
            cardEyebrow: "雷达歌单",
            detailTitle: "时光雷达 | 找回当年的感动",
            detailCreator: "云音乐私人雷达",
            category: .radarPlaylists
        )
        XCTAssertEqual(rotated, .timeRadar)
    }

    func testRadarArtistSubtitleExtractsUpToSevenUniqueArtistsForThreeLineCaption() {
        func makeSong(_ id: Int64, artists: [String]) -> NeteaseMusicSong {
            NeteaseMusicSong(
                id: id,
                title: "Song \(id)",
                artist: artists.joined(separator: " / "),
                album: "Album",
                artworkURL: nil,
                duration: 200,
                artists: artists.enumerated().map { NeteaseArtistReference(id: Int64($0.offset + 1), name: $0.element) }
            )
        }
        let songs = [
            makeSong(1, artists: ["ELECTROCUTICA", "Haruno"]),
            makeSong(2, artists: ["Haruno", "ASU"]),
            makeSong(3, artists: ["Maigo Hanyuu"]),
            makeSong(4, artists: ["Michael Azusa"]),
            makeSong(5, artists: ["Milkoi"]),
            makeSong(6, artists: ["wotaku"]),
            makeSong(7, artists: ["syudou"]),
            makeSong(8, artists: ["DECO*27"])
        ]
        XCTAssertEqual(
            NeteaseHomeStore.radarArtistSubtitle(from: songs),
            "ELECTROCUTICA、Haruno、ASU、Maigo Hanyuu、Michael Azusa、Milkoi、wotaku"
        )
        XCTAssertEqual(NeteaseHomeStore.radarArtistSubtitle(from: []), "")
    }

    func testMemoryPlaylistTitleAndDescriptorFormatting() {
        XCTAssertEqual(
            NeteasePlaylistTitle.display("2026年 | 八月歌单", creator: "云村听歌足迹", category: .scenePlaylists),
            "八月歌单"
        )
        XCTAssertEqual(
            NeteasePlaylistTitle.display("2026年|七月歌单", creator: "云村听歌足迹", category: nil),
            "七月歌单"
        )
        XCTAssertEqual(
            NeteasePlaylistTitle.display("2026年｜六月歌单", creator: "云村听歌足迹", category: .scenePlaylists),
            "六月歌单"
        )
        XCTAssertEqual(
            NeteasePlaylistTitle.display("2024年度报告歌单", creator: "云村听歌足迹", category: .scenePlaylists),
            "2024年度报告歌单"
        )
        // Normal official scene playlist behavior stays intact.
        XCTAssertEqual(
            NeteasePlaylistTitle.display("私人雷达 | 根据你的红心歌曲每日更新", creator: "云音乐私人雷达", category: .radarPlaylists),
            "私人雷达"
        )
    }

    func testArtistPlaylistTitleStripsListeningDotPrefix() {
        XCTAssertEqual(
            NeteasePlaylistTitle.display("听·ヰ世界情緒热门精选", creator: "", category: .scenePlaylists),
            "ヰ世界情緒热门精选"
        )
        XCTAssertEqual(
            NeteasePlaylistTitle.display("听・初音ミク的百变曲风", creator: "云音乐官方歌单", category: nil),
            "初音ミク的百变曲风"
        )
        XCTAssertEqual(
            NeteasePlaylistTitle.display("听 · 周杰伦 | 华语流行代表作", creator: "网易云音乐", category: nil),
            "周杰伦"
        )
        XCTAssertEqual(
            NeteasePlaylistTitle.display("华语流行代表作 | 听·陈奕迅", creator: "网易云音乐", category: nil),
            "陈奕迅"
        )
        // Normal titles starting with "听" (without a middle dot) stay untouched.
        XCTAssertEqual(
            NeteasePlaylistTitle.display("听海的声音", creator: "云音乐官方歌单", category: .scenePlaylists),
            "听海的声音"
        )
        // Editorial "云音乐" branding is replaced cleanly with NeoMusic + proper spacing.
        XCTAssertEqual(NeteaseBrandText.display("云音乐艺人精选"), "NeoMusic 艺人精选")
        XCTAssertEqual(NeteaseBrandText.display("云音乐官方歌单"), "NeoMusic 官方歌单")
        XCTAssertEqual(NeteaseBrandText.display("云音乐VIP"), "NeoMusic VIP")
        XCTAssertEqual(
            NeteasePlaylistTitle.display("云音乐热歌榜", creator: "云音乐官方歌单", category: .charts),
            "NeoMusic 热歌榜"
        )
        XCTAssertEqual(NeteaseBrandText.display("网易云音乐"), "NeoMusic")
        XCTAssertEqual(NeteaseBrandText.display("网易云音乐热歌榜"), "NeoMusic 热歌榜")

        let monthly = NeteaseMemoryPlaylist.parseDescriptor(
            rawTitle: "2026年 | 八月歌单",
            creator: "云村听歌足迹",
            description: "8月听歌5时12分，基于你的月度听歌数据生成专属歌单",
            artistsFallback: ["nerdneko", "ヰ世界情緒", "V.A."]
        )
        XCTAssertEqual(monthly?.title, "八月歌单")
        XCTAssertEqual(monthly?.year, 2026)
        XCTAssertEqual(monthly?.month, 8)
        XCTAssertEqual(monthly?.primaryBadge, "08")
        XCTAssertEqual(monthly?.monthAbbreviation, "Aug")
        XCTAssertEqual(monthly?.byline, "2026年 · 云村听歌足迹")
        XCTAssertEqual(monthly?.updateCaption, "8月听歌5时12分")
        XCTAssertEqual(monthly?.artistsText, "nerdneko、ヰ世界情緒、V.A.")

        let monthlyWithServerFrequency = NeteaseMemoryPlaylist.parseDescriptor(
            rawTitle: "2026年 | 八月歌单",
            creator: "云村听歌足迹",
            description: "8月听歌5时12分，基于你的月度听歌数据生成专属歌单",
            updateFrequency: "每月3号更新"
        )
        XCTAssertEqual(monthlyWithServerFrequency?.updateCaption, "8月听歌5时12分 · 每月3号更新")

        let historicalMonthlyFallback = NeteaseMemoryPlaylist.parseDescriptor(
            rawTitle: "2025年 | 八月歌单",
            creator: "云村听歌足迹"
        )
        XCTAssertEqual(historicalMonthlyFallback?.updateCaption, "2025年8月听歌足迹")

        let annual = NeteaseMemoryPlaylist.parseDescriptor(
            rawTitle: "2024年度报告歌单",
            creator: "云村听歌足迹",
            artistsFallback: ["ヰ世界情緒", "ユリイ・カノン", "Wonder-K"]
        )
        XCTAssertEqual(annual?.title, "2024年度报告歌单")
        XCTAssertEqual(annual?.isAnnual, true)
        XCTAssertEqual(annual?.primaryBadge, "2024")
        XCTAssertEqual(annual?.byline, "云村听歌足迹")
        XCTAssertEqual(annual?.updateCaption, "2024年度听歌足迹")
    }

    @MainActor
    func testRadarDerivativeBylineCadenceContrastAndStyleDailyCreditsPrefix() {
        XCTAssertEqual(RadarPlaylistArtworkStore.updateCaption(for: .weeklyPicks, frequency: " 每周五更新 "), "每周五更新")
        XCTAssertEqual(RadarPlaylistArtworkStore.updateCaption(for: .privateRadar, frequency: "  "), "每日更新")
        XCTAssertEqual(HeroArtistCreditsFormatter.fit(["超长歌手名称", "另一位"], prefix: "摇滚 · ", maxWidth: 10, maxLines: 1), "")
        XCTAssertTrue(RadarPlaylistTheme.weeklyPicks.isDerivativePlaylist)
        XCTAssertTrue(RadarPlaylistTheme.youthEcho.isDerivativePlaylist)
        XCTAssertFalse(RadarPlaylistTheme.privateRadar.isDerivativePlaylist)

        let weeklyStyle = RadarPlaylistArtworkStore.detailStyle(
            for: .weeklyPicks,
            nickname: "小明",
            creator: "云音乐官方歌单",
            updateFrequency: nil
        )
        XCTAssertEqual(weeklyStyle.byline, "NeoMusic 官方歌单")
        XCTAssertEqual(weeklyStyle.updateCaption, "每周更新")

        let derivativeFallback = RadarPlaylistArtworkStore.detailStyle(
            for: .youthEcho,
            nickname: "小明",
            creator: nil,
            updateFrequency: "每周五更新"
        )
        XCTAssertEqual(derivativeFallback.byline, "NeoMusic 个性歌单")
        XCTAssertEqual(derivativeFallback.updateCaption, "每周五更新")

        let radarStyle = RadarPlaylistArtworkStore.detailStyle(
            for: .privateRadar,
            nickname: "小明",
            creator: "云音乐私人雷达",
            updateFrequency: nil
        )
        XCTAssertEqual(radarStyle.byline, "小明 的私人雷达")
        XCTAssertEqual(radarStyle.updateCaption, "每日更新")

        for theme in RadarPlaylistTheme.allCases {
            XCTAssertEqual(theme.needsDarkTextScrim, theme.paperRGB.perceivedLuminance > 0.55)
        }
        XCTAssertTrue(RadarPlaylistTheme.nostalgiaRadar.needsDarkTextScrim)
        XCTAssertTrue(RadarPlaylistTheme.weeklyPicks.needsDarkTextScrim)
        XCTAssertFalse(RadarPlaylistTheme.vipRadar.needsDarkTextScrim)
        XCTAssertFalse(RadarPlaylistTheme.privateRadar.needsDarkTextScrim)

        let artists = ["米津玄师", "宇多田光", "椎名林檎", "藤井风", "坂本龙一", "久石让"]
        let font = UIFont.systemFont(ofSize: 13)
        let withoutPrefix = HeroArtistCreditsFormatter.fit(
            artists,
            prefix: "",
            maxWidth: 220,
            maxLines: 1,
            font: font,
            lineSpacing: 2
        )
        let withPrefix = HeroArtistCreditsFormatter.fit(
            artists,
            prefix: "电子摇滚流行 · ",
            maxWidth: 220,
            maxLines: 1,
            font: font,
            lineSpacing: 2
        )
        XCTAssertTrue(withPrefix.hasSuffix(HeroArtistCreditsFormatter.overflowSuffix))
        XCTAssertLessThan(withPrefix.count, withoutPrefix.count)
    }

    func testRecommendPageParsesMonthYearMemoryPlaylists() throws {
        let json: [String: Any] = [
            "code": 200,
            "data": [
                "blocks": [
                    [
                        "positionCode": "PAGE_RECOMMEND_MONTH_YEAR_PLAYLIST",
                        "dslData": [
                            "blockResource": [
                                "title": "回忆歌单",
                                "resources": [
                                    [
                                        "resourceType": "playList",
                                        "resourceId": "8001",
                                        "title": "你的足迹",
                                        "subTitle": "nerdneko、ヰ世界情緒、V.A.",
                                        "coverImg": "https://p1.music.126.net/memory-aug.jpg",
                                        "extInfo": [
                                            "year": 2026,
                                            "month": 8
                                        ]
                                    ],
                                    [
                                        "resourceType": "playList",
                                        "resourceId": "8002",
                                        "title": "你的足迹",
                                        "subTitle": "ヰ世界情緒、ユリイ・カノン、Wonder-K",
                                        "coverImg": "https://p1.music.126.net/memory-2024.jpg",
                                        "extInfo": [
                                            "yearText": "2024",
                                            "specialText": "2024年度报告歌单"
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
        let block = try XCTUnwrap(parsed.blocks.first(where: { $0.blockCode == NeteaseMemoryPlaylist.blockCode }))
        XCTAssertEqual(block.title, "回忆歌单")
        XCTAssertEqual(block.resources.count, 2)
        XCTAssertEqual(block.resources[0].title, "八月歌单")
        XCTAssertEqual(block.resources[0].memoryMeta?.year, 2026)
        XCTAssertEqual(block.resources[0].memoryMeta?.month, 8)
        XCTAssertEqual(block.resources[0].memoryMeta?.artistsText, "nerdneko、ヰ世界情緒、V.A.")
        XCTAssertEqual(block.resources[1].title, "2024年度报告歌单")
        XCTAssertEqual(block.resources[1].memoryMeta?.year, 2024)
        XCTAssertEqual(block.resources[1].memoryMeta?.isAnnual, true)
    }

    func testNonRadarSectionRetainsRadarPlaylistsEvenWhenPresentInRadarSection() throws {
        let json: [String: Any] = [
            "code": 200,
            "data": [
                "blocks": [
                    [
                        "positionCode": "PAGE_RECOMMEND_RADAR",
                        "dslData": [
                            "home_radar": [
                                "title": "你的雷达歌单",
                                "resources": [
                                    [
                                        "resourceType": "playList",
                                        "resourceId": "9002",
                                        "title": "今天从《暗闇》听起",
                                        "resourceExtInfo": ["coverText": ["私人", "雷达"]]
                                    ]
                                ]
                            ]
                        ]
                    ],
                    [
                        "positionCode": "PAGE_RECOMMEND_REAL_TIME_INTEREST_RCMD",
                        "dslData": [
                            "home_interest_rcmd": [
                                "title": "试试这些？你可能感兴趣的",
                                "content": [
                                    "items": [
                                        [
                                            "items": [
                                                [
                                                    "resourceType": "playList",
                                                    "resourceId": "9001",
                                                    "title": "怀旧精选"
                                                ],
                                                [
                                                    "resourceType": "playList",
                                                    "resourceId": "9002",
                                                    "title": "今天从《暗闇》听起",
                                                    "moduleType": "radar"
                                                ],
                                                [
                                                    "resourceType": "playList",
                                                    "resourceId": "9003",
                                                    "title": "反复聆听",
                                                    "resourceExtInfo": ["coverText": ["怀旧", "雷达"]]
                                                ],
                                                [
                                                    "resourceType": "playList",
                                                    "resourceId": "9004",
                                                    "title": "今天从《夜航星》听起"
                                                ],
                                                [
                                                    "resourceType": "playList",
                                                    "resourceId": "9005",
                                                    "title": "80年代怀旧老歌精选"
                                                ]
                                            ]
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
        let block = try XCTUnwrap(parsed.blocks.first(where: { $0.blockCode == "PAGE_RECOMMEND_REAL_TIME_INTEREST_RCMD" }))
        XCTAssertEqual(block.resources.compactMap(\.numericID), [9001, 9002, 9003, 9004, 9005])

        let sections = HomeMusicIntegration.feedSections(
            NeteaseHomeFeed(blocks: parsed.blocks, hasMore: false, cursor: nil),
            playlistCreator: { id in id == 9004 ? "云音乐私人雷达" : nil },
            artwork: { _ in .playlist }
        )
        let radarSection = try XCTUnwrap(sections.first(where: { $0.title == "你的雷达歌单" }))
        XCTAssertEqual(radarSection.items.map(\.title), ["私人雷达"])
        let interestSection = try XCTUnwrap(sections.first(where: { $0.title == "试试这些？你可能感兴趣的" }))
        XCTAssertEqual(
            interestSection.items.map(\.title),
            ["怀旧精选", "今天从《暗闇》听起", "反复聆听", "今天从《夜航星》听起", "80年代怀旧老歌精选"]
        )
        XCTAssertTrue(radarSection.items.allSatisfy { RadarPlaylistArtworkStore.isRadarArtwork($0.artwork) })
        XCTAssertTrue(interestSection.items.allSatisfy { !RadarPlaylistArtworkStore.isRadarArtwork($0.artwork) })
    }

    @MainActor
    func testNonRadarPlaylistKeepsOriginalArtworkInsteadOfSwitchingToRadarStyle() throws {
        // 1. 雷达栏目内仍完整支持核心雷达、衍生主题与兜底样式
        XCTAssertEqual(RadarPlaylistTheme.match(title: "私人雷达", creator: "云音乐私人雷达", category: .radarPlaylists), .privateRadar)
        XCTAssertEqual(RadarPlaylistTheme.match(title: "青春回声", creator: "云音乐官方歌单", category: .radarPlaylists), .youthEcho)
        XCTAssertEqual(RadarPlaylistTheme.match(title: "每周精选", creator: "云音乐官方歌单", category: .radarPlaylists), .weeklyPicks)
        XCTAssertEqual(RadarPlaylistTheme.match(title: "今天从《暗闇》听起", creator: "云音乐私人雷达", category: .radarPlaylists), .genericRadar)

        // 2. 非雷达栏目/无栏目来源：仅标题明确带“雷达”的官方雷达才匹配；普通官方歌单与无“雷达”字样的衍生标题一律不套自绘
        XCTAssertEqual(RadarPlaylistTheme.match(title: "私人雷达 | 根据你的红心歌曲每日更新", creator: "云音乐私人雷达", category: nil), .privateRadar)
        XCTAssertEqual(RadarPlaylistTheme.match(title: "时光雷达", creator: "云音乐私人雷达", category: .scenePlaylists), .timeRadar)
        XCTAssertEqual(RadarPlaylistTheme.match(title: "华语私人雷达", creator: "云音乐私人雷达", category: nil), .mandopopRadar)
        XCTAssertNil(RadarPlaylistTheme.match(title: "80年代怀旧老歌精选", creator: "云音乐官方歌单", category: .recommendedPlaylists))
        XCTAssertNil(RadarPlaylistTheme.match(title: "怀旧精选", creator: "云音乐官方歌单", category: nil))
        XCTAssertNil(RadarPlaylistTheme.match(title: "重温经典影视原声", creator: "云音乐官方歌单", category: .scenePlaylists))
        XCTAssertNil(RadarPlaylistTheme.match(title: "青春回声", creator: "云音乐官方歌单", category: .recommendedPlaylists))
        XCTAssertNil(RadarPlaylistTheme.match(title: "本周为你精选", creator: "云音乐VIP", category: nil))
        XCTAssertNil(RadarPlaylistTheme.match(title: "今天从《夜航星》听起", creator: "云音乐私人雷达", category: .recommendedPlaylists))

        // 3. isRadarArtwork 准确区分自绘封面与普通歌曲封面
        let radarArtwork = RadarPlaylistArtworkStore.cardArtwork(for: .privateRadar)
        let songCoverURL = try XCTUnwrap(URL(string: "https://p1.music.126.net/song-cover.jpg"))
        let songDeferredArtwork = Artwork.deferred(id: "home:test:\(songCoverURL.absoluteString)", placeholder: .playlist)
        let songFileArtwork = Artwork.file(URL(fileURLWithPath: "/tmp/song-cover.jpg"))
        XCTAssertTrue(RadarPlaylistArtworkStore.isRadarArtwork(radarArtwork))
        XCTAssertFalse(RadarPlaylistArtworkStore.isRadarArtwork(songDeferredArtwork))
        XCTAssertFalse(RadarPlaylistArtworkStore.isRadarArtwork(songFileArtwork))
        XCTAssertFalse(RadarPlaylistArtworkStore.isRadarArtwork(.playlist))

        // 3b. 资料库转场把已缓存的正方形雷达封面替换为内存图片后，仍可通过原始封面文件识别为雷达歌单；普通封面依然保留原样
        let radarFileURL = RadarPlaylistArtworkStore.targetCardFileURL(for: .treasureRadar)
        let radarInMemoryPreview = LibraryNavigationPreview(
            route: .playlist("account:1:playlist:9001"),
            ownerID: "1",
            title: "宝藏雷达",
            subtitle: "NeoMusic 私人雷达",
            artwork: .image(Image(systemName: "diamond")),
            originalArtwork: .file(radarFileURL)
        )
        XCTAssertTrue(RadarPlaylistArtworkStore.isRadarArtwork(radarInMemoryPreview))

        let nonRadarInMemoryPreview = LibraryNavigationPreview(
            route: .playlist("account:1:playlist:9002"),
            ownerID: "1",
            title: "宝藏雷达",
            subtitle: "普通创建者",
            artwork: .image(Image(systemName: "photo")),
            originalArtwork: songFileArtwork
        )
        XCTAssertFalse(RadarPlaylistArtworkStore.isRadarArtwork(nonRadarInMemoryPreview))

        // 4. 非雷达栏目即使已有详情缓存且详情原名为雷达，首页卡片也不改为自绘封面
        let cachedDetail = NeteasePlaylistDetail(
            playlist: NeteaseMusicPlaylist(
                id: 9002,
                title: "私人雷达 | 今天从《暗闇》听起",
                creator: "云音乐私人雷达",
                creatorID: 1,
                artworkURL: songCoverURL,
                trackCount: 1,
                isFavorites: false
            ),
            songs: [],
            addedTimes: [:],
            trackIDs: [101],
            loadedTrackCount: 1
        )
        let nonRadarBlock = NeteaseHomeFeed.Block(
            blockCode: "PAGE_RECOMMEND_SPECIAL_CLOUD_VILLAGE_PLAYLIST",
            uiElement: .init(mainTitle: nil, subTitle: .init(title: "推荐歌单"), image: nil),
            creatives: [
                .init(
                    creativeId: "c1",
                    creativeType: nil,
                    uiElement: nil,
                    resources: [
                        .init(
                            resourceType: "list",
                            resourceID: "9002",
                            title: "今天从《暗闇》听起",
                            subtitle: nil,
                            image: songCoverURL.absoluteString
                        )
                    ]
                )
            ]
        )
        let sections = HomeMusicIntegration.feedSections(
            NeteaseHomeFeed(blocks: [nonRadarBlock], hasMore: false, cursor: nil),
            playlistCreator: { _ in "云音乐私人雷达" },
            playlistDetail: { _ in cachedDetail },
            artwork: { _ in songDeferredArtwork },
            playlistArtwork: { _, _ in songDeferredArtwork }
        )
        let card = try XCTUnwrap(sections.first?.items.first)
        XCTAssertFalse(RadarPlaylistArtworkStore.isRadarArtwork(card.artwork))

        // 5. 从非雷达歌曲封面入口进入详情页（例如“日语经典”），加载到详情后既不改自绘样式，也不被网易云官方封面覆盖；从雷达入口进入则切换回自绘样式
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("neomusic-nonradar-cover-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let homeStore = NeteaseHomeStore(directory: directory, artworkSession: self.offlineArtworkSession())
        let account = NeteaseAccount(
            readSession: { nil },
            saveSession: { _ in },
            deleteSession: {},
            validateCredential: { _ in throw NeteaseAccountError.invalidResponse },
            cachedAvatar: { _ in nil },
            loadAvatar: { _ in Data() },
            clearAvatarCache: {},
            home: homeStore
        )
        let app = AppContainer()
        let integration = HomeMusicIntegration(account: account, container: app)
        let routeID = "home:playlist:9002"
        let officialBannerURL = try XCTUnwrap(URL(string: "https://p1.music.126.net/netease-official-banner.jpg"))
        let japaneseClassicDetail = NeteasePlaylistDetail(
            playlist: NeteaseMusicPlaylist(
                id: 9002,
                title: "日语经典",
                creator: "云音乐官方歌单",
                creatorID: 1,
                artworkURL: officialBannerURL,
                trackCount: 1,
                isFavorites: false
            ),
            songs: [],
            addedTimes: [:],
            trackIDs: [101],
            loadedTrackCount: 1
        )
        let homeCardDeferred = integration.artwork(songCoverURL)

        // 首页缓存解析也优先保留首页卡片原封面，不被详情里的官方封面覆盖
        homeStore.setDetail(japaneseClassicDetail, id: 9002)
        XCTAssertEqual(homeStore.resolvedPlaylistArtworkURL(id: 9002, fallback: songCoverURL), songCoverURL)
        XCTAssertEqual(homeStore.resolvedPlaylistArtworkURL(id: 9002, fallback: nil), officialBannerURL)

        integration.prepareNavigation(LibraryNavigationPreview(
            route: .playlist(routeID),
            ownerID: nil,
            title: "日语经典",
            subtitle: nil,
            artwork: homeCardDeferred
        ))
        integration.applyDetail(japaneseClassicDetail, id: routeID, clearError: true)
        let japaneseClassicItem = try XCTUnwrap(integration.detailLibrary.playlist(routeID))
        XCTAssertFalse(RadarPlaylistArtworkStore.isRadarArtwork(japaneseClassicItem.artwork))
        XCTAssertEqual(japaneseClassicItem.artwork, homeCardDeferred)

        // 即使详情原名是雷达，从非雷达歌曲封面入口进入也保持原封面
        integration.applyDetail(cachedDetail, id: routeID, clearError: true)
        let nonRadarItem = try XCTUnwrap(integration.detailLibrary.playlist(routeID))
        XCTAssertFalse(RadarPlaylistArtworkStore.isRadarArtwork(nonRadarItem.artwork))
        XCTAssertEqual(nonRadarItem.artwork, homeCardDeferred)

        integration.prepareNavigation(LibraryNavigationPreview(
            route: .playlist(routeID),
            ownerID: nil,
            title: "私人雷达",
            subtitle: "NeoMusic 私人雷达",
            artwork: radarArtwork
        ))
        integration.applyDetail(cachedDetail, id: routeID, clearError: true)
        let radarItem = try XCTUnwrap(integration.detailLibrary.playlist(routeID))
        XCTAssertTrue(RadarPlaylistArtworkStore.isRadarArtwork(radarItem.artwork))
    }

    func testAnnualMemoryPlaylistIgnoresEnglishMonthWordsInSubtitleDescriptionAndAction() throws {
        let json: [String: Any] = [
            "code": 200,
            "data": [
                "blocks": [
                    [
                        "positionCode": NeteaseMemoryPlaylist.blockCode,
                        "dslData": [
                            "blockResource": [
                                "title": "回忆歌单",
                                "resources": [
                                    [
                                        "resourceType": "playList",
                                        "resourceId": "555001",
                                        "title": "2024年度报告歌单",
                                        "subTitle": "April、August、Jun",
                                        "action": "orpheus://playlist/555001?tag=oct"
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
        let resource = try XCTUnwrap(parsed.blocks.first?.resources.first)
        let meta = try XCTUnwrap(resource.memoryMeta)
        XCTAssertTrue(meta.isAnnual)
        XCTAssertEqual(meta.year, 2024)
        XCTAssertNil(meta.month)

        let descriptor = try XCTUnwrap(
            NeteaseMemoryPlaylist.parseDescriptor(
                rawTitle: "2024年度报告歌单",
                creator: NeteaseMemoryPlaylist.creatorName,
                blockCode: NeteaseMemoryPlaylist.blockCode,
                meta: meta,
                description: "记录你在 April、August、Jun 与 oct 的年度听歌回忆"
            )
        )
        XCTAssertEqual(descriptor.period, .annual(year: 2024))
        XCTAssertEqual(descriptor.title, "2024年度报告歌单")
    }
}
