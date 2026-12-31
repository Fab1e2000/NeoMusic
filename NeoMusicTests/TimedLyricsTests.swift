import XCTest
import UIKit
@testable import FrontAMPlayer
@testable import NeoMusic

final class TimedLyricsTests: XCTestCase {
    // Adapted 2026-12-31 from NeriPlayer LyricCreditFilterTest.kt (GPL-3.0).
    func testCreditFilteringAcrossTimedFormatsKeepsOriginalLines() {
        let documents = [
            LyricsDocument.parse("[00:00.00]<00:00.00>作词：<00:00.50>甲\n[00:05.00]<00:05.00>正<00:05.50>文"),
            LyricsDocument.parse(LyricsDocument.augment("", yrc: """
            [0,1000](0,500,0)录音工程(500,500,0)：甲
            [1000,1000](1000,500,0)混音工程(1500,500,0)：乙
            [5000,1000](5000,500,0)正(5500,500,0)文
            """)),
            LyricsDocument.parseTTML("""
            <tt xmlns="http://www.w3.org/ns/ttml"><body><div>
            <p begin="0s" end="1s"><span begin="0s" end="1s">作词：甲</span></p>
            <p begin="5s" end="6s"><span begin="5s" end="6s">正文</span></p>
            </div></body></tt>
            """)
        ]
        for document in documents {
            let lines = document.playerLyrics.lines
            XCTAssertTrue(lines.contains { $0.text.contains("：") })
            let hidden = LyricsDocument.hiddenLyricRows(lines.map(\.text))
            XCTAssertEqual(lines.indices.filter { !hidden.contains($0) }.map { lines[$0].text }, ["正文"])
        }
    }

    func testCompoundAndUnknownCreditsDoNotChangeClockSelection() {
        let original = """
        [00:00.00]标题 - 歌手
        [00:00.00]录音工程：甲
        [00:00.00]声音顾问：乙
        [00:00.00]混音工程：丙
        [00:05.00]正文
        [00:08.00]尾句
        """
        let yrc = """
        [0,1000](0,1000,0)录音工程：甲
        [1000,1000](1000,1000,0)声音顾问：乙
        [2000,1000](2000,1000,0)混音工程：丙
        [5000,1000](5000,500,0)正(5500,500,0)文
        [8000,1000](8000,500,0)尾(8500,500,0)句
        """
        let result = LyricsDocument.augmentWithClock(original, yrc: yrc)
        XCTAssertEqual(result.clock, .originalLRC)
        XCTAssertTrue(result.text.contains("标题 - 歌手"))
    }

    func testYRCThroughDownloadAndPlayer() throws {
        let original = "[00:01.00]春风\n[00:02.00]无时间"
        let yrc = "[1010,950](1010,210,0)春(1500,460,0)风"
        let tagged = LyricsDocument.augment(original, yrc: yrc)
        let saved = LyricsDocument.storedText(original: tagged, translation: "[00:01.00]Wind")
        let document = LyricsDocument.decodeStored(saved)
        let lines = document.lines
        XCTAssertEqual(document.playerLyrics.lines.map(\.text), lines.map(\.text))
        let first = try XCTUnwrap(lines.first)
        XCTAssertEqual(first.time, 1)
        XCTAssertEqual(first.text, "春风")
        XCTAssertEqual(first.translation, "Wind")
        XCTAssertEqual(first.words, [.init(text: "春", start: 1.01, end: 1.22),
                                     .init(text: "风", start: 1.5, end: 1.96)])
        XCTAssertEqual(lines.last?.words, [])
    }

    func testEnhancedLRCOffsetAndInvalidTiming() throws {
        let doc = LyricsDocument.decodeStored("""
        [offset:100]
        [00:01]<00:01>慢<00:01.50>走<00:02>
        [00:03]<00:03>反<00:02>向<00:04>
        """)
        XCTAssertEqual(doc.lines.first?.words.first?.start, 0.9)
        XCTAssertEqual(doc.lines.first?.words.last?.end, 1.9)
        XCTAssertEqual(doc.lines.last?.text, "反向")
        XCTAssertEqual(doc.lines.last?.words, [])
    }

    func testYRCRepairsOverlapsZeroDurationAndPunctuationDifferences() throws {
        let original = """
        [00:01.00]春风，吹
        [00:03.20]I'm fine!
        [00:06.00]坏掉的行
        """
        // Line 1: adjacent overlap (1000..1300 vs 1200..1500), 0-duration punctuation, 0-duration last syllable + trailing marker.
        // Line 2: curly apostrophe, missing exclamation mark, and 800ms line timestamp drift.
        // Line 3: grossly inverted timestamps (must still be rejected).
        let yrc = """
        [1000,1000](1000,300,0)春(1200,300,0)风(1500,0,0)，(1550,0,0)吹(1950,0,0)
        [4000,900](4000,400,0)I’m (4400,500,0)fine
        [6000,900](6500,200,0)坏(6100,200,0)掉的行
        """
        let tagged = LyricsDocument.augment(original, yrc: yrc)
        let doc = LyricsDocument.parse(tagged)
        XCTAssertEqual(doc.lines.count, 3)

        let line1 = doc.lines[0]
        XCTAssertEqual(line1.text, "春风，吹")
        XCTAssertEqual(line1.words.map(\.text).joined(), line1.text)
        XCTAssertEqual(line1.words.count, 3)
        XCTAssertEqual(line1.words[0], .init(text: "春", start: 1.0, end: 1.2))
        XCTAssertEqual(line1.words[1], .init(text: "风，", start: 1.2, end: 1.5))
        XCTAssertEqual(line1.words[2].text, "吹")
        XCTAssertEqual(line1.words[2].start, 1.55, accuracy: 0.001)
        XCTAssertGreaterThan(line1.words[2].end, line1.words[2].start)
        XCTAssertLessThanOrEqual(line1.words[2].end, 1.95)

        let line2 = doc.lines[1]
        XCTAssertEqual(line2.text, "I'm fine!")
        XCTAssertEqual(line2.words.map(\.text).joined(), line2.text)
        XCTAssertEqual(line2.words, [
            .init(text: "I'm", start: 4.0, end: 4.4),
            .init(text: " fine!", start: 4.4, end: 4.9),
        ])

        let line3 = doc.lines[2]
        XCTAssertEqual(line3.text, "坏掉的行")
        XCTAssertEqual(line3.words, [])
    }

