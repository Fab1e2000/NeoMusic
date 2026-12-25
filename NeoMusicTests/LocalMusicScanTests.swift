import AVFoundation
import FrontAMPages
import Synchronization
import XCTest
@testable import NeoMusic

final class LocalMusicScanTests: XCTestCase, @unchecked Sendable {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func writeWave(_ url: URL) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4410)!
        buffer.frameLength = 4410
        for index in 0..<4410 { buffer.floatChannelData![0][index] = 0 }
        try file.write(from: buffer)
    }

    func testGB18030SidecarAndImportedLyricsPreserveTextAndTime() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let audio = root.appending(path: "song.wav")
        let sidecar = root.appending(path: "song.lrc")
        try writeWave(audio)
        // “歌𠀀” uses both the two-byte and four-byte forms of GB18030.
        let bytes = Data("[00:01.25]".utf8) + Data([0xB8, 0xE8, 0x95, 0x32, 0x82, 0x36])
        try bytes.write(to: sidecar)
        let reader = LyricsReader(storageDirectory: root.appending(path: "imports"))
        let expected = [LyricsLine(id: 0, time: 1.25, text: "歌𠀀")]
        let local = try await reader.load(songID: "song", audioURL: audio, root: root)
        XCTAssertEqual(local.lines, expected)
        try await reader.importFile(sidecar, songID: "song")
        let imported = try await reader.loadImported(songID: "song")
        XCTAssertEqual(imported?.lines, expected)
    }

    func testImportedUTF16LyricsWithoutBOMKeepTimestampAndText() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "song.lrc")
        let bytes = try XCTUnwrap("[00:01.25]词".data(using: .utf16BigEndian))
        try bytes.write(to: file)
        let reader = LyricsReader(storageDirectory: root.appending(path: "imports"))
        try await reader.importFile(file, songID: "song")
        let imported = try await reader.loadImported(songID: "song")
        XCTAssertEqual(imported?.lines, [LyricsLine(id: 0, time: 1.25, text: "词")])
    }

    func testLyricsTimestampParsesColonCentisecondsAndExplicitHours() {
        let lrc = """
        [00:01:25]Intro
        [01:02:45]Verse
        [01:05:75]Chorus
        [02:15:30]Bridge
        [01:02:125]Millis
        [01:03,45]CommaMinute
        [01:02:03.45]HourDot
        [01:02:04,45]HourComma
        [01:02:05:45]HourColon
        """
        let doc = LyricsDocument.parse(lrc)
        let byText = Dictionary(uniqueKeysWithValues: doc.lines.map { ($0.text, $0.time) })
        XCTAssertEqual(byText["Intro"] ?? -1, 1.25, accuracy: 0.001)
        XCTAssertEqual(byText["Millis"] ?? -1, 62.125, accuracy: 0.001)
        XCTAssertEqual(byText["Verse"] ?? -1, 62.45, accuracy: 0.001)
        XCTAssertEqual(byText["CommaMinute"] ?? -1, 63.45, accuracy: 0.001)
        XCTAssertEqual(byText["Chorus"] ?? -1, 65.75, accuracy: 0.001)
        XCTAssertEqual(byText["Bridge"] ?? -1, 135.30, accuracy: 0.001)
        XCTAssertEqual(byText["HourDot"] ?? -1, 3723.45, accuracy: 0.001)
        XCTAssertEqual(byText["HourComma"] ?? -1, 3724.45, accuracy: 0.001)
        XCTAssertEqual(byText["HourColon"] ?? -1, 3725.45, accuracy: 0.001)
        XCTAssertEqual(
            doc.lines.map(\.text),
            ["Intro", "Millis", "Verse", "CommaMinute", "Chorus", "Bridge", "HourDot", "HourComma", "HourColon"]
        )
    }

    @MainActor
    func testRootUntaggedSingleDoesNotCreateBlankAlbumCardInLibraryOrArtists() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeWave(root.appending(path: "single.wav"))
        let scan = try await LocalMusicScanner().scan(root: root)
        let scannedTrack = try XCTUnwrap(scan.tracks.first)
        XCTAssertEqual(scannedTrack.album, "")
        XCTAssertNil(scannedTrack.albumDirectory)
        XCTAssertTrue(LibraryMetadataPlaceholder.isMissing(""))
        XCTAssertTrue(LibraryMetadataPlaceholder.isMissing("  \n\t "))
        XCTAssertTrue(LibraryMetadataPlaceholder.isMissing(LibraryMetadataPlaceholder.missing))
        XCTAssertFalse(LibraryMetadataPlaceholder.isMissing("Real Album"))

        let suite = "LocalMusicScanTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let rootSingle = LibrarySongItem(
            id: scannedTrack.id,
            title: "Root Single",
            artist: "Solo Artist",
            album: scannedTrack.album,
            albumArtist: "Solo Artist",
            trackNumber: 1,
            artwork: .missing,
            albumDirectory: scannedTrack.albumDirectory
        )
        let whitespaceSingle = LibrarySongItem(
            id: "whitespace.wav",
            title: "Whitespace Single",
            artist: "Solo Artist",
            album: "   ",
            albumArtist: "Solo Artist",
            trackNumber: 1,
            artwork: .missing
        )
        let albumTrack = LibrarySongItem(
            id: "Real Album/track.wav",
            title: "Album Track",
            artist: "Solo Artist",
            album: "Real Album",
            albumArtist: "Solo Artist",
            trackNumber: 1,
            artwork: .missing,
            albumDirectory: "Real Album"
        )
        let songLibrary = SongLibrary(songs: [rootSingle, whitespaceSingle, albumTrack], defaults: defaults)
        XCTAssertEqual(songLibrary.albumIndex.items.map(\.title), ["Real Album"])

        let preferences = LibraryArtistPreferences(defaults: defaults)
        preferences.registerLocalCredits(in: songLibrary.localSongs)
        let bogusBlankAlbum = LibraryShelfItem(
            id: rootSingle.albumID,
            title: "",
            subtitle: "Solo Artist",
            artwork: .missing,
            route: .album(rootSingle.albumID)
        )
        let onlineBlankAlbumTrack = LibrarySongItem(
            id: "netease:1:500",
            title: "Online Untitled Album Track",
            artist: "Online Artist",
            album: "",
            albumArtist: "Online Artist",
            trackNumber: 1,
            artwork: .missing,
            onlineAlbumID: 999,
            artistReferences: [.init(id: "catalog:artist:77", name: "Online Artist")]
        )
        let entries = LibraryArtistCatalog.make(
            local: songLibrary.localSongs,
            online: [onlineBlankAlbumTrack],
            subscribed: [],
            albums: songLibrary.albumIndex.items + [bogusBlankAlbum],
            owner: "1",
            preferences: preferences,
            downloadedID: { _ in nil }
        )
        let localArtist = try XCTUnwrap(entries.first { $0.name == "Solo Artist" })
        XCTAssertEqual(localArtist.songs.count, 3)
        XCTAssertEqual(localArtist.albums.map(\.title), ["Real Album"])

        let onlineArtist = try XCTUnwrap(entries.first { $0.name == "Online Artist" })
        XCTAssertEqual(onlineArtist.songs.map(\.id), [onlineBlankAlbumTrack.id])
        XCTAssertTrue(onlineArtist.albums.isEmpty)
    }

    func testKnownFileScanDoesNotReadOtherAudioFiles() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "new.wav")
        try writeWave(file)
        let cover = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRz8AAAAASUVORK5CYII=")!
        try cover.write(to: root.appending(path: "cover.png"))
        try Data("invalid".utf8).write(to: root.appending(path: "unrelated.wav"))
        let result = try await LocalMusicScanner().scan(root: root, files: [file])
        XCTAssertEqual(result.tracks.map(\.id), ["new.wav"])
        XCTAssertEqual(result.tracks.first?.artworkData, cover)
        XCTAssertTrue(result.failures.isEmpty)
    }

    func testMetadataOnlyLoadsValuesUsedByTheLibrary() async throws {
        let loads = Mutex<[String: Int]>([:])
        func item(_ id: String, key: String, value: String = "", data: Data? = nil) -> AVMetadataItem {
            let properties = AVMutableMetadataItem()
            properties.keySpace = .common
            properties.key = key as NSString
            return AVMetadataItem(propertiesOf: properties) { request in
                loads.withLock { $0[id, default: 0] += 1 }
                if let data { request.respond(value: data as NSData) }
                else { request.respond(value: value as NSString) }
            }
        }
        var metadata = LocalAudioMetadata()
        let cover = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRz8AAAAASUVORK5CYII=")!
        let entries = [
            item("title", key: "title", value: " First Title "),
            item("duplicate title", key: "title", value: "Second Title"),
            item("unused comment", key: "description", value: "Comment"),
            item("first artist", key: "artist", value: "First Artist"),
            item("repeated artist", key: "artist", value: "First Artist"),
            item("second artist", key: "artist", value: "Second Artist"),
            item("album artist", key: "albumartist", value: "Album Artist"),
            item("bad year", key: "year", value: "invalid"),
            item("release year", key: "year", value: "2026-12-02"),
            item("track", key: "trkn", data: Data([0, 0, 0, 7])),
            item("disc", key: "disk", value: "2/3"),
            item("cover", key: "artwork", data: cover),
            item("duplicate cover", key: "artwork", data: cover),
        ]
        try await LocalAudioMetadataReader.applyMetadata(entries, to: &metadata)

        XCTAssertEqual(metadata.title, "First Title")
        XCTAssertEqual(metadata.artist, "First Artist / Second Artist")
        XCTAssertEqual(metadata.albumArtist, "Album Artist")
        XCTAssertEqual(metadata.year, 2026)
        XCTAssertEqual(metadata.trackNumber, 7)
        XCTAssertEqual(metadata.discNumber, 2)
        XCTAssertEqual(metadata.artworkData, cover)
        XCTAssertEqual(loads.withLock { $0 }, [
            "title": 1, "first artist": 1, "repeated artist": 1, "second artist": 1,
            "album artist": 1, "bad year": 1, "release year": 1, "track": 1, "disc": 1, "cover": 1,
        ])
    }

    func testFLACVorbisTrackNumberUsesTagInsteadOfFilename() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var bytes = Data(base64Encoded: "ZkxhQwAAACIDIAMgAAANAAANAfQA8AAAAyBq0A9H2K1PEgBbIrLKpI94hAAAQAwAAABMYXZmNjMuMS4xMDICAAAAEAAAAFRSQUNLTlVNQkVSPTcvMTIUAAAAZW5jb2Rlcj1MYXZmNjMuMS4xMDL/+HQIAAMf9wAAAEr4")!
        bytes[42] &= 0x7f
        bytes.insert(contentsOf: [0x81, 0, 0x20, 0] + Array(repeating: UInt8(0), count: 8192), at: 110)
        try bytes.write(to: root.appendingPathComponent("99 unrelated filename.flac"))
        let result = try await LocalMusicScanner().scan(root: root)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(result.tracks.count, 1)
        XCTAssertEqual(result.tracks.first?.trackNumber, 7)
    }

    func testRecursiveScanStableIdentityFallbackAndRemoval() async throws {
        let documents = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: documents) }
        let root = try LocalMusicScanner.prepareDirectory(documents: documents)
        let nested = root.appendingPathComponent("album/disc", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let audio = nested.appendingPathComponent("Song.wav")
        try writeWave(audio)
        try writeWave(root.appendingPathComponent(".hidden.wav"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link.wav"), withDestinationURL: audio)
        let cover = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRz8AAAAASUVORK5CYII=")!
        try cover.write(to: nested.appendingPathComponent("cover.jpg"))
        try Data().write(to: root.appendingPathComponent("unsupported.ogg"))
        for name in ["Song.lrc", "album.json", "booklet.jpg", "readme.txt", ".DS_Store"] {
            try Data("companion".utf8).write(to: root.appendingPathComponent(name))
        }
        let scanner = LocalMusicScanner()
        let result = try await scanner.scan(root: root)
        XCTAssertEqual(result.tracks.count, 1)
        XCTAssertEqual(result.tracks.first?.id, "album/disc/Song.wav")
        XCTAssertEqual(result.tracks.first?.title, "Song")
        XCTAssertEqual(result.tracks.first?.artist, "未知艺人")
        XCTAssertEqual(result.tracks.first?.artworkData, cover)
        XCTAssertEqual(result.unsupportedCount, 1)
        let repeated = try await scanner.scan(root: root)
        XCTAssertEqual(repeated.tracks, result.tracks)
        try FileManager.default.removeItem(at: audio)
        let removed = try await scanner.scan(root: root)
        XCTAssertTrue(removed.tracks.isEmpty)
    }

    func testRootAliasProducesSameRelativeIdentityAndPlayableURL() async throws {
        let parent = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: parent) }
        let root = try LocalMusicScanner.prepareDirectory(documents: parent)
        let nested = root.appendingPathComponent("专辑/Disc 1", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try writeWave(nested.appendingPathComponent("曲目.wav"))
        let alias = parent.appendingPathComponent("a-much-longer-root-alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        let scanner = LocalMusicScanner()
        let direct = try await scanner.scan(root: root)
        let aliased = try await scanner.scan(root: alias)
        XCTAssertEqual(aliased.tracks, direct.tracks)
        let id = try XCTUnwrap(aliased.tracks.first?.id)
        XCTAssertEqual(id, "专辑/Disc 1/曲目.wav")
        let playable = try await AVURLAsset(url: alias.appendingPathComponent(id)).load(.isPlayable)
        XCTAssertTrue(playable)
    }

    func testPrivateSymlinkedRootScansInstructionsAndTopLevelCovers() async throws {
        let parent = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appending(path: "NeoMusicScan-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let root = try LocalMusicScanner.prepareDirectory(documents: parent)
        let cover = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRz8AAAAASUVORK5CYII=")!
        try cover.write(to: root.appending(path: "cover.png"))
        let song = root.appending(path: "曲目.wav")
        try writeWave(song)
        let scanner = LocalMusicScanner()
        let full = try await scanner.scan(root: root)
        XCTAssertEqual(full.tracks.map(\.id), ["曲目.wav"])
        XCTAssertEqual(full.tracks.first?.artworkData, cover)
        let selected = try await scanner.scan(root: root, files: [song])
        XCTAssertEqual(selected.tracks.map(\.id), ["曲目.wav"])
    }

    func testIncrementalFolderIdentityAndFailedFilePreservation() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        for path in ["b/Album", "a/Album"] {
            let directory = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try writeWave(directory.appendingPathComponent("song.wav"))
        }
        let scanner = LocalMusicScanner()
        let first = try await scanner.scan(root: root)
        XCTAssertEqual(first.tracks.compactMap(\.albumDirectory), ["a/Album", "b/Album"])
        XCTAssertTrue(first.tracks.allSatisfy { $0.album == "Album" })
        let selectedFiles = first.tracks.reversed().map { root.appending(path: $0.id) }
        let selected = try await scanner.scan(root: root, files: selectedFiles)
        XCTAssertEqual(selected.tracks.map(\.id), first.tracks.map(\.id))
        let second = try await scanner.scan(root: root, previousTracks: first.tracks)
        XCTAssertEqual(second.reusedCount, 2)
        try Data("bad cover".utf8).write(to: root.appendingPathComponent("a/Album/Cover.JPG"))
        let changedCover = try await scanner.scan(root: root, previousTracks: second.tracks)
        XCTAssertEqual(changedCover.reusedCount, 1)
        XCTAssertEqual(changedCover.tracks.count, 2)
        XCTAssertTrue(changedCover.failures.isEmpty)
        try Data("corrupt".utf8).write(to: root.appendingPathComponent("a/Album/song.wav"))
        let failed = try await scanner.scan(root: root, previousTracks: second.tracks)
        XCTAssertEqual(failed.failures, ["a/Album/song.wav"])
        XCTAssertEqual(failed.tracks.count, 2)
        try FileManager.default.removeItem(at: root.appendingPathComponent("a/Album/song.wav"))
        let removed = try await scanner.scan(root: root, previousTracks: failed.tracks)
        XCTAssertEqual(removed.tracks.count, 1)
    }

    func testDirectoryCoverChangeUpdatesEveryTrackInThatDirectory() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        for filename in ["a.wav", "b.wav"] { try writeWave(root.appending(path: filename)) }
        let cover = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRz8AAAAASUVORK5CYII=")!
        let scanner = LocalMusicScanner()
        let withoutCover = try await scanner.scan(root: root)
        XCTAssertEqual(withoutCover.tracks.map(\.artworkData), [nil, nil])

        let coverURL = root.appending(path: "FOLDER.PNG")
        try cover.write(to: coverURL)
        let withCover = try await scanner.scan(root: root, previousTracks: withoutCover.tracks)
        XCTAssertEqual(withCover.tracks.map(\.artworkData), [cover, cover])
        try FileManager.default.removeItem(at: coverURL)
        let removed = try await scanner.scan(root: root, previousTracks: withCover.tracks)
        XCTAssertEqual(removed.tracks.map(\.artworkData), [nil, nil])
    }

    func testProductionScanExternalizesNewAndRetainedArtworkBeforeReturning() async throws {
        let temporary = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let root = temporary.appending(path: "Music")
        let artwork = temporary.appending(path: "tracks.json.startup")
        let cover = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRz8AAAAASUVORK5CYII=")!
        for directory in ["Album A", "Album B"] {
            let album = root.appending(path: directory)
            try FileManager.default.createDirectory(at: album, withIntermediateDirectories: true)
            try cover.write(to: album.appending(path: "FOLDER.PNG"))
            for file in ["a.wav", "b.wav"] { try writeWave(album.appending(path: file)) }
        }
        let scanner = LocalMusicScanner()
        let result = try await scanner.scan(root: root, artworkDirectory: artwork)
        XCTAssertEqual(result.tracks.count, 4)
        XCTAssertTrue(result.tracks.allSatisfy { $0.artworkData == nil })
        let key = try XCTUnwrap(result.tracks.first?.artworkKey)
        XCTAssertEqual(result.tracks.compactMap(\.artworkKey), Array(repeating: key, count: 4))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: artwork.path), [key + ".image"])
        XCTAssertEqual(try Data(contentsOf: artwork.appending(path: key + ".image")), cover)

        var legacy = try XCTUnwrap(result.tracks.first)
        legacy.artworkData = cover
        legacy.artworkKey = nil
        try Data("broken audio".utf8).write(to: root.appending(path: legacy.id))
        let retained = try await scanner.scan(root: root, previousTracks: [legacy], artworkDirectory: artwork)
        XCTAssertEqual(retained.failures, [legacy.id])
        XCTAssertTrue(retained.tracks.allSatisfy { $0.artworkData == nil && $0.artworkKey == key })
        let selected = root.appending(path: "Album B/a.wav")
        let incremental = try await scanner.scan(root: root, files: [selected], artworkDirectory: artwork)
        XCTAssertEqual(incremental.tracks.map(\.id), ["Album B/a.wav"])
        XCTAssertNil(incremental.tracks.first?.artworkData)
        XCTAssertEqual(incremental.tracks.first?.artworkKey, key)
    }

    func testScanArtworkFailureAndCancelledIndexCommitPreserveCommittedBytes() async throws {
        let temporary = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let root = temporary.appending(path: "Music")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try writeWave(root.appending(path: "song.wav"))
        let cover = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRz8AAAAASUVORK5CYII=")!
        try cover.write(to: root.appending(path: "cover.png"))
        let url = temporary.appending(path: "tracks.json")
        let cache = LocalLibraryTrackCache()
        try await cache.write([], to: url)
        let committed = try Data(contentsOf: url)
        let artwork = url.appendingPathExtension("startup")
        try Data().write(to: artwork)
        let scanner = LocalMusicScanner()
        do {
            _ = try await scanner.scan(root: root, artworkDirectory: artwork)
            XCTFail("An artwork write failure must abort the scan")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: url), committed)

        try FileManager.default.removeItem(at: artwork)
        let result = try await scanner.scan(root: root, artworkDirectory: artwork)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await cache.write(result.tracks, to: url)
        }
        do {
            _ = try await cancelled.value
            XCTFail("Cancellation must stop index replacement")
        } catch is CancellationError {}
        XCTAssertEqual(try Data(contentsOf: url), committed)
    }

    func testCorruptAudioReportedAndMissingRootThrows() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("broken".utf8).write(to: root.appendingPathComponent("broken.mp3"))
        let scanner = LocalMusicScanner()
        let result = try await scanner.scan(root: root)
        XCTAssertEqual(result.failures, ["broken.mp3"])
        XCTAssertTrue(result.tracks.isEmpty)
        do {
            _ = try await scanner.scan(root: root.appendingPathComponent("missing"))
            XCTFail("Missing root must not publish an empty successful scan")
        } catch {}
    }

    func testCancelledScanThrows() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await LocalMusicScanner().scan(root: root)
        }
        do { _ = try await task.value; XCTFail("Cancellation must propagate") }
        catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
    }
}

