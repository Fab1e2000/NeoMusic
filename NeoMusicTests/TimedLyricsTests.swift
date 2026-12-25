import XCTest
import UIKit
@testable import FrontAMPlayer
@testable import NeoMusic

final class TimedLyricsTests: XCTestCase {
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
        let window = try XCTUnwrap(scene.keyWindow)
        let host = UIView(frame: CGRect(x: 0, y: 120, width: 320, height: 76))
        host.backgroundColor = .black
        window.addSubview(host)
        defer { host.removeFromSuperview() }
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
        try await Task.sleep(for: .milliseconds(150))
        appearance.animated = true
        appearance.focused = true
        appearance.distanceBlurRadius = 0
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: host.bounds.size, format: format)
        var peaks: [UInt8] = []
        for _ in 0..<24 {
            try await Task.sleep(for: .milliseconds(12))
            let image = renderer.image { _ in
                host.drawHierarchy(in: host.bounds, afterScreenUpdates: false)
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
}

private final class AMLLMockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (status, data) = Self.handler?(request) ?? (404, Data())
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