    func testYRCFallsBackToStandaloneStreamWhenLRCIsCompressedOrSplitDifferently() throws {
        // Modeled on NetEase classic songs like 《一眼万年》 where LRC uses compressed [t1][t2]
        // repeat rows and merges multiple phrases into one line while official YRC splits them cleanly.
        let original = """
        [01:53.21][00:17.23]泪 有点咸 有点甜 你的胸膛吻着我的侧脸
        [02:01.16][00:25.12]回头看踏过的雪 慢慢融化成草原
        """
        let yrc = """
        [17210,2897](17210,130,0)泪(17340,635,0)有(17975,245,0)点(18220,375,0)咸(18595,380,0)有(18975,255,0)点(19230,877,0)甜
        [20710,1010](20710,250,0)你(20960,125,0)的(21085,380,0)胸(21465,255,0)膛
        [21720,2765](21720,260,0)吻(21980,130,0)着(22240,490,0)我(22730,255,0)的(22985,630,0)侧(23615,870,0)脸
        [25210,3270](25210,500,0)回(25710,260,0)头(25970,260,0)看(26230,500,0)踏(26730,255,0)过(26985,500,0)的(27485,995,0)雪
        """
        let tagged = LyricsDocument.augment(original, yrc: yrc)
        let doc = LyricsDocument.parse(tagged)
        XCTAssertTrue(doc.hasWordTimings)
        XCTAssertEqual(doc.lines.map(\.text), ["泪有点咸有点甜", "你的胸膛", "吻着我的侧脸", "回头看踏过的雪"])
        XCTAssertEqual(doc.lines.first?.words.first, .init(text: "泪", start: 17.21, end: 17.34))
        XCTAssertEqual(doc.lines.last?.words.last, .init(text: "雪", start: 27.485, end: 28.48))
    }

    func testEnhancedLRCSupportsImplicitOpeningAndOpenFinalWord() throws {
        let doc = LyricsDocument.parse("""
        [00:01.00]春<00:01.50>风<00:02.00>
        [00:02.50]<00:02.50>慢<00:02.85>走
        [00:03.00]<00:03.00>吹
        """)
        XCTAssertEqual(doc.lines.count, 3)
        XCTAssertEqual(doc.lines[0].words, [
            .init(text: "春", start: 1.0, end: 1.5),
            .init(text: "风", start: 1.5, end: 2.0),
        ])
        XCTAssertEqual(doc.lines[1].words.count, 2)
        XCTAssertEqual(doc.lines[1].words[0], .init(text: "慢", start: 2.5, end: 2.85))
        XCTAssertEqual(doc.lines[1].words[1].text, "走")
        XCTAssertEqual(doc.lines[1].words[1].start, 2.85, accuracy: 0.001)
        XCTAssertEqual(doc.lines[1].words[1].end, 3.0, accuracy: 0.001)
        XCTAssertEqual(doc.lines[2].words.count, 1)
        XCTAssertEqual(doc.lines[2].words[0].start, 3.0, accuracy: 0.001)
        XCTAssertGreaterThan(doc.lines[2].words[0].end, 3.0)
    }

    @MainActor func testServiceResponseKeepsSpacesAndRests() async throws {
        let session = NeteaseReplySequenceProtocol.session([
            #"{"code":200,"lrc":{"lyric":"[00:01]春 风"},"yrc":{"lyric":"[1000,900](1000,150,0)春(1500,400,0)风"}}"#
        ])
        defer { session.invalidateAndCancel() }
        let client = NeteaseMusicClient(transport: NeteaseAccountClient(session: session))
        let response = try await client.lyrics(id: 1, credential: .init(musicU: "test"))
        let doc = try await LyricsDocument.onlineLyrics(original: response.original, translation: response.translation)
        let line = try XCTUnwrap(doc.lines.first)
        XCTAssertEqual(line.text, "春 风")
        XCTAssertEqual(line.words.map(\.text).joined(), line.text)
        XCTAssertEqual(line.words.map(\.start), [1, 1.5])
        XCTAssertEqual(line.words.first?.end, 1.15)
    }

    @MainActor func testLegacyServiceFallback() async throws {
        let session = NeteaseReplySequenceProtocol.session([
            #"{"code":404}"#, #"{"code":200,"lrc":{"lyric":"[00:01]春风"}}"#
        ])
        defer { session.invalidateAndCancel() }
        let client = NeteaseMusicClient(transport: NeteaseAccountClient(session: session))
        let response = try await client.lyrics(id: 1, credential: .init(musicU: "test"))
        XCTAssertEqual(response.original, "[00:01]春风")
        XCTAssertEqual(LyricsDocument.parse(response.original).lines.first?.words, [])
    }