final class LocalLibraryTrackCacheTests: XCTestCase, @unchecked Sendable {
    private func tracks() -> [LocalTrack] {
        let artwork = Data(repeating: 137, count: 32_000)
        return (0..<3).map { index in
            LocalTrack(id: "album/\(index).flac", title: "Song \(index)", artist: "Artist", album: "Album",
                       albumArtist: "Album artist", trackNumber: index + 1, duration: 123,
                       artworkData: index == 2 ? nil : artwork, addedDate: Date(timeIntervalSince1970: 100),
                       albumDirectory: "album", discNumber: 2,
                       fingerprint: LocalFileFingerprint(version: 1, size: 200, modified: .distantPast, covers: ["cover.jpg|100"]))
        }
    }

    func testMetadataIndexSharesArtworkWithoutEmbeddingImageBytes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("tracks.sqlite")
        let original = tracks()
        let cache = LocalLibraryTrackCache()
        try await cache.prepare(documents: directory, store: directory)
        let saved = try await cache.write(original, to: url)
        let artworkDirectory = LocalLibraryTrackCache.artworkDirectory(for: url)
        let files = try FileManager.default.contentsOfDirectory(at: artworkDirectory, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.filter { $0.pathExtension == "image" }.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: artworkDirectory.appendingPathComponent("snapshot.json").path))
        let index = try Data(contentsOf: url)
        XCTAssertLessThan(index.count, 32_000)
        XCTAssertTrue(saved.allSatisfy { $0.artworkData == nil })
        XCTAssertEqual(saved[0].artworkKey, saved[1].artworkKey)
        for (input, output) in zip(original, saved) {
            var expected = input
            expected.artworkData = nil
            expected.artworkKey = output.artworkKey
            XCTAssertEqual(output, expected)
            if let key = output.artworkKey {
                XCTAssertEqual(try Data(contentsOf: artworkDirectory.appendingPathComponent(key + ".image")), input.artworkData)
            }
        }
        let restored = try await LocalLibraryTrackCache().read(from: url)
        XCTAssertEqual(restored, saved)
        try FileManager.default.removeItem(at: url)
        let missing = try await cache.read(from: url)
        XCTAssertNil(missing)
    }

    func testMissingImageDoesNotBlockMetadataRestoreAndIsRepairedByScan() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("tracks.sqlite")
        let cache = LocalLibraryTrackCache()
        try await cache.prepare(documents: directory, store: directory)
        let saved = try await cache.write(tracks(), to: url)
        let key = try XCTUnwrap(saved[0].artworkKey)
        let artworkDirectory = LocalLibraryTrackCache.artworkDirectory(for: url)
        try FileManager.default.removeItem(at: artworkDirectory.appendingPathComponent(key + ".image"))
        let restored = try await LocalLibraryTrackCache().read(from: url)
        XCTAssertEqual(restored, saved, "Startup must read metadata independently of image availability")
        let reusable = await cache.reusableTracks(saved, at: url)
        XCTAssertNil(reusable[0].fingerprint)
        XCTAssertNil(reusable[1].fingerprint)
        XCTAssertEqual(reusable[2].fingerprint, saved[2].fingerprint)
        let repaired = try await cache.write(tracks(), to: url)
        XCTAssertEqual(repaired, saved)
        XCTAssertEqual(try Data(contentsOf: artworkDirectory.appendingPathComponent(key + ".image")), tracks()[0].artworkData)
    }

    func testCorruptIndexAndUnwritableArtworkReportFailureWithoutReplacingMetadata() async throws {
        let documents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: documents) }
        let url = documents.appendingPathComponent("tracks.sqlite")
        let artworkDirectory = LocalLibraryTrackCache.artworkDirectory(for: url)
        let cache = LocalLibraryTrackCache()
        try await cache.prepare(documents: documents, store: documents)
        let original = Data("broken index".utf8)
        try original.write(to: url)
        do { _ = try await cache.read(from: url); XCTFail("Corrupt index must report failure") }
        catch is LocalTrackSQLiteStore.StoreError {} catch { XCTFail("Unexpected error: \(error)") }
        try Data().write(to: artworkDirectory)
        do { try await cache.write(tracks(), to: url); XCTFail("Artwork failure must propagate") }
        catch {}
        XCTAssertEqual(try Data(contentsOf: url), original)
        try FileManager.default.removeItem(at: artworkDirectory)
        let written = try await cache.write(tracks(), to: url)
        let restored = try await cache.read(from: url)
        XCTAssertEqual(restored, written)
    }

    func testCancelledCacheWorkLeavesExistingFileUntouched() async throws {
        let documents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: documents) }
        let cache = LocalLibraryTrackCache()
        try await cache.prepare(documents: documents, store: documents)
        let url = documents.appendingPathComponent("tracks.sqlite")
        let original = Data("original bytes".utf8)
        try original.write(to: url)
        let write = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await cache.write([], to: url)
        }
        do { try await write.value; XCTFail("Cancellation must propagate before write") }
        catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(try Data(contentsOf: url), original)
        let read = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await cache.read(from: url)
        }
        do { _ = try await read.value; XCTFail("Cancellation must propagate before decode") }
        catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
    }

    func testLegacyTracksJSONMigratesToSQLiteAndRemovesOldFile() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let legacyURL = directory.appendingPathComponent("tracks.json")
        let sqliteURL = directory.appendingPathComponent("tracks.sqlite")
        let original = tracks()
        try JSONEncoder().encode(original).write(to: legacyURL)

        let cache = LocalLibraryTrackCache()
        let legacyRead = try await cache.read(from: sqliteURL)
        let restoredFromLegacy = try XCTUnwrap(legacyRead)
        XCTAssertEqual(restoredFromLegacy.map(\.id), original.map(\.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyURL.path))
        let migrated = try await cache.write(restoredFromLegacy, to: sqliteURL)
        XCTAssertTrue(migrated.allSatisfy { $0.artworkData == nil })
        XCTAssertTrue(FileManager.default.fileExists(atPath: sqliteURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyURL.path))
        let reloaded = try await LocalLibraryTrackCache().read(from: sqliteURL)
        XCTAssertEqual(reloaded, migrated)
    }

    func testIncrementalSQLiteDiffUpsertsAndDeletesOnlyChangedTracks() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("tracks.sqlite")
        let cache = LocalLibraryTrackCache()
        let initial = tracks()
        let saved = try await cache.write(initial, to: url)

        var modified = saved
        modified[1] = LocalTrack(
            id: saved[1].id, title: "Updated Song 1", artist: saved[1].artist, album: saved[1].album,
            albumArtist: saved[1].albumArtist, trackNumber: saved[1].trackNumber, duration: 456,
            artworkData: nil, addedDate: saved[1].addedDate, albumDirectory: saved[1].albumDirectory,
            discNumber: saved[1].discNumber, fingerprint: saved[1].fingerprint,
            artworkKey: saved[1].artworkKey, artworkBackdrop: saved[1].artworkBackdrop, year: 2025
        )
        modified.remove(at: 2)
        modified.append(LocalTrack(
            id: "album/3.flac", title: "Song 3", artist: "Artist", album: "Album",
            albumArtist: "Album artist", trackNumber: 4, duration: 200, artworkData: nil,
            addedDate: Date(timeIntervalSince1970: 200), albumDirectory: "album", discNumber: 1,
            fingerprint: nil, artworkKey: nil, artworkBackdrop: nil, year: 2026
        ))

        let persisted = try await cache.write(modified, to: url)
        let restored = try await LocalLibraryTrackCache().read(from: url)
        XCTAssertEqual(restored, persisted)
        XCTAssertEqual(restored?.map(\.id), ["album/0.flac", "album/1.flac", "album/3.flac"])
        XCTAssertEqual(restored?[1].title, "Updated Song 1")
        XCTAssertEqual(restored?[1].year, 2025)
        XCTAssertEqual(restored?[2].title, "Song 3")
    }
}
