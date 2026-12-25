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
}