    @MainActor func testFocusDoesNotLightUnsungTail() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.isHidden = false
        defer { window.isHidden = true }
        let host = UIView(frame: CGRect(x: 0, y: 120, width: 320, height: 76))
        host.backgroundColor = .black
        window.addSubview(host)
        let line = try XCTUnwrap(LyricsDocument.parse("[00:01]<00:01>田<00:02>田田田田田<00:06>")
            .playerLyrics.lines.first)
        let plain = PlayerLyricLine(id: line.id, time: line.time, text: line.text)
        try XCTSkipIf(line == plain, "FrontAM 0.4.8 has no timed renderer")
        let cell = NativeLyricCell(style: .default, reuseIdentifier: nil)
        cell.configure(line: line, fontSize: 34, translationFontSize: 20, showsTranslation: false,
                       foreground: .white, spacing: 0, focused: false, browsing: false,
                       reducesMotion: false, increasedContrast: false,
                       timelineAnchor: .init(baseElapsed: 1.1, rate: 0, duration: 10), initialBlurRadius: 4)
        let appearance = cell.appearance
        let content = try XCTUnwrap(cell.contentConfiguration?.makeContentView())
        content.frame = host.bounds
        host.addSubview(content)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: host.bounds.size, format: format)
        try await Task.sleep(for: .milliseconds(150))
        appearance.animated = true
        appearance.focused = true
        appearance.distanceBlurRadius = 0
        var peaks: [UInt8] = []
        for _ in 0..<24 {
            try await Task.sleep(for: .milliseconds(12))
            let image = renderer.image { _ in
                XCTAssertTrue(host.drawHierarchy(in: host.bounds, afterScreenUpdates: true))
            }
            let tail = try XCTUnwrap(image.cgImage?.cropping(to: CGRect(x: 110, y: 0, width: 75, height: 76)))
            var pixels = [UInt8](repeating: 0, count: 75 * 76)
            try pixels.withUnsafeMutableBytes { bytes in
                let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: 75, height: 76,
                    bitsPerComponent: 8, bytesPerRow: 75, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
                context.draw(tail, in: CGRect(x: 0, y: 0, width: 75, height: 76))
            }
            peaks.append(pixels.max() ?? 0)
        }
        XCTAssertGreaterThan(peaks.last ?? 0, 65)
        let settled = try XCTUnwrap(peaks.last)
        let peak = try XCTUnwrap(peaks.max())
        print("Unsung tail brightness \(peaks)")
        XCTAssertLessThan(settled, 115)
        XCTAssertLessThanOrEqual(Int(peak) - Int(settled), 5)
    }

    func testPlainTextLyricsPreservesStanzaBreaksAndCredits() {
        let raw = """
        [ar:浜田省吾]

        夕日のひと滴
        作詞・作曲: 浜田省吾・中嶋ユキノ


        飛べる気がした 両手ひろげ 屋上の上 青空の下 遠く
        今日は昨日より少し楽だな 息をするのが

        創作者: Shogo Hamada、Yukino Nakajima

        """
        let doc = LyricsDocument.decodeStored(raw)
        XCTAssertTrue(doc.lines.isEmpty)
        XCTAssertEqual(doc.plainText, """
        夕日のひと滴
        作詞・作曲: 浜田省吾・中嶋ユキノ

        飛べる気がした 両手ひろげ 屋上の上 青空の下 遠く
        今日は昨日より少し楽だな 息をするのが

        創作者: Shogo Hamada、Yukino Nakajima
        """)
        XCTAssertTrue(LyricsDocument.decodeStored("\n  \n[ti:Title]\n").isEmpty)
    }

    func testPlainTextFlattensNeteaseJSONCreditsWithoutTimestamp() {
        let raw = #"""
        {"c":[{"tx":"作词: "},{"tx":"Rockflos123","li":"http://p1.music.126.net/example.jpg","or":"orpheus://nm/artist/home?id=53284123&type=artist"}]}
        {"c":[{"tx":"作曲: "},{"tx":"Rockflos123"}]}
        {"t":0,"c":[{"tx":"带时间戳的元数据"}]}
        {"c":[]}
        潮濕的四季
        賭博的音響
        """#
        let doc = LyricsDocument.decodeStored(raw)
        XCTAssertTrue(doc.lines.isEmpty)
        XCTAssertEqual(doc.plainText, """
        作词: Rockflos123
        作曲: Rockflos123
        潮濕的四季
        賭博的音響
        """)
    }

    func testTTMLPreservesUntimedPrefixInFirstTimedWord() throws {
        let document = LyricsDocument.parseTTML("""
        <tt><body><p begin="1s">ABC<span> </span><span begin="1s" end="2s">DEF</span> <span begin="2s" end="3s">GHI</span></p></body></tt>
        """)
        let line = try XCTUnwrap(document.lines.first)
        XCTAssertEqual(document.plainText, "ABC DEF GHI")
        XCTAssertEqual(line.text, document.plainText)
        XCTAssertEqual(line.words, [
            .init(text: "ABC DEF", start: 1, end: 2),
            .init(text: " GHI", start: 2, end: 3)
        ])
    }

    func testTTMLParserHandlesWordTimingsSpacesTranslationsAndSkipsBackgroundVocals() throws {
        let ttml = #"""
        <tt xmlns="http://www.w3.org/ns/ttml" xmlns:itunes="http://music.apple.com/lyric-ttml-internal" xmlns:ttm="http://www.w3.org/ns/ttml#metadata" itunes:timing="Word">
          <body dur="0:30.000">
            <div begin="1.000" end="25.000">
              <p begin="00:01.000" end="00:02.500" itunes:key="L1">
                <span begin="00:01.000" end="00:01.500">Come</span> <span begin="00:01.500" end="00:02.500">on</span><span ttm:role="x-bg" begin="00:01.600" end="00:02.400"><span begin="00:01.600" end="00:02.400">(yeah)</span></span><span ttm:role="x-roman">kam on</span><span ttm:role="x-translation" xml:lang="en">Let's go</span><span ttm:role="x-translation" xml:lang="zh-CN">来吧</span>
              </p>
              <p begin="8.500" end="10.200" itunes:key="L2">
                <span begin="8.500" end="9.100">春</span><span begin="9.050" end="10.200">风</span>
              </p>
              <p begin="11.000" end="12.500" itunes:key="L3" xmlns:tts="http://www.w3.org/ns/ttml#styling">
                <span begin="11.000" end="12.500"><span tts:ruby="base">桜</span><span tts:ruby="text">さくら</span></span>
              </p>
              <p begin="12.000" end="13.000" ttm:role="x-bg"><span begin="12.000" end="13.000">(bg)</span></p>
            </div>
          </body>
        </tt>
        """#
        let doc = LyricsDocument.parseTTML(ttml)
        XCTAssertTrue(doc.hasWordTimings)
        XCTAssertEqual(doc.source, "AMLL 逐词库")
        // Line 0: "Come on", Line 1: interlude cue (gap 6.0s > 4.0s), Line 2: "春风", Line 3: "桜" (ruby text & x-bg skipped)
        XCTAssertEqual(doc.lines.count, 4)
        XCTAssertEqual(doc.lines[0].text, "Come on")
        XCTAssertEqual(doc.lines[0].translation, "来吧")
        XCTAssertEqual(doc.lines[0].words, [
            .init(text: "Come", start: 1.0, end: 1.5),
            .init(text: " on", start: 1.5, end: 2.5),
        ])
        XCTAssertEqual(doc.lines[1].text, "")
        XCTAssertEqual(doc.lines[1].time, 2.5, accuracy: 0.001)
        XCTAssertEqual(doc.lines[2].text, "春风")
        XCTAssertEqual(doc.lines[2].words.count, 2)
        // Slight 50ms overlap (9.100 vs 9.050) is repaired cleanly.
        XCTAssertEqual(doc.lines[2].words[0], .init(text: "春", start: 8.5, end: 9.05))
        XCTAssertEqual(doc.lines[2].words[1], .init(text: "风", start: 9.05, end: 10.2))
        XCTAssertEqual(doc.lines[3].text, "桜")
        XCTAssertEqual(doc.lines[3].words, [.init(text: "桜", start: 11.0, end: 12.5)])
    }

    @MainActor func testAMLLFallbackRespectsPriorityOrderAndMirrorDiskCache() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "amll-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sampleTTML = #"""
        <tt xmlns="http://www.w3.org/ns/ttml" itunes:timing="Word" xmlns:itunes="http://music.apple.com/lyric-ttml-internal">
          <body><div>
            <p begin="1.000" end="2.000"><span begin="1.000" end="1.400">春</span><span begin="1.400" end="2.000">风</span></p>
          </div></body>
        </tt>
        """#
        let lineOnlyTTML = #"""
        <tt xmlns="http://www.w3.org/ns/ttml">
          <body><div><p begin="1.000" end="2.000">只有逐行</p></div></body>
        </tt>
        """#

        final class MockState: @unchecked Sendable {
            var requests: [URL] = []
        }
        let state = MockState()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AMLLMockURLProtocol.self]
        AMLLMockURLProtocol.handler = { request in
            let url = request.url!
            state.requests.append(url)
            let path = url.absoluteString
            if path.contains("primary.test/101.ttml") {
                return (503, Data())
            }
            if path.contains("fallback.test/101.ttml") {
                return (200, Data(sampleTTML.utf8))
            }
            if path.contains("primary.test/404.ttml") {
                return (404, Data())
            }
            if path.contains("primary.test/202.ttml") {
                return (200, Data(lineOnlyTTML.utf8))
            }
            return (404, Data())
        }
        defer { AMLLMockURLProtocol.handler = nil }
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let client = AMLLLyricsClient(
            session: session,
            cacheDirectory: tempDir,
            endpoints: [
                { URL(string: "https://primary.test/\($0).ttml") },
                { URL(string: "https://fallback.test/\($0).ttml") },
            ]
        )

        // Priority 1: Official NetEase word-timed lyrics always win without querying AMLL.
        let officialWordTimed = LyricsDocument.parse("[00:01.00]<00:01.00>官<00:01.50>方<00:02.00>")
        let p1 = await OnlineMusicIntegration.resolveAMLLFallbackIfNeeded(
            songID: 101,
            baseDocument: officialWordTimed,
            enabled: true,
            client: client
        )
        XCTAssertEqual(p1, officialWordTimed)
        XCTAssertTrue(state.requests.isEmpty)

        // Disabled toggle: ordinary lyrics stay untouched without querying AMLL.
        let ordinaryNetease = LyricsDocument.merge(original: "[00:01.00]春风", translation: "[00:01.10]Spring Breeze", source: "网易云音乐")
        let disabled = await OnlineMusicIntegration.resolveAMLLFallbackIfNeeded(
            songID: 101,
            baseDocument: ordinaryNetease,
            neteaseTranslation: "[00:01.10]Spring Breeze",
            enabled: false,
            client: client
        )
        XCTAssertEqual(disabled, ordinaryNetease)
        XCTAssertTrue(state.requests.isEmpty)

        // Priority 2: AMLL enabled + NetEase line-only -> primary 503 falls back to mirror 200 & inherits NetEase translation.
        let p2 = await OnlineMusicIntegration.resolveAMLLFallbackIfNeeded(
            songID: 101,
            baseDocument: ordinaryNetease,
            neteaseTranslation: "[00:01.10]Spring Breeze",
            enabled: true,
            client: client
        )
        XCTAssertEqual(p2.source, "AMLL 逐词库")
        XCTAssertTrue(p2.hasWordTimings)
        XCTAssertEqual(p2.lines.first?.words.map(\.text), ["春", "风"])
        XCTAssertEqual(p2.lines.first?.translation, "Spring Breeze")
        XCTAssertEqual(state.requests.count, 2)

        // Disk cache: a fresh client reading the same cache directory resolves offline without network requests.
        let offlineClient = AMLLLyricsClient(session: session, cacheDirectory: tempDir, endpoints: [])
        let cached = await offlineClient.wordTimedLyrics(songID: 101, cachedOnly: true)
        XCTAssertEqual(cached?.lines.first?.words.map(\.text), ["春", "风"])

        // Priority 3 (404 miss): stops at primary 404 (does not hit fallback mirror) and caches negative result.
        let beforeMiss = state.requests.count
        let miss1 = await OnlineMusicIntegration.resolveAMLLFallbackIfNeeded(
            songID: 404,
            baseDocument: ordinaryNetease,
            enabled: true,
            client: client
        )
        XCTAssertEqual(miss1, ordinaryNetease)
        XCTAssertEqual(state.requests.count, beforeMiss + 1)

        let miss2 = await OnlineMusicIntegration.resolveAMLLFallbackIfNeeded(
            songID: 404,
            baseDocument: ordinaryNetease,
            enabled: true,
            client: client
        )
        XCTAssertEqual(miss2, ordinaryNetease)
        XCTAssertEqual(state.requests.count, beforeMiss + 1)

        // Priority 3 (AMLL file without word timings): rejects line-only AMLL and keeps ordinary NetEase lyrics.
        let lineOnlyFallback = await OnlineMusicIntegration.resolveAMLLFallbackIfNeeded(
            songID: 202,
            baseDocument: ordinaryNetease,
            enabled: true,
            client: client
        )
        XCTAssertEqual(lineOnlyFallback, ordinaryNetease)
    }

    @MainActor func testServiceResponsePreservesTranslationsAcrossLRCAndYRCClocks() async throws {
        // Case 1: 1:1 augmented LRC keeps LRC line clock ([00:03.20]) even when YRC starts 800ms later ([4000,900]);
        // tlyric ([00:03.20]) must be preferred over ytlrc ([00:04.000]) so translations never drop.
        // Case 2: 1:1 augmented LRC where tlyric is absent and only ytlrc ([00:04.000], 800ms drift) exists;
        // cross-clock fallback tolerance preserves the translation both online and via storedText/decodeStored.
        // Case 3: Compressed LRC falls back to standalone YRC clock; ytlrc is preferred over tlyric.
        // Case 4: Compressed LRC falls back to standalone YRC clock where ytlrc is absent and only tlyric (+450ms drift) exists.
        let replies = [
            #"""
            {"code":200,
             "lrc":{"lyric":"[00:01.00]Hello\n[00:03.20]I'm fine!"},
             "yrc":{"lyric":"[1000,600](1000,600,0)Hello\n[4000,900](4000,400,0)I'm (4400,500,0)fine!"},
             "tlyric":{"lyric":"[00:01.00]你好\n[00:03.20]我很好"},
             "ytlrc":{"lyric":"[00:01.000]你好(Y)\n[00:04.000]我很好(Y)"}}
            """#,
            #"""
            {"code":200,
             "lrc":{"lyric":"[00:01.00]Hello\n[00:03.20]I'm fine!"},
             "yrc":{"lyric":"[1000,600](1000,600,0)Hello\n[4000,900](4000,400,0)I'm (4400,500,0)fine!"},
             "ytlrc":{"lyric":"[00:01.000]你好\n[00:04.000]我很好"}}
            """#,
            #"""
            {"code":200,
             "lrc":{"lyric":"[01:53.21][00:17.23]First phrase Second phrase\n[02:01.16][00:25.12]Third phrase Fourth phrase"},
             "yrc":{"lyric":"[17210,1500](17210,700,0)First (17910,800,0)phrase\n[20710,1500](20710,700,0)Second (21410,800,0)phrase\n[25210,1500](25210,700,0)Third (25910,800,0)phrase\n[28210,1500](28210,700,0)Fourth (28910,800,0)phrase"},
             "tlyric":{"lyric":"[00:17.23]第一句与第二句"},
             "ytlrc":{"lyric":"[00:17.210]第一句\n[00:20.710]第二句\n[00:25.210]第三句\n[00:28.210]第四句"}}
            """#,
            #"""
            {"code":200,
             "lrc":{"lyric":"[01:53.21][00:17.65]First phrase Second phrase"},
             "yrc":{"lyric":"[17210,1500](17210,700,0)First (17910,800,0)phrase\n[20710,1500](20710,700,0)Second (21410,800,0)phrase\n[25210,1500](25210,700,0)Third (25910,800,0)phrase\n[28210,1500](28210,700,0)Fourth (28910,800,0)phrase"},
             "tlyric":{"lyric":"[00:17.65]第一句译文\n[00:25.60]第三句译文"}}
            """#,
        ]
        let session = NeteaseReplySequenceProtocol.session(replies)
        defer { session.invalidateAndCancel() }
        let client = NeteaseMusicClient(transport: NeteaseAccountClient(session: session))
        let cred = try NeteaseCredential(musicU: "test")

        let r1 = try await client.lyrics(id: 1, credential: cred)
        let d1 = try await LyricsDocument.onlineLyrics(original: r1.original, translation: r1.translation)
        XCTAssertTrue(d1.hasWordTimings)
        XCTAssertEqual(d1.lines.map(\.translation), ["你好", "我很好"])

        let r2 = try await client.lyrics(id: 2, credential: cred)
        let d2 = LyricsDocument.decodeStored(LyricsDocument.storedText(original: r2.original, translation: r2.translation))
        XCTAssertTrue(d2.hasWordTimings)
        XCTAssertEqual(d2.lines.map(\.translation), ["你好", "我很好"])

        let r3 = try await client.lyrics(id: 3, credential: cred)
        let d3 = try await LyricsDocument.onlineLyrics(original: r3.original, translation: r3.translation)
        XCTAssertTrue(d3.hasWordTimings)
        XCTAssertEqual(d3.lines.map(\.translation), ["第一句", "第二句", "第三句", "第四句"])

        let r4 = try await client.lyrics(id: 4, credential: cred)
        let d4 = LyricsDocument.decodeStored(LyricsDocument.storedText(original: r4.original, translation: r4.translation))
        XCTAssertTrue(d4.hasWordTimings)
        XCTAssertEqual(d4.lines.map(\.translation), ["第一句译文", "", "第三句译文", ""])
    }

    func testTTMLParserDegradesInvertedWordLineToLineTimedWithoutDroppingText() {
        let ttml = #"""
        <tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata" xmlns:itunes="http://music.apple.com/lyric-ttml-internal" itunes:timing="Word">
          <body>
            <div>
              <p begin="00:01.000" end="00:02.000">
                <span begin="00:01.000" end="00:01.500">春</span><span begin="00:01.500" end="00:02.000">风</span>
                <span ttm:role="x-translation" xml:lang="zh-CN">第一句</span>
              </p>
              <p begin="00:03.000" end="00:04.500">
                <span begin="00:03.800" end="00:04.100">吹</span><span begin="00:03.100" end="00:04.500">又生</span>
                <span ttm:role="x-translation" xml:lang="zh-CN">倒挂行仍保留</span>
              </p>
            </div>
          </body>
        </tt>
        """#
        let doc = LyricsDocument.parseTTML(ttml)
        XCTAssertTrue(doc.hasWordTimings)
        XCTAssertEqual(doc.lines.count, 2)
        XCTAssertEqual(doc.lines[0].text, "春风")
        XCTAssertEqual(doc.lines[0].words.count, 2)
        XCTAssertEqual(doc.lines[1].text, "吹又生")
        XCTAssertEqual(doc.lines[1].translation, "倒挂行仍保留")
        XCTAssertEqual(doc.lines[1].time, 3.0, accuracy: 0.001)
        XCTAssertEqual(doc.lines[1].words, [])
    }

    @MainActor func testAMLLTransientCooldownCancellationAndOfflineReset() async throws {
        XCTAssertEqual(AMLLLyricsClient.defaultRequestTimeout, 2.0)

        let tempDir = FileManager.default.temporaryDirectory.appending(path: "amll-cooldown-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sampleTTML = #"""
        <tt xmlns="http://www.w3.org/ns/ttml" itunes:timing="Word" xmlns:itunes="http://music.apple.com/lyric-ttml-internal">
          <body><div>
            <p begin="1.000" end="2.000"><span begin="1.000" end="1.500">夜</span><span begin="1.500" end="2.000">曲</span></p>
          </div></body>
        </tt>
        """#

        final class ClockAndMockState: @unchecked Sendable {
            private let lock = NSLock()
            private var _now = Date(timeIntervalSince1970: 1_700_000_000)
            private var _requests: [String] = []
            private var _stoppedURLs: [String] = []
            var startedHangingRequest: (() -> Void)?

            var now: Date {
                lock.lock(); defer { lock.unlock() }
                return _now
            }
            func advance(_ seconds: TimeInterval) {
                lock.lock(); defer { lock.unlock() }
                _now = _now.addingTimeInterval(seconds)
            }
            func recordRequest(_ url: String) {
                lock.lock(); defer { lock.unlock() }
                _requests.append(url)
            }
            var requests: [String] {
                lock.lock(); defer { lock.unlock() }
                return _requests
            }
            func recordStop(_ url: String) {
                lock.lock(); defer { lock.unlock() }
                _stoppedURLs.append(url)
            }
            var stoppedURLs: [String] {
                lock.lock(); defer { lock.unlock() }
                return _stoppedURLs
            }
        }

        let state = ClockAndMockState()
        let hangStarted = expectation(description: "Hanging request started")
        state.startedHangingRequest = { hangStarted.fulfill() }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AMLLMockURLProtocol.self]
        AMLLMockURLProtocol.shouldHang = { request in
            let path = request.url?.absoluteString ?? ""
            if path.contains("/999.ttml") {
                state.recordRequest(path)
                state.startedHangingRequest?()
                return true
            }
            return false
        }
        AMLLMockURLProtocol.onStopLoading = { request in
            if let path = request.url?.absoluteString {
                state.recordStop(path)
            }
        }
        AMLLMockURLProtocol.handler = { request in
            let path = request.url!.absoluteString
            state.recordRequest(path)
            if path.contains("/500.ttml") || path.contains("/501.ttml") {
                return (503, Data())
            }
            if path.contains("primary.test/600.ttml") {
                // Captive portal HTML 200 must fall back to secondary mirror instead of negative-caching.
                return (200, Data("<html><body>Login Required</body></html>".utf8))
            }
            if path.contains("fallback.test/600.ttml") {
                return (200, Data(sampleTTML.utf8))
            }
            return (200, Data(sampleTTML.utf8))
        }
        defer {
            AMLLMockURLProtocol.handler = nil
            AMLLMockURLProtocol.shouldHang = nil
            AMLLMockURLProtocol.onStopLoading = nil
        }

        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let client = AMLLLyricsClient(
            session: session,
            cacheDirectory: tempDir,
            endpoints: [
                { URL(string: "https://primary.test/\($0).ttml") },
                { URL(string: "https://fallback.test/\($0).ttml") },
            ],
            transientCooldownTTL: 180,
            now: { state.now }
        )

        // 1. Cancelling the waiting caller cancels the underlying URLSession task and does NOT trip transient cooldown.
        let hangingTask = Task { await client.wordTimedLyrics(songID: 999) }
        await fulfillment(of: [hangStarted], timeout: 2.0)
        hangingTask.cancel()
        let cancelledResult = await hangingTask.value
        XCTAssertNil(cancelledResult)
        for _ in 0..<20 where state.stoppedURLs.isEmpty {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertFalse(state.stoppedURLs.isEmpty)

        // 2. Captive portal 200 HTML on primary mirror falls back to secondary mirror and succeeds.
        let portalRecovered = await client.wordTimedLyrics(songID: 600)
        XCTAssertEqual(portalRecovered?.lines.first?.text, "夜曲")

        // 3. Dual-mirror transient failure (503 + 503) trips 180s cooldown so next uncached song fails fast with 0 requests.
        let countBeforeFail = state.requests.count
        let failed = await client.wordTimedLyrics(songID: 500)
        XCTAssertNil(failed)
        XCTAssertEqual(state.requests.count, countBeforeFail + 2)

        state.advance(60)
        let fastSkipped = await client.wordTimedLyrics(songID: 700)
        XCTAssertNil(fastSkipped)
        XCTAssertEqual(state.requests.count, countBeforeFail + 2)

        // 4. Offline read followed by returning online resets transient cooldown immediately.
        let offlineMiss = await client.wordTimedLyrics(songID: 700, cachedOnly: true)
        XCTAssertNil(offlineMiss)
        let recoveredAfterOffline = await client.wordTimedLyrics(songID: 700, cachedOnly: false)
        XCTAssertEqual(recoveredAfterOffline?.lines.first?.text, "夜曲")

        // 5. Cooldown also expires naturally after 180s.
        _ = await client.wordTimedLyrics(songID: 501)
        let countDuringSecondCooldown = state.requests.count
        let skippedDuringSecondCooldown = await client.wordTimedLyrics(songID: 701)
        XCTAssertNil(skippedDuringSecondCooldown)
        XCTAssertEqual(state.requests.count, countDuringSecondCooldown)
        state.advance(181)
        let recoveredAfterExpiry = await client.wordTimedLyrics(songID: 701)
        XCTAssertEqual(recoveredAfterExpiry?.lines.first?.text, "夜曲")
    }

    func testYRCPrefersStandaloneTimelineWhenLRCHasDuplicateTimestampOrOutOfOrderBlank() throws {
        // Modeled on 1987994785 (《垂直落下》 CANDY LIVE):
        // - line 1 LRC is 1.135s early (>1.0s tolerance)
        // - out-of-order dual-timestamp blank line [00:16.894][00:17.262] lands after [00:17.170]
        // - lines 3 & 4 share duplicate [00:24.325] (line 4 is 4.245s early!)
        // - YRC is complete across all 4 sung lines.
        let original = """
        [00:00.555]あなたは言うんだ
        [00:16.894][00:17.262]
        [00:17.170]放っておいたら
        [00:24.325]あなたを活かすためだけに
        [00:24.325]私はいるんだよ
        """
        let yrc = """
        [1690,3520](1690,300,0)あ(1990,400,0)な(2390,400,0)た(2790,400,0)は(3190,400,0)言(3590,400,0)う(3990,400,0)ん(4390,820,0)だ
        [16950,3410](16950,500,0)放(17450,500,0)っ(17950,500,0)て(18450,500,0)お(18950,500,0)い(19450,450,0)た(19900,460,0)ら
        [24650,3890](24650,500,0)あ(25150,500,0)な(25650,500,0)た(26150,500,0)を(26650,500,0)活(27150,500,0)か(27650,400,0)す(28050,490,0)ためだけに
        [28570,3280](28570,500,0)私(29070,500,0)は(29570,500,0)い(30070,500,0)る(30570,500,0)ん(31070,390,0)だ(31460,390,0)よ
        """
        let augmented = LyricsDocument.augmentWithClock(original, yrc: yrc)
        XCTAssertEqual(augmented.clock, .standaloneYRC)

        let doc = LyricsDocument.parse(augmented.text)
        let sung = doc.lines.filter { !$0.text.isEmpty }
        XCTAssertEqual(sung.count, 4)
        XCTAssertEqual(sung.map(\.time), [1.69, 16.95, 24.65, 28.57])
        for line in sung {
            XCTAssertFalse(line.words.isEmpty)
            XCTAssertEqual(line.time, line.words[0].start, accuracy: 0.001)
        }
        // Duplicate-timestamp line 3 ("あなたを活かすためだけに") is active at 25.0s instead of skipped.
        let playerLyrics = doc.playerLyrics
        let activeAt25 = try XCTUnwrap(playerLyrics.activeLine(at: 25.0))
        XCTAssertEqual(playerLyrics.lines[activeAt25].text, "あなたを活かすためだけに")
        let activeAt29 = try XCTUnwrap(playerLyrics.activeLine(at: 29.0))
        XCTAssertEqual(playerLyrics.lines[activeAt29].text, "私はいるんだよ")
    }

    @MainActor func testYRCPrefersStandaloneTimelineAndYtlrcWhenLRCDriftsOver200ms() async throws {
        // Modeled on 529391584: every line matches within ±1000ms, yet late lines drift -0.34s..-0.59s.
        let payload = #"""
        {"code":200,
         "lrc":{"lyric":"[02:21.97]不幸自慢して良いですか\n[02:25.17]最後までちゃんと聞いてますか\n[02:28.87]意味が無いんですか\n[03:02.90]望む世界じゃないから"},
         "yrc":{"lyric":"[142360,3160](142360,1580,0)不幸自慢して(143940,1580,0)良いですか\n[145550,3630](145550,1800,0)最後までちゃんと(147350,1830,0)聞いてますか\n[149210,3000](149210,1500,0)意味が無い(150710,1500,0)んですか\n[183490,3000](183490,1500,0)望む世界じゃ(184990,1500,0)ないから"},
         "tlyric":{"lyric":"[02:21.97]旧译1\n[02:25.17]旧译2\n[02:28.87]旧译3\n[03:02.90]旧译4"},
         "ytlrc":{"lyric":"[02:22.360]新译1\n[02:25.550]新译2\n[02:29.210]新译3\n[03:03.490]新译4"}}
        """#
        let session = NeteaseReplySequenceProtocol.session([payload])
        defer { session.invalidateAndCancel() }
        let client = NeteaseMusicClient(transport: NeteaseAccountClient(session: session))
        let response = try await client.lyrics(id: 529391584, credential: .init(musicU: "test"))
        XCTAssertEqual(response.timingVersion, NeteaseMusicLyrics.currentTimingVersion)

        let doc = try await LyricsDocument.onlineLyrics(original: response.original, translation: response.translation)
        let sung = doc.lines.filter { !$0.text.isEmpty }
        XCTAssertEqual(sung.map(\.time), [142.36, 145.55, 149.21, 183.49])
        XCTAssertEqual(sung.map(\.translation), ["新译1", "新译2", "新译3", "新译4"])
        for line in sung {
            XCTAssertEqual(line.time, line.words[0].start, accuracy: 0.001)
        }
    }

    @MainActor func testCachedHybridLyricsWithStaleTimingVersionRefreshesOnline() async throws {
        XCTAssertGreaterThanOrEqual(NeteaseMusicLyrics.currentTimingVersion, 3)
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "lyrics-cache-refresh-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let suiteName = "LyricsCacheRefresh-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let freshPayload = #"""
        {"code":200,
         "lrc":{"lyric":"[00:00.555]春风\n[00:05.00]夏雨\n[00:09.00]秋叶\n[00:13.00]冬雪"},
         "yrc":{"lyric":"[1690,1000](1690,500,0)春(2190,500,0)风\n[5000,1000](5000,500,0)夏(5500,500,0)雨\n[9000,1000](9000,500,0)秋(9500,500,0)叶\n[13000,1000](13000,500,0)冬(13500,500,0)雪"}}
        """#
        let session = NeteaseReplySequenceProtocol.session([freshPayload])
        defer { session.invalidateAndCancel() }
        let transport = NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
        let store = NeteaseMusicStore(client: NeteaseMusicClient(transport: transport), directory: tempDir, defaults: defaults)
        let saved = NeteaseSavedSession(
            profile: NeteaseProfile(userID: 1, nickname: "Tester", avatarURL: nil),
            credential: try NeteaseCredential(musicU: "token", csrf: "csrf")
        )
        await store.activate(saved, refresh: false)

        let stale = NeteaseMusicLyrics(
            original: "[00:00.555]<00:01.690>春<00:02.190>风<00:02.690>",
            translation: "",
            timingChecked: true,
            timingVersion: 2
        )
        let pages = NeteasePageCache(directory: tempDir)
        try await pages.save(stale, scope: "1", key: "lyrics:1987994785")

        let refreshed = try await store.lyrics(songID: 1987994785)
        XCTAssertEqual(refreshed.timingVersion, NeteaseMusicLyrics.currentTimingVersion)
        let doc = LyricsDocument.parse(refreshed.original)
        XCTAssertEqual(doc.lines.first?.time ?? 0, 1.69, accuracy: 0.001)
    }

    func testAugmentWithClockAppliesLRCOffsetWithoutDoubleShiftingWordTimings() throws {
        // Positive offset: raw LRC [00:01.150] - 0.150s == 1.000s, matching YRC [1000,900] with 0ms drift.
        let positiveOriginal = """
        [offset:150]
        [00:01.150]春风
        [00:05.150]夏雨
        [00:09.150]秋叶
        [00:13.150]冬雪
        """
        let yrc = """
        [1000,900](1000,400,0)春(1400,500,0)风
        [5000,900](5000,400,0)夏(5400,500,0)雨
        [9000,900](9000,400,0)秋(9400,500,0)叶
        [13000,900](13000,400,0)冬(13400,500,0)雪
        """
        let positiveAugmented = LyricsDocument.augmentWithClock(positiveOriginal, yrc: yrc)
        XCTAssertEqual(positiveAugmented.clock, .originalLRC)
        let positiveDoc = LyricsDocument.parse(positiveAugmented.text)
        XCTAssertEqual(positiveDoc.lines.map(\.time), [1.0, 5.0, 9.0, 13.0])
        XCTAssertEqual(positiveDoc.lines[0].words, [
            .init(text: "春", start: 1.0, end: 1.4),
            .init(text: "风", start: 1.4, end: 1.9),
        ])

        // Negative offset: raw LRC [00:00.500] - (-0.500s) == 1.000s, matching YRC [1000,900] without negative tags.
        let negativeOriginal = "[offset:-500]\r[00:00.500]春风\r[00:04.500]夏雨\r[00:08.500]秋叶\r[00:12.500]冬雪"
        let negativeAugmented = LyricsDocument.augmentWithClock(negativeOriginal, yrc: yrc)
        XCTAssertEqual(negativeAugmented.clock, .originalLRC)
        let negativeDoc = LyricsDocument.parse(negativeAugmented.text)
        XCTAssertEqual(negativeDoc.lines.map(\.time), [1.0, 5.0, 9.0, 13.0])
        XCTAssertEqual(negativeDoc.lines[0].words, [
            .init(text: "春", start: 1.0, end: 1.4),
            .init(text: "风", start: 1.4, end: 1.9),
        ])
    }

    func testAugmentWithClockIgnoresCreditLinesAndDetectsGeneralizedOutOfOrderTimestamps() throws {
        // 1. Healthy LRC with duplicate [00:00.000] credit lines must stay on .originalLRC instead of falsely switching to .standaloneYRC.
        let healthyWithCredits = """
        [00:00.000] 作词 : 方文山
        [00:00.000] 作曲 : 周杰伦
        [00:05.000]春风
        [00:09.000]夏雨
        [00:13.000]秋叶
        [00:17.000]冬雪
        """
        let healthyYRC = """
        [5000,900](5000,400,0)春(5400,500,0)风
        [9000,900](9000,400,0)夏(9400,500,0)雨
        [13000,900](13000,400,0)秋(13400,500,0)叶
        [17000,900](17000,400,0)冬(17400,500,0)雪
        """
        let healthyResult = LyricsDocument.augmentWithClock(healthyWithCredits, yrc: healthyYRC)
        XCTAssertEqual(healthyResult.clock, .originalLRC)

        // 2. Short song with 4 credit lines + 4 sung lines where LRC has a single-timestamp out-of-order blank line:
        // excluding credits keeps yrcCoversMostOfSong == true so broken LRC still falls back to .standaloneYRC.
        let outOfOrderSingleBlank = """
        [00:00.000] 作词 : A
        [00:01.000] 作曲 : B
        [00:02.000] 编曲 : C
        [00:03.000] 制作人 : D
        [00:05.000]春风
        [00:09.500]
        [00:09.000]夏雨
        [00:13.000]秋叶
        [00:17.000]冬雪
        """
        XCTAssertEqual(LyricsDocument.augmentWithClock(outOfOrderSingleBlank, yrc: healthyYRC).clock, .standaloneYRC)

        // 3. Out-of-order sung lines also trigger .standaloneYRC.
        let outOfOrderSung = """
        [00:05.000]春风
        [00:13.000]秋叶
        [00:09.000]夏雨
        [00:17.000]冬雪
        """
        XCTAssertEqual(LyricsDocument.augmentWithClock(outOfOrderSung, yrc: healthyYRC).clock, .standaloneYRC)
    }

    func testInlineWordsPreservesWordTimingsWithFullWidthAndMultipleBoundaryWhitespaces() throws {
        // Full-width space U+3000 & NBSP U+00A0 & multiple leading/trailing blank spans.
        let enhanced = "[00:01.000]<00:01.000> <00:01.050><00:01.050>\u{3000}君<00:01.400><00:01.400>と\u{00A0}<00:01.800><00:01.800>\u{3000}<00:01.900>"
        let doc = LyricsDocument.parse(enhanced)
        let line = try XCTUnwrap(doc.lines.first)
        XCTAssertEqual(line.text, "君と")
        XCTAssertEqual(line.words, [
            .init(text: "君", start: 1.05, end: 1.4),
            .init(text: "と", start: 1.4, end: 1.8),
        ])
    }

    func testStandaloneYRCPreservesMissingOriginalSungLineWhenCoverageIs90PercentAndDrifted() throws {
        // 10 original sung lines; YRC covers 9 of them (90%) with a 250ms drift on line 6,
        // and genuinely omits line 5 ("独白的一句"). Switching to .standaloneYRC must NOT drop line 5.
        let original = """
        [00:01.000]第一句
        [00:03.000]第二句
        [00:05.000]第三句
        [00:07.000]第四句
        [00:09.000]独白的一句
        [00:11.000]第六句
        [00:13.000]第七句
        [00:15.000]第八句
        [00:17.000]第九句
        [00:19.000]第十句
        """
        let yrc = """
        [1000,1000](1000,500,0)第(1500,500,0)一句
        [3000,1000](3000,500,0)第(3500,500,0)二句
        [5000,1000](5000,500,0)第(5500,500,0)三句
        [7000,1000](7000,500,0)第(7500,500,0)四句
        [11250,1000](11250,500,0)第(11750,500,0)六句
        [13250,1000](13250,500,0)第(13750,500,0)七句
        [15250,1000](15250,500,0)第(15750,500,0)八句
        [17250,1000](17250,500,0)第(17750,500,0)九句
        [19250,1000](19250,500,0)第(19750,500,0)十句
        """

        let augmented = LyricsDocument.augmentWithClock(original, yrc: yrc)
        XCTAssertEqual(augmented.clock, .standaloneYRC)

        let doc = LyricsDocument.parse(augmented.text)
        let sung = doc.lines.filter { !$0.text.isEmpty }
        XCTAssertEqual(sung.count, 10, "Missing sung line from original LRC must be preserved")
        XCTAssertEqual(sung.map(\.text), [
            "第一句", "第二句", "第三句", "第四句", "独白的一句",
            "第六句", "第七句", "第八句", "第九句", "第十句"
        ])
        XCTAssertGreaterThan(sung[4].time, sung[3].time)
        XCTAssertLessThan(sung[4].time, sung[5].time)
        XCTAssertFalse(sung[5].words.isEmpty)
        XCTAssertEqual(sung[5].time, 11.25, accuracy: 0.001)
    }

    func testStandaloneYRCPreservesMissingRepeatedChorusAndAvoidsDuplicatingWordingVariants() throws {
        // Case 1: Repeated chorus line ("第二句") at 00:09.000 is missing from YRC even though "第二句" appears at 00:03.000.
        let repeatedOriginal = """
        [00:01.000]第一句
        [00:03.000]第二句
        [00:05.000]第三句
        [00:07.000]第四句
        [00:09.000]第二句
        [00:11.000]第六句
        [00:13.000]第七句
        [00:15.000]第八句
        [00:17.000]第九句
        [00:19.000]第十句
        """
        let repeatedYRC = """
        [1000,1000](1000,500,0)第(1500,500,0)一句
        [3000,1000](3000,500,0)第(3500,500,0)二句
        [5000,1000](5000,500,0)第(5500,500,0)三句
        [7000,1000](7000,500,0)第(7500,500,0)四句
        [11250,1000](11250,500,0)第(11750,500,0)六句
        [13250,1000](13250,500,0)第(13750,500,0)七句
        [15250,1000](15250,500,0)第(15750,500,0)八句
        [17250,1000](17250,500,0)第(17750,500,0)九句
        [19250,1000](19250,500,0)第(19750,500,0)十句
        """
        let repeatedResult = LyricsDocument.augmentWithClock(repeatedOriginal, yrc: repeatedYRC)
        XCTAssertEqual(repeatedResult.clock, .standaloneYRC)
        let repeatedSung = LyricsDocument.parse(repeatedResult.text).lines.filter { !$0.text.isEmpty }
        XCTAssertEqual(repeatedSung.count, 10, "Missing second occurrence of a repeated chorus line must be preserved")
        XCTAssertEqual(repeatedSung[4].text, "第二句")
        XCTAssertGreaterThan(repeatedSung[4].time, repeatedSung[3].time)
        XCTAssertLessThan(repeatedSung[4].time, repeatedSung[5].time)

        // Case 2: Same-timestamp wording variant ("春风啊" vs "春风呀") must NOT duplicate the line at 00:03.000.
        let variantOriginal = """
        [00:01.000]第一句
        [00:03.000]春风啊
        [00:05.000]第三句
        [00:07.000]第四句
        """
        let variantYRC = """
        [1000,1000](1000,500,0)第(1500,500,0)一句
        [3000,1000](3000,500,0)春(3500,500,0)风呀
        [5000,1000](5000,500,0)第(5500,500,0)三句
        [7000,1000](7000,500,0)第(7500,500,0)四句
        """
        let variantResult = LyricsDocument.augmentWithClock(variantOriginal, yrc: variantYRC)
        XCTAssertEqual(variantResult.clock, .standaloneYRC)
        let variantSung = LyricsDocument.parse(variantResult.text).lines.filter { !$0.text.isEmpty }
        XCTAssertEqual(variantSung.map(\.text), ["第一句", "春风呀", "第三句", "第四句"],
                       "Wording variant at the same timestamp must not produce duplicate lines")

        // Case 3a: Tightly spaced missing line (00:08.500, only 500ms after matched line 4 ends at 00:08.000).
        let denseOriginal = """
        [00:01.000]第一句
        [00:03.000]第二句
        [00:05.000]第三句
        [00:07.000]第四句
        [00:08.500]紧邻补句
        [00:11.000]第六句
        [00:13.000]第七句
        [00:15.000]第八句
        [00:17.000]第九句
        [00:19.000]第十句
        """
        let denseResult = LyricsDocument.augmentWithClock(denseOriginal, yrc: repeatedYRC)
        XCTAssertEqual(denseResult.clock, .standaloneYRC)
        let denseSung = LyricsDocument.parse(denseResult.text).lines.filter { !$0.text.isEmpty }
        XCTAssertEqual(denseSung.map(\.text), [
            "第一句", "第二句", "第三句", "第四句", "紧邻补句",
            "第六句", "第七句", "第八句", "第九句", "第十句"
        ])

        // Case 3b: Compressed multi-timestamp repeat ([00:05.000][00:09.000]第三句) where 00:05 matches YRC and 00:09 is missing.
        let compressedOriginal = """
        [00:01.000]第一句
        [00:03.000]第二句
        [00:05.000][00:09.000]第三句
        [00:07.000]第四句
        [00:11.000]第六句
        [00:13.000]第七句
        [00:15.000]第八句
        [00:17.000]第九句
        [00:19.000]第十句
        """
        let compressedResult = LyricsDocument.augmentWithClock(compressedOriginal, yrc: repeatedYRC)
        XCTAssertEqual(compressedResult.clock, .standaloneYRC)
        let compressedSung = LyricsDocument.parse(compressedResult.text).lines.filter { !$0.text.isEmpty }
        XCTAssertEqual(compressedSung.map(\.text), [
            "第一句", "第二句", "第三句", "第四句", "第三句",
            "第六句", "第七句", "第八句", "第九句", "第十句"
        ])
    }
}

private final class AMLLMockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, Data))?
    nonisolated(unsafe) static var shouldHang: ((URLRequest) -> Bool)?
    nonisolated(unsafe) static var onStopLoading: ((URLRequest) -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        if Self.shouldHang?(request) == true {
            return
        }
        let (status, data) = Self.handler?(request) ?? (404, Data())
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {
        Self.onStopLoading?(request)
    }
}
