import Foundation
import FrontAMPages
import XCTest
@testable import NeoMusic

final class DiagnosticsLogExporterTests: XCTestCase {
    func testSanitizePreservesPublicCatalogIDsAndAPIPaths() {
        let message = "api.ok channel=eapi profile=playback path=/api/song/enhance/player/url/v1 ms=84 song_id=13800138000 playlist_id=457585183 album_id=34567890 artist_id=6452 source_id=457585183 download_cellular=true account_state=requires_login"
        XCTAssertEqual(DiagnosticsLogExporter.sanitize(message), message)

        let recommendPath = "api.ok channel=eapi profile=recommend path=/api/v3/discovery/recommend/songs ms=112"
        XCTAssertEqual(DiagnosticsLogExporter.sanitize(recommendPath), recommendPath)
    }

    func testSanitizePreservesPlaybackTimingNumbers() {
        let messages = [
            "stream.seek.request target=45.123456",
            "stream.seek.ready elapsed_ms=26.789012 position=45.123456",
            "stream.load.ready elapsed_ms=3.456789 position=12.345678",
            "singalong.crossfade.start to_sing=true automix=false pos=8.951234",
            "route.config_change local=true playing=true before=45.123 after=45.128 engine=45.673 lead_ms=545.2",
            "spatial.recover rebuild=0 raw_audible=12.100 mono_audible=12.340 cursor=12.340 history_end=12.890 lead_ms=550.0",
            "clock.jump prev=12.340123 next=12.110456 diff_ms=-229.667 seq=42 rate=1.000000",
        ]
        for message in messages {
            XCTAssertEqual(DiagnosticsLogExporter.sanitize(message), message)
        }
    }

    func testSanitizeRedactsCredentialsPIIPathsAndURLs() {
        let samples: [(input: String, forbidden: [String])] = [
            (
                "Cookie: MUSIC_U=abcdef0123456789abcdef0123456789; __csrf=deadbeef12345678",
                ["abcdef0123456789", "deadbeef12345678"]
            ),
            (
                "Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9",
                ["eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9"]
            ),
            (
                "uid=99887766 user_id=11223344 owner_id=55667788 nickname=Alice keyword=周杰伦",
                ["99887766", "11223344", "55667788", "Alice", "周杰伦"]
            ),
            (
                "contact alice@example.com phone +86 138 0013 8000 mobile 13800138000 bare 987654321",
                ["alice@example.com", "138 0013 8000", "13800138000", "987654321"]
            ),
            (
                "file /Users/alice/Music/Secret Song.flac and /var/mobile/Containers/Data/song.mp3",
                ["Secret Song.flac", "/Users/alice", "/var/mobile"]
            ),
            (
                "redirect https://music.163.com/song?song_id=12345678&token=secret",
                ["music.163.com", "12345678", "secret"]
            ),
            (
                "opaque 0123456789abcdef0123456789abcdef",
                ["0123456789abcdef0123456789abcdef"]
            ),
            (
                "profile nickname=Alice Smith keyword=Jay Chou Live status=200",
                ["Alice", "Smith", "Jay", "Chou", "Live"]
            ),
        ]

        let pathWithTrailingFields = DiagnosticsLogExporter.sanitize(
            "download.fail file=/var/mobile/Containers/Data/Application/1234/Documents/Music/Song.flac status=403 code=-1009"
        )
        XCTAssertFalse(pathWithTrailingFields.contains("/var/mobile"))
        XCTAssertFalse(pathWithTrailingFields.contains("Song.flac"))
        XCTAssertTrue(pathWithTrailingFields.contains("status=403"))
        XCTAssertTrue(pathWithTrailingFields.contains("code=-1009"))

        let urlWithTrailingFields = DiagnosticsLogExporter.sanitize(
            "stream.fail url=https://m7.music.126.net/private/track.flac?token=secret status=403 ms=92"
        )
        XCTAssertFalse(urlWithTrailingFields.contains("m7.music.126.net"))
        XCTAssertFalse(urlWithTrailingFields.contains("secret"))
        XCTAssertTrue(urlWithTrailingFields.contains("status=403"))
        XCTAssertTrue(urlWithTrailingFields.contains("ms=92"))

        for sample in samples {
            let sanitized = DiagnosticsLogExporter.sanitize(sample.input)
            XCTAssertTrue(sanitized.contains("[REDACTED]"), "Expected redaction for: \(sample.input)")
            for secret in sample.forbidden {
                XCTAssertFalse(sanitized.contains(secret), "Leaked '\(secret)' in: \(sanitized)")
            }
        }
    }

    func testDefaultFilenameFormat() {
        var calendar = Calendar(identifier: .gregorian)
        let tz = TimeZone(secondsFromGMT: 8 * 3600)!
        calendar.timeZone = tz
        let date = calendar.date(from: DateComponents(year: 2026, month: 12, day: 21, hour: 19, minute: 35, second: 42))!
        XCTAssertEqual(
            DiagnosticsLogExporter.defaultFilename(date: date, timeZone: tz),
            "NeoMusic-Diagnostics-20261221-193542.txt"
        )
    }

    func testFormatReportIncludesEnvironmentHeaderAndSanitizedEntries() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let end = start.addingTimeInterval(900)
        let env = DiagnosticsLogExporter.Environment(
            appVersion: "0.3.1",
            buildNumber: "1",
            buildConfiguration: "release",
            osVersion: "iOS 27.0",
            deviceModel: "iPhone17,3",
            deviceIdiom: "phone",
            networkStatus: "wifi",
            accountState: "signed_in",
            wifiQuality: "lossless",
            cellularQuality: "high",
            downloadQuality: "hires",
            downloadAllowsCellular: false,
            immersiveMode: true,
            autoMixEnabled: false,
            songTransition: "crossfade:6s"
        )
        let entries = [
            DiagnosticsLogExporter.Entry(
                date: start.addingTimeInterval(10),
                category: "Network",
                level: "notice",
                message: "api.ok channel=eapi path=/api/v6/playlist/detail ms=95 playlist_id=457585183\nuid=99887766"
            )
        ]

        let report = DiagnosticsLogExporter.formatReport(
            entries: entries, start: start, end: end, limit: DiagnosticsLogExporter.defaultLimit, environment: env
        )
        XCTAssertTrue(report.hasPrefix("NeoMusic diagnostics v2\n"))
        XCTAssertTrue(report.contains("records=1 limit=2000"))
        XCTAssertTrue(report.contains("app=0.3.1 build=1 config=release os=iOS 27.0 device=iPhone17,3 idiom=phone"))
        XCTAssertTrue(report.contains("network=wifi account=signed_in immersive=true automix=false transition=crossfade:6s"))
        XCTAssertTrue(report.contains("quality wifi=lossless cellular=high download=hires download_cellular=false"))
        XCTAssertTrue(report.contains("path=/api/v6/playlist/detail"))
        XCTAssertTrue(report.contains("playlist_id=457585183"))
        XCTAssertFalse(report.contains("99887766"))
    }

    func testWriteAndRemoveTemporaryReport() async throws {
        let root = URL.temporaryDirectory.appending(path: "DiagnosticsExportTest-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let env = DiagnosticsLogExporter.Environment(
            appVersion: "0.3.1",
            buildNumber: "1",
            buildConfiguration: "debug",
            osVersion: "iOS 27.0",
            deviceModel: "iPhone17,3",
            deviceIdiom: "phone",
            networkStatus: "wifi",
            accountState: "signed_out",
            wifiQuality: nil,
            cellularQuality: nil,
            downloadQuality: nil,
            downloadAllowsCellular: nil,
            immersiveMode: false,
            autoMixEnabled: false,
            songTransition: "off"
        )

        let suiteName = "DiagnosticsTransitionSummary-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        XCTAssertEqual(DiagnosticsLogExporter.Environment.songTransitionSummary(from: defaults).transition, "off")
        defaults.set(true, forKey: AppDefaultsKey.songTransitionEnabled)
        defaults.set(SongTransitionStyle.crossfade.rawValue, forKey: AppDefaultsKey.songTransitionStyle)
        defaults.set(8.0, forKey: AppDefaultsKey.crossfadeDuration)
        let xfadeSummary = DiagnosticsLogExporter.Environment.songTransitionSummary(from: defaults)
        XCTAssertFalse(xfadeSummary.autoMixEnabled)
        XCTAssertEqual(xfadeSummary.transition, "crossfade:8s")
        defaults.set(SongTransitionStyle.autoMix.rawValue, forKey: AppDefaultsKey.songTransitionStyle)
        defaults.set(AutoMixThreshold.relaxed.rawValue, forKey: AppDefaultsKey.autoMixThreshold)
        let amSummary = DiagnosticsLogExporter.Environment.songTransitionSummary(from: defaults)
        XCTAssertTrue(amSummary.autoMixEnabled)
        XCTAssertEqual(amSummary.transition, "automix:relaxed")

        let fileURL = try await DiagnosticsLogExporter.writeTemporaryReport(
            window: 60, limit: 50, environment: env, directory: root
        )
        XCTAssertTrue(fileURL.lastPathComponent.hasPrefix("NeoMusic-Diagnostics-"))
        XCTAssertTrue(fileURL.lastPathComponent.hasSuffix(".txt"))
        let content = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertTrue(content.contains("NeoMusic diagnostics v2"))
        XCTAssertTrue(content.contains("account=signed_out"))

        let folder = fileURL.deletingLastPathComponent()
        DiagnosticsLogExporter.removeTemporaryReport(at: fileURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    @MainActor
    func testDiagnosticLabelsStripOwnerAndLocalIdentifiers() {
        XCTAssertEqual(
            LibraryRoute.playlist("netease-playlist:99887766:457585183").diagnosticLabel,
            "playlist playlist_id=457585183"
        )
        XCTAssertEqual(
            LibraryRoute.playlist("home:daily:99887766:2026-12-21").diagnosticLabel,
            "playlist.daily"
        )
        XCTAssertEqual(
            LibraryRoute.album("catalog:album:34567890").diagnosticLabel,
            "album album_id=34567890"
        )
        XCTAssertEqual(
            LibraryRoute.album("folder:/Users/secret/MyAlbum").diagnosticLabel,
            "album"
        )
        XCTAssertEqual(
            LibraryRoute.artist("catalog:artist:6452").diagnosticLabel,
            "artist artist_id=6452"
        )
        XCTAssertEqual(
            AppTab.playlist("netease-playlist:99887766:457585183").diagnosticLabel,
            "playlist playlist_id=457585183"
        )

        let onlineSong = LibrarySongItem(
            id: "netease:99887766:1868553", title: "秘密歌名", artist: "秘密歌手",
            album: "", albumArtist: "", trackNumber: 1, artwork: .missing
        )
        XCTAssertEqual(NowPlayingModel.diagnosticTrackTag(onlineSong), "online song_id=1868553")

        let localSong = LibrarySongItem(
            id: "/Users/alice/Music/Secret.flac", title: "本地秘密", artist: "本地歌手",
            album: "", albumArtist: "", trackNumber: 1, artwork: .missing
        )
        XCTAssertEqual(NowPlayingModel.diagnosticTrackTag(localSong), "local")
    }
}
