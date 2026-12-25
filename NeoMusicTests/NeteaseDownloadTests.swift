import Foundation
import Observation
import Synchronization
import XCTest
@testable import NeoMusic

final class NeteaseDownloadTests: XCTestCase, @unchecked Sendable {
    private struct Saved: Codable {
        var records: [NeteaseDownloadRecord] = []
        var collections: [NeteaseDownloadCollection] = []
        var jobs: [NeteaseDownloadJob] = []
    }
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url.standardizedFileURL
    }
    private func saved(_ id: Int64 = 1) throws -> NeteaseSavedSession {
        try .init(profile: .init(userID: id, nickname: "User", avatarURL: nil), credential: .init(musicU: "test-secret"))
    }
    private func song(_ id: Int64 = 12) -> NeteaseDownloadSong {
        .init(song: .init(id: id, title: "Song", artist: "Artist", album: "Album", artworkURL: nil, duration: 60, albumID: 3),
              albumArtist: "Album Artist", trackNumber: 2, discNumber: 1)
    }
    private func client(_ responses: [String]) -> NeteaseMusicClient {
        let session = NeteaseReplySequenceProtocol.session(responses)
        addTeardownBlock { session.invalidateAndCancel() }
        return NeteaseMusicClient(transport: NeteaseAccountClient(session: session))
    }
    @MainActor private func store(_ root: URL, transport override: NeteaseDownloadTransport? = nil,
                                  responses: [String] = [], processor: NeteaseDownloadStore.Processor? = nil, writer: NeteaseDownloadStore.IndexWriter? = nil) -> NeteaseDownloadStore {
        let suite = "download-tests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let configuration = URLSessionConfiguration.ephemeral
        let transport = override ?? NeteaseDownloadTransport(spool: root.appending(path: "Transfers"), configuration: configuration)
        let ownsTransport = override == nil
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            if ownsTransport { transport.invalidate() }
        }
        return NeteaseDownloadStore(client: client(responses), directory: root, musicDirectory: root.appending(path: "Music"),
            defaults: defaults, transport: transport, process: processor ?? { file, _, _, staging in
                let output = staging.appending(path: "processed.flac")
                try FileManager.default.copyItem(at: file, to: output)
                return output
            }, writeIndex: writer ?? NeteaseDownloadStore.writeIndexFile)
    }
    private func persist(_ snapshot: Saved, root: URL) throws {
        try JSONEncoder().encode(snapshot).write(to: root.appending(path: "index.json"))
    }
    @MainActor private func account(downloads: NeteaseDownloadStore,
                                   read: @escaping @MainActor () async throws -> NeteaseSavedSession?) -> NeteaseAccount {
        NeteaseAccount(readSession: read, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in .init(userID: 1, nickname: "User", avatarURL: nil) },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {}, downloads: downloads)
    }
    private func stage(_ root: URL, owner: Int64 = 1, expectedSize: Int64? = nil) throws -> NeteaseDownloadJob {
        var job = NeteaseDownloadJob(id: UUID(), ownerID: owner, metadata: song(), requestedQuality: .lossless,
                                    actualQuality: .lossless, type: "flac", expectedSize: expectedSize)
        job.stagedFilename = job.id.uuidString + ".transfer"
        let spool = root.appending(path: "Transfers")
        try FileManager.default.createDirectory(at: spool, withIntermediateDirectories: true)
        try Data("fLaC-fixture".utf8).write(to: spool.appending(path: job.stagedFilename!))
        return job
    }
    @MainActor func testRestoredIndividualJobDoesNotDriveAlbumOrPlaylistProgress() async throws {
        let root = try directory()
        var individual = NeteaseDownloadJob(id: UUID(), ownerID: 1, metadata: song(), requestedQuality: .lossless)
        individual.isSongSelection = true
        let legacy = NeteaseDownloadJob(id: UUID(), ownerID: 1, metadata: song(99), requestedQuality: .lossless)
        let collections = [NeteaseDownloadCollection.Kind.album, .playlist].map {
            NeteaseDownloadCollection(kind: $0, id: 3, ownerID: 1, title: "Collection", artist: "",
                                      orderedSongIDs: [12, 99])
        }
        try persist(Saved(collections: collections, jobs: [individual, legacy]), root: root)
        let store = store(root)
        let app = AppContainer()
        let integration = DownloadMusicIntegration(account: account(downloads: store, read: { nil }), container: app)
        var bridge = OnlineBridge()
        integration.connect(into: &bridge)
        app.installOnlineBridge(bridge)
        await store.restore()
        for route in [LibraryRoute.album("catalog:album:3"), .playlist("home:playlist:3")] {
            let summary = try XCTUnwrap(app.downloads.collectionState(of: route))
            XCTAssertEqual(summary.totalCount, 2)
            XCTAssertEqual(summary.activeCount, 1)
        }
        XCTAssertTrue(store.isSongSelection(12))
        XCTAssertFalse(store.isSongSelection(99))
        withExtendedLifetime(integration) {}
    }

    @MainActor func testDownloadDefaultsAndSettingsPersist() throws {
        let root = try directory(), suite = UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
        let transport = NeteaseDownloadTransport(spool: root, configuration: .ephemeral)
        defer {
            defaults.removePersistentDomain(forName: suite)
            transport.invalidate()
        }
        let store = NeteaseDownloadStore(directory: root, defaults: defaults, transport: transport)
        XCTAssertEqual(store.quality, .lossless); XCTAssertTrue(store.allowsCellular)
        store.quality = .hiRes; store.allowsCellular = false
        XCTAssertEqual(defaults.string(forKey: "netease.download.quality"), "hires")
        XCTAssertFalse(defaults.bool(forKey: "netease.download.cellular"))
    }
    @MainActor func testConcurrentStartupRestorePublishesOneSnapshot() async throws {
        let root = try directory(), store = store(root)
        var publications = 0
        store.onRecordsChanged = { publications += 1 }
        async let first: Void = store.restore()
        async let second: Void = store.restore()
        _ = await (first, second)
        XCTAssertTrue(store.isRestored)
        XCTAssertEqual(publications, 1)
    }

    @MainActor func testRecordPathLookupRefreshesWhenRestoringDownloads() async throws {
        let root = try directory(), store = store(root)
        let path = "网易云/Album/shared.flac"
        let records = [Int64(12), 13].map {
            NeteaseDownloadRecord(metadata: song($0), relativePath: path, lyricsRelativePath: nil,
                                  quality: .lossless, downloadedAt: Date(), ownerID: 1)
        }
        try persist(Saved(records: records), root: root)

        XCTAssertNil(store.recordedSongID(at: path))
        let changes = Mutex(0)
        withObservationTracking {
            XCTAssertNil(store.recordedSongID(at: path))
        } onChange: {
            changes.withLock { $0 += 1 }
        }
        await store.restore()

        let expected = try XCTUnwrap(store.records.values.first { $0.relativePath == path }?.songID)
        XCTAssertEqual(changes.withLock { $0 }, 1)
        XCTAssertEqual(store.recordedSongID(at: path), expected)
        XCTAssertNil(store.recordedSongID(at: "Imported.flac"))

        let app = AppContainer()
        let integration = DownloadMusicIntegration(account: account(downloads: store) { nil }, container: app)
        var bridge = OnlineBridge()
        integration.connect(into: &bridge)
        app.installOnlineBridge(bridge)
        withExtendedLifetime(integration) {
            XCTAssertEqual(app.catalog.downloadedOnlineSongID?(path), expected)
            XCTAssertEqual(app.catalog.downloadedOnlineSongID?("netease:1:13"), 13)
            XCTAssertNil(app.catalog.downloadedOnlineSongID?("Imported.flac"))
        }
    }

    @MainActor func testCellularRestrictionOnlyChangesWaitingPresentation() throws {
        let store = store(try directory())
        store.allowsCellular = false
        store.updateNonCellularPath(unavailable: true)
        XCTAssertEqual(store.presentationState(.queued), .waiting)
        XCTAssertEqual(store.presentationState(.downloading(0.4)), .waiting)
        XCTAssertEqual(store.presentationState(.processing), .processing)
        XCTAssertEqual(store.presentationState(.downloaded), .downloaded)
        XCTAssertEqual(store.presentationState(.failed("Failure")), .failed("Failure"))

        store.updateNonCellularPath(unavailable: false)
        XCTAssertEqual(store.presentationState(.downloading(0.4)), .downloading(0.4))
        store.updateNonCellularPath(unavailable: true)
        store.allowsCellular = true
        XCTAssertEqual(store.presentationState(.queued), .queued)
    }

    @MainActor func testTransportDrainsOldCallbacksBeforeReusingJobID() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PendingDownloadProtocol.self]
        let transport = NeteaseDownloadTransport(spool: try directory(), configuration: configuration)
        let url = try XCTUnwrap(URL(string: "https://download.invalid/pending"))
        let id = UUID()
        var cancellations: [UUID] = []
        transport.onEvent = { event in
            if case let .failed(job, _, cancelled) = event, cancelled { cancellations.append(job) }
        }

        transport.start(id: id, url: url, allowsCellular: true)
        await transport.cancel(ids: [id])
        XCTAssertEqual(cancellations, [id])

        transport.start(id: id, url: url, allowsCellular: false)
        let active = await transport.activeTransferPolicies()
        XCTAssertEqual(active, [id: false])
        XCTAssertEqual(cancellations, [id])

        await transport.cancel(ids: [id])
        XCTAssertEqual(cancellations, [id, id])
        let remaining = await transport.activeTransferPolicies()
        XCTAssertTrue(remaining.isEmpty)
    }

    @MainActor func testUnreadableDownloadIndexReportsFailureAndCanReadRepairedIndex() async throws {
        let root = try directory(), store = store(root)
        let index = root.appending(path: "index.json")
        let original = Data("incomplete".utf8)
        try original.write(to: index)
        let account = account(downloads: store) { try self.saved() }
        let app = AppContainer()
        let integration = DownloadMusicIntegration(account: account, container: app)
        var bridge = OnlineBridge()
        integration.connect(into: &bridge)
        app.installOnlineBridge(bridge)
        await account.restoreCachedContent()
        await integration.restore()

        XCTAssertEqual(account.profile?.userID, 1)
        XCTAssertNil(store.userID)
        XCTAssertNotNil(app.downloads.storageRestoreError)
        XCTAssertEqual(try Data(contentsOf: index), original)

        var requestsLogin = false
        integration.requestLogin = { requestsLogin = true }
        let online = LibrarySongItem(id: "netease:1:12", title: "Song", artist: "Artist", album: "Album",
                                     albumArtist: "Artist", trackNumber: 1, artwork: .missing)
        LibraryNetworkAccess.$override.withValue(.init(isOffline: { false }, reportOffline: { XCTFail() })) {
            app.downloads.download([online])
        }
        XCTAssertFalse(requestsLogin)
        XCTAssertEqual(app.toasts.current?.toast.title, app.downloads.storageRestoreError)

        try persist(Saved(), root: root)
        await app.downloads.retryStorageRestore?()
        XCTAssertTrue(store.isRestored)
        XCTAssertEqual(store.userID, 1)
        XCTAssertNil(app.downloads.storageRestoreError)
    }
    @MainActor func testTrialAndWrongIdentityFallBackToCompleteSource() async throws {
        let client = client([
            #"{"code":200,"data":{"id":12,"url":"https://example.com/trial","level":"hires","type":"ncm","freeTrialInfo":{}}}"#,
            #"{"code":200,"data":{"id":99,"url":"https://example.com/wrong","level":"lossless","type":"flac"}}"#,
            #"{"code":200,"data":{"id":12,"url":"http://example.com/song","level":"exhigh","type":"mp3","size":200}}"#
        ])
        let result = try await client.downloadSource(id: 12, quality: .hiRes, credential: saved().credential)
        XCTAssertEqual(result.quality, .high); XCTAssertEqual(result.url.scheme, "https"); XCTAssertEqual(result.size, 200)
        XCTAssertEqual(NeteaseReplySequenceProtocol.state.withLock { $0.paths.count }, 3)
        XCTAssertTrue(NeteaseReplySequenceProtocol.state.withLock { $0.paths.allSatisfy { $0.contains("/download/") } })
    }
    @MainActor func testUnavailableDownloadNeverFallsBackToPlayerEndpoint() async throws {
        let client = client([#"{"code":200,"data":null}"#])
        do { _ = try await client.downloadSource(id: 12, quality: .standard, credential: saved().credential); XCTFail() }
        catch { XCTAssertTrue(error is NeteaseDownloadError) }
        XCTAssertEqual(NeteaseReplySequenceProtocol.state.withLock { $0.paths.count }, 1)
    }
    @MainActor func testDownloadSourceSkipsNonTagLibWritableFormatsAndFallsBack() async throws {
        let fallbackClient = client([
            #"{"code":200,"data":{"id":12,"url":"https://example.com/song.m4a","level":"hires","type":"m4a","size":500}}"#,
            #"{"code":200,"data":{"id":12,"url":"https://example.com/song.ogg","level":"lossless","type":"ogg","size":400}}"#,
            #"{"code":200,"data":{"id":12,"url":"https://example.com/song.aac","level":"exhigh","type":"aac","size":300}}"#,
            #"{"code":200,"data":{"id":12,"url":"https://example.com/song.mp3","level":"standard","type":"mp3","size":200}}"#
        ])
        let source = try await fallbackClient.downloadSource(id: 12, quality: .hiRes, credential: saved().credential)
        XCTAssertEqual(source.type, "mp3")
        XCTAssertEqual(source.quality, .standard)
        XCTAssertEqual(source.size, 200)
        XCTAssertEqual(NeteaseReplySequenceProtocol.state.withLock { $0.paths.count }, 4)

        let wavOnlyClient = client([
            #"{"code":200,"data":{"id":12,"url":"https://example.com/song.wav","level":"standard","type":"wav","size":900}}"#
        ])
        do {
            _ = try await wavOnlyClient.downloadSource(id: 12, quality: .standard, credential: saved().credential)
            XCTFail("Expected non-TagLib-writable format to be rejected")
        } catch {
            XCTAssertEqual(error as? NeteaseDownloadError, .unavailable)
        }
    }
    @MainActor func testSongPlanningReadsAllBatchesAndOmitsMissingIdentities() async throws {
        let client = client(Array(repeating: #"{"code":200,"songs":[]}"#, count: 3))
        let result = try await client.downloadSongs(ids: Array(1...201) + [1], credential: saved().credential)
        XCTAssertTrue(result.isEmpty)
        XCTAssertEqual(NeteaseReplySequenceProtocol.state.withLock { $0.paths.count }, 3)
    }
    @MainActor func testSongPlanningKeepsArtistIdentityAndAlbumYearForOfflineLibrary() async throws {
        let previousZone = NSTimeZone.default
        NSTimeZone.default = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        defer { NSTimeZone.default = previousZone }
        let client = client([
            #"{"code":200,"songs":[{"id":12,"name":"Song","ar":[{"id":7,"name":"Artist"}],"al":{"id":3,"name":"Album"},"dt":60000}]}"#,
            #"""
            {"code":200,"album":{"id":3,"name":"Album","size":1,"publishTime":1672502400000},
             "songs":[{"id":12,"name":"Song","ar":[{"id":7,"name":"Artist"}],"al":{"id":3,"name":"Album"},"dt":60000}]}
            """#
        ])
        let songs = try await client.downloadSongs(ids: [12], credential: saved().credential)
        let item = try XCTUnwrap(songs.first)
        XCTAssertEqual(NeteaseReplySequenceProtocol.state.withLock { $0.paths },
                       ["/eapi/v3/song/detail", "/eapi/v1/album/3"])
        XCTAssertEqual(item.song.artists?.map(\.id), [7])
        XCTAssertEqual(item.year, 2023)
    }
    func testOptionalArtworkBoundsAdvertisedAndStreamedSizes() async {
        let url = URL(string: "https://example.org/cover")!
        for (body, headers, expected): (String, [String: String], Data?) in [
            ("good", [:], Data("good".utf8)), ("large", [:], nil), ("ok", ["Content-Length": "9"], nil)
        ] {
            let session = NeteaseReplySequenceProtocol.session([body])
            defer { session.invalidateAndCancel() }
            NeteaseReplySequenceProtocol.state.withLock { $0.headerFields = headers }
            let received = await NeteaseDownloadStore.optionalArtwork(url, session: session, limit: 4)
            XCTAssertEqual(received, expected)
        }
    }

    @MainActor func testStagedBackgroundDownloadWaitsForAccountAndCommitsMetadata() async throws {
        let root = try directory(), job = try stage(root)
        try persist(Saved(jobs: [job]), root: root)
        let captured = Mutex<DownloadedAudioTags.Metadata?>(nil)
        let store = store(root, responses: [#"{"code":200,"lrc":{"lyric":"[00:01]Text"},"tlyric":{"lyric":"[00:01]翻译"}}"#]) { file, _, tags, staging in
            captured.withLock { $0 = tags }
            let output = staging.appending(path: "processed.flac")
            try FileManager.default.copyItem(at: file, to: output)
            return output
        }
        await store.restore()
        XCTAssertNil(store.resource(songID: 12)); XCTAssertTrue(NeteaseReplySequenceProtocol.state.withLock { $0.paths.isEmpty })
        XCTAssertNil(store.recordedSongID(at: "Imported.flac"))
        await store.activate(try saved()); await store.waitForProcessing()
        let file = try XCTUnwrap(store.resource(songID: 12))
        XCTAssertEqual(try Data(contentsOf: file), Data("fLaC-fixture".utf8))
        XCTAssertEqual(store.states[12], .downloaded)
        XCTAssertEqual(store.records[12]?.metadata.trackNumber, 2)
        XCTAssertEqual(store.records[12]?.ownerID, 1)
        let path = try XCTUnwrap(store.records[12]?.relativePath)
        XCTAssertEqual(store.recordedSongID(at: path), 12)
        XCTAssertEqual(captured.withLock { $0?.albumArtist }, "Album Artist")
        XCTAssertTrue(captured.withLock { $0?.lyrics?.contains("翻译") } == true)
        let index = try String(contentsOf: root.appending(path: "index.json"), encoding: .utf8)
        XCTAssertFalse(index.contains("test-secret")); XCTAssertFalse(index.contains("https://"))
        await store.activate(nil)
        XCTAssertEqual(store.resource(songID: 12), file)
        XCTAssertEqual(store.states[12], .downloaded)
    }
    @MainActor func testDownloadsClaimOnlyNewLyricsAndRemoveOnlyIndexedSidecar() async throws {
        for existing in [false, true] {
            let root = try directory(), job = try stage(root)
            try persist(Saved(jobs: [job]), root: root)
            let lyrics = root.appending(path: "Music/网易云/Album [3]/01-02 Song [12].lrc")
            let original = Data([0xff, 0xfe, 0x00, 0x08])
            if existing {
                try FileManager.default.createDirectory(at: lyrics.deletingLastPathComponent(), withIntermediateDirectories: true)
                try original.write(to: lyrics)
            }
            let store = store(root, responses: [#"{"code":200,"lrc":{"lyric":"[00:01]Text"}}"#])
            await store.activate(try saved())
            await store.waitForProcessing()
            XCTAssertNotNil(store.resource(songID: 12))
            if existing {
                XCTAssertNil(store.records[12]?.lyricsRelativePath)
                XCTAssertEqual(try Data(contentsOf: lyrics), original)
            } else {
                XCTAssertEqual(store.lyricsURL(songID: 12)?.path, lyrics.path)
                XCTAssertTrue(try String(contentsOf: lyrics, encoding: .utf8).contains("Text"))
            }
            try await store.remove(songIDs: [12])
            XCTAssertNil(store.resource(songID: 12))
            XCTAssertNil(store.lyricsURL(songID: 12))
            if existing { XCTAssertEqual(try Data(contentsOf: lyrics), original) }
            else { XCTAssertFalse(FileManager.default.fileExists(atPath: lyrics.path)) }
        }
    }

    @MainActor func testIndexFailureRollsBackOnlyClaimedAudioAndLyrics() async throws {
        for existing in [false, true] {
            let root = try directory(), job = try stage(root)
            try persist(Saved(jobs: [job]), root: root)
            let lyrics = root.appending(path: "Music/网易云/Album [3]/01-02 Song [12].lrc")
            let audio = lyrics.deletingPathExtension().appendingPathExtension("flac")
            let original = Data([0xff, 0x00, 0x08])
            if existing {
                try FileManager.default.createDirectory(at: lyrics.deletingLastPathComponent(), withIntermediateDirectories: true)
                try original.write(to: lyrics)
            }
            let store = store(root, responses: [#"{"code":200,"lrc":{"lyric":"[00:01]Text"}}"#], writer: { data, url in
                let value = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                if (value?["records"] as? [Any])?.isEmpty == false { throw CocoaError(.fileWriteOutOfSpace) }
                try await NeteaseDownloadStore.writeIndexFile(data, url)
            })
            await store.activate(try saved())
            await store.waitForProcessing()
            guard case .failed = store.states[12] else { return XCTFail("Missing index failure") }
            XCTAssertNil(store.records[12])
            XCTAssertFalse(FileManager.default.fileExists(atPath: audio.path))
            if existing { XCTAssertEqual(try Data(contentsOf: lyrics), original) }
            else { XCTAssertFalse(FileManager.default.fileExists(atPath: lyrics.path)) }
        }
    }

    @MainActor func testIndexRollbackKeepsSidecarReplacedDuringFinalWrite() async throws {
        let root = try directory(), job = try stage(root), finalWrite = DownloadProcessingGate()
        try persist(Saved(jobs: [job]), root: root)
        let store = store(root, responses: [#"{"code":200,"lrc":{"lyric":"[00:01]Text"}}"#], writer: { data, url in
            let value = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            if (value?["records"] as? [Any])?.count == 1 {
                await finalWrite.pause()
                throw CocoaError(.fileWriteOutOfSpace)
            }
            try await NeteaseDownloadStore.writeIndexFile(data, url)
        })
        await store.activate(try saved())
        await finalWrite.waitUntilStarted()
        let lyrics = try XCTUnwrap(store.lyricsURL(songID: 12))
        let path = try XCTUnwrap(store.records[12]?.relativePath)
        XCTAssertEqual(store.recordedSongID(at: path), 12)
        let replacement = Data([0x00, 0x11, 0x22])
        try replacement.write(to: lyrics, options: .atomic)
        await finalWrite.open()
        await store.waitForProcessing()
        XCTAssertNil(store.records[12])
        XCTAssertNil(store.recordedSongID(at: path))
        XCTAssertEqual(try Data(contentsOf: lyrics), replacement)
    }

    @MainActor func testDownloadAvailabilityAndRemovalRejectDirectoriesAndSymbolicLinks() async throws {
        let root = try directory(), files = FileManager.default
        let music = root.appending(path: "Music")
        let album = music.appending(path: "网易云/Album", directoryHint: .isDirectory)
        let target = root.appending(path: "elsewhere", directoryHint: .isDirectory)
        try files.createDirectory(at: album, withIntermediateDirectories: true)
        try files.createDirectory(at: target, withIntermediateDirectories: true)
        let keep = target.appending(path: "keep.flac")
        let bytes = Data("outside".utf8)
        try bytes.write(to: keep)
        let parentLink = music.appending(path: "网易云/Linked")
        try files.createSymbolicLink(at: parentLink, withDestinationURL: target)
        let leafLink = album.appending(path: "Linked.flac")
        try files.createSymbolicLink(at: leafLink, withDestinationURL: keep)
        let directoryAtFile = album.appending(path: "Directory.flac")
        try files.createDirectory(at: directoryAtFile, withIntermediateDirectories: true)
        let child = directoryAtFile.appending(path: "local.txt")
        try bytes.write(to: child)
        let lyricLink = album.appending(path: "Linked.lrc")
        try files.createSymbolicLink(at: lyricLink, withDestinationURL: keep)
        let unrelatedLyrics = album.appending(path: "Unrelated.lrc")
        try bytes.write(to: unrelatedLyrics)
        let paths = ["网易云/Linked/keep.flac", "网易云/Album/Linked.flac", "网易云/Album/Directory.flac",
                     "网易云/Album/../../elsewhere/keep.flac"]
        let records = paths.enumerated().map { index, path in
            NeteaseDownloadRecord(metadata: song(Int64(index + 12)), relativePath: path,
                lyricsRelativePath: index == 1 ? "网易云/Album/Linked.lrc" : "网易云/Album/Unrelated.lrc",
                quality: .lossless, downloadedAt: Date(), ownerID: 1)
        }
        try persist(Saved(records: records), root: root)
        let store = store(root)
        await store.restore()
        XCTAssertTrue(store.availableFileIDs.isEmpty)
        for record in records {
            XCTAssertNil(store.resource(songID: record.songID))
            XCTAssertNil(store.lyricsURL(songID: record.songID))
            XCTAssertTrue(store.isMissingDownloadFile(at: record.relativePath))
        }
        try await store.remove(songIDs: records.map(\.songID))
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: parentLink.path), target.path)
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: leafLink.path), keep.path)
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: lyricLink.path), keep.path)
        XCTAssertEqual(try Data(contentsOf: keep), bytes)
        XCTAssertEqual(try Data(contentsOf: child), bytes)
        XCTAssertEqual(try Data(contentsOf: unrelatedLyrics), bytes)
    }

    @MainActor func testBackgroundCompletionWaitsForStagingAndFinalIndexOnWarmAndColdDelivery() async throws {
        for cold in [false, true] {
            let root = try directory(), stageWrite = DownloadProcessingGate(), finalWrite = DownloadProcessingGate()
            var job = try stage(root)
            let filename = try XCTUnwrap(job.stagedFilename)
            job.stagedFilename = nil
            let spool = root.appending(path: "Transfers")
            let staged = spool.appending(path: filename)
            let temporarilyHeld = root.appending(path: "system-download")
            try FileManager.default.moveItem(at: staged, to: temporarilyHeld)
            try persist(Saved(jobs: [job]), root: root)
            let transport = NeteaseDownloadTransport(spool: spool, configuration: .ephemeral)
            let held = Mutex(false)
            let store = store(root, transport: transport, writer: { data, url in
                let value = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                let jobs = value?["jobs"] as? [[String: Any]]
                if jobs?.first?["stagedFilename"] != nil, held.withLock({ seen in
                    if seen { return false }
                    seen = true
                    return true
                }) { await stageWrite.pause() }
                if (value?["records"] as? [Any])?.count == 1 { await finalWrite.pause() }
                try await NeteaseDownloadStore.writeIndexFile(data, url)
            })
            let session = try saved()
            let account = account(downloads: store) { session }
            let integration = DownloadMusicIntegration(account: account, container: AppContainer())
            if !cold {
                await store.restore()
                transport.deliver(.progress(job.id, 0.75))
                transport.deliver(.progress(job.id, 1))
                XCTAssertEqual(store.states[12], .downloading(0.75))
            }
            var completions = 0
            NeteaseDownloadTransport.handleEvents(identifier: NeteaseDownloadTransport.identifier) { completions += 1 }
            try FileManager.default.moveItem(at: temporarilyHeld, to: staged)
            transport.deliver(.completed(job.id, staged))
            let delivery = try XCTUnwrap(transport.takeBackgroundDelivery())
            let finishing = Task { await delivery() }
            await stageWrite.waitUntilStarted()
            XCTAssertEqual(store.states[12], .processing)
            XCTAssertEqual(completions, 0)
            await stageWrite.open()
            await finalWrite.waitUntilStarted()
            XCTAssertEqual(completions, 0)
            XCTAssertNil(transport.takeBackgroundDelivery())
            await finalWrite.open()
            await finishing.value
            withExtendedLifetime(integration) {}
            XCTAssertEqual(completions, 1)
            XCTAssertEqual(store.states[12], .downloaded)
            let data = try Data(contentsOf: root.appending(path: "index.json"))
            let value = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual((value["records"] as? [Any])?.count, 1)
            XCTAssertEqual((value["jobs"] as? [Any])?.count, 0)
        }
    }

    @MainActor func testInterruptedCommitRequiresProofThatExistingDestinationWasClaimed() async throws {
        for previouslyClaimed in [false, true] {
            let root = try directory(), files = FileManager.default
            var job = try stage(root)
            let relative = "网易云/Album [3]/01-02 Song [12].flac"
            let destination = root.appending(path: "Music/" + relative)
            job.destinationRelativePath = relative
            try persist(Saved(jobs: [job]), root: root)
            try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            let diskBytes = Data("fLaC-fixture".utf8)
            if previouslyClaimed {
                let staging = root.appending(path: "Processing/" + job.id.uuidString)
                try files.createDirectory(at: staging, withIntermediateDirectories: true)
                let prepared = staging.appending(path: UUID().uuidString + ".flac")
                try diskBytes.write(to: prepared)
                try files.linkItem(at: prepared, to: destination)
            } else {
                try diskBytes.write(to: destination)
            }
            let store = store(root)
            await store.activate(try saved())
            await store.waitForProcessing()
            XCTAssertEqual(try Data(contentsOf: destination), diskBytes)
            if previouslyClaimed {
                XCTAssertEqual(store.resource(songID: 12)?.path, destination.path)
            } else {
                XCTAssertNil(store.records[12])
                guard case .failed = store.states[12] else { return XCTFail("Unowned destination must remain a collision") }
            }
        }
    }

    @MainActor func testRestorePrunesOnlyUnownedDownloadStagingArtifacts() async throws {
        let root = try directory(), files = FileManager.default, job = try stage(root)
        let liveTransfer = root.appending(path: "Transfers/" + (try XCTUnwrap(job.stagedFilename)))
        let orphan = UUID(), local = UUID()
        let orphanTransfer = root.appending(path: "Transfers/\(orphan.uuidString).transfer")
        let unrelated = root.appending(path: "Transfers/keep.transfer")
        let link = root.appending(path: "Transfers/\(local.uuidString).transfer")
        let processing = root.appending(path: "Processing")
        let orphanProcess = processing.appending(path: orphan.uuidString)
        let liveProcess = processing.appending(path: job.id.uuidString)
        let unrelatedProcess = processing.appending(path: local.uuidString)
        let audio = root.appending(path: "Music/网易云/Album/committed.flac")
        for directory in [orphanProcess, liveProcess, unrelatedProcess, audio.deletingLastPathComponent()] {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let bytes = Data("preserved".utf8), leaf = UUID().uuidString + ".partial"
        for url in [orphanTransfer, unrelated, orphanProcess.appending(path: leaf),
                    liveProcess.appending(path: leaf), unrelatedProcess.appending(path: "notes.txt"), audio] {
            try bytes.write(to: url)
        }
        try files.createSymbolicLink(at: link, withDestinationURL: audio)
        let record = NeteaseDownloadRecord(metadata: song(99), relativePath: "网易云/Album/committed.flac",
            lyricsRelativePath: nil, quality: .lossless, downloadedAt: Date(), ownerID: 1)
        try persist(Saved(records: [record], jobs: [job]), root: root)
        let store = store(root)
        await store.restore()
        XCTAssertFalse(files.fileExists(atPath: orphanTransfer.path))
        XCTAssertFalse(files.fileExists(atPath: orphanProcess.path))
        XCTAssertTrue(files.fileExists(atPath: liveTransfer.path))
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: link.path), audio.path)
        XCTAssertEqual(store.resource(songID: 99)?.path, audio.path)
        for url in [unrelated, liveProcess.appending(path: leaf), unrelatedProcess.appending(path: "notes.txt"), audio] {
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
    }

    @MainActor func testSharedProgressDoesNotConferOwnershipAndOnlyLastPlaylistCanStopAJob() async throws {
        let root = try directory()
        let metadata = #"{"code":200,"songs":[{"id":12,"name":"Shared"},{"id":13,"name":"Single"},{"id":14,"name":"Only A"}]}"#
        let store = store(root, responses: [metadata, metadata, metadata])
        let record = NeteaseDownloadRecord(metadata: song(15), relativePath: "网易云/done.flac",
            lyricsRelativePath: nil, quality: .lossless, downloadedAt: Date(), ownerID: 1)
        let file = store.musicDirectory.appending(path: record.relativePath)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("done".utf8).write(to: file)
        try persist(Saved(records: [record]), root: root)
        await store.activate(try saved())
        store.changingNetwork = true
        let app = AppContainer()
        let integration = DownloadMusicIntegration(account: account(downloads: store) { nil }, container: app)
        var bridge = OnlineBridge()
        integration.connect(into: &bridge)
        app.installOnlineBridge(bridge)
        let library = app.playlistLibrary
        let a = try XCTUnwrap(library.createPlaylist(named: "A", artwork: .playlist, in: nil)).id
        let b = try XCTUnwrap(library.createPlaylist(named: "B", artwork: .playlist, in: nil)).id
        let songs = (12...15).map { id in
            LibrarySongItem(id: "netease:1:\(id)", title: "Track", artist: "Artist", album: "Album",
                            albumArtist: "Artist", trackNumber: id, artwork: .missing)
        }
        library.addSongs(songs, to: a)
        library.addSongs(songs, to: b)
        await integration.restore()
        try await store.enqueue(songIDs: [13])
        try await store.enqueue(songIDs: [12, 13, 14], localPlaylistID: a)
        XCTAssertEqual(app.downloads.collectionState(of: .playlist(a))?.isActive, true)
        XCTAssertEqual(app.downloads.collectionState(of: .playlist(b))?.isActive, false)
        XCTAssertEqual(app.downloads.state(of: songs[0].id), .queued)

        // B shares per-song row progress, but its header stays inactive because B never requested a download.
        library.savePlaylist(b, title: "B", description: "", showsOnProfile: false, artwork: .playlist,
                             songs: [songs[0]])
        await integration.publishMetadataAsync()
        XCTAssertEqual(store.states[14], .queued)
        XCTAssertNotNil(store.resource(songID: 15))

        try await store.enqueue(songIDs: [12], localPlaylistID: b)
        XCTAssertEqual(app.downloads.collectionState(of: .playlist(b))?.isActive, true)
        library.savePlaylist(a, title: "A", description: "", showsOnProfile: false, artwork: .playlist, songs: [])
        for _ in 0..<40 where store.states[14] != nil { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertNil(store.states[14])
        XCTAssertEqual(store.states[12], .queued)
        XCTAssertEqual(store.states[13], .queued)
        XCTAssertTrue(store.isSongSelection(13))
        library.removeSong(songs[0].id, from: b)
        for _ in 0..<40 where store.states[12] != nil { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertNil(store.states[12])
        XCTAssertEqual(store.states[13], .queued)
        library.deletePlaylist(b)
        await store.activate(nil)
        await integration.finishPendingMetadataPublication()
        XCTAssertEqual(try Data(contentsOf: file), Data("done".utf8))
        XCTAssertNotNil(store.resource(songID: 15))
    }

    @MainActor func testCollectionHeaderAndStopRespectOwnershipAcrossAlbumFavoritesOnlineAndLocalPlaylists() async throws {
        let root = try directory()
        let albumReply = #"{"code":200,"album":{"id":10,"name":"Album A","artist":{"id":1,"name":"Artist"},"size":2},"songs":[{"id":12,"name":"Shared","ar":[{"id":1,"name":"Artist"}],"al":{"id":10,"name":"Album A"}},{"id":21,"name":"OnlyAlbum","ar":[{"id":1,"name":"Artist"}],"al":{"id":10,"name":"Album A"}}]}"#
        let albumSongsMeta = #"{"code":200,"songs":[{"id":12,"name":"Shared","ar":[{"id":1,"name":"Artist"}],"al":{"id":10,"name":"Album A"}},{"id":21,"name":"OnlyAlbum","ar":[{"id":1,"name":"Artist"}],"al":{"id":10,"name":"Album A"}}]}"#
        let onlineDetailReply = #"{"code":200,"playlist":{"id":88,"name":"Online B","creator":{"userId":1,"nickname":"User"},"specialType":0,"trackCount":2,"trackIds":[{"id":12},{"id":22}]}}"#
        let onlineSongsMeta = #"{"code":200,"songs":[{"id":12,"name":"Shared","ar":[{"id":1,"name":"Artist"}],"al":{"id":10,"name":"Album A"}},{"id":22,"name":"OnlyOnline","ar":[{"id":1,"name":"Artist"}],"al":{"id":20,"name":"Album B"}}]}"#
        let onlineAlbumBMeta = #"{"code":200,"album":{"id":20,"name":"Album B","artist":{"id":1,"name":"Artist"},"size":1},"songs":[{"id":22,"name":"OnlyOnline","ar":[{"id":1,"name":"Artist"}],"al":{"id":20,"name":"Album B"}}]}"#
        let localSongsMeta = #"{"code":200,"songs":[{"id":12,"name":"Shared","ar":[{"id":1,"name":"Artist"}],"al":{"id":10,"name":"Album A"}},{"id":23,"name":"OnlyLocal","ar":[{"id":1,"name":"Artist"}],"al":{"id":30,"name":"Album C"}}]}"#
        let localAlbumCMeta = #"{"code":200,"album":{"id":30,"name":"Album C","artist":{"id":1,"name":"Artist"},"size":1},"songs":[{"id":23,"name":"OnlyLocal","ar":[{"id":1,"name":"Artist"}],"al":{"id":30,"name":"Album C"}}]}"#
        let store = store(root, responses: [
            albumReply, albumSongsMeta, albumReply,
            onlineDetailReply, onlineSongsMeta, albumReply, onlineAlbumBMeta,
            localSongsMeta, albumReply, localAlbumCMeta
        ])
        await store.restore()
        await store.activate(try saved())
        store.changingNetwork = true // Keep jobs queued so we can inspect live states deterministically.

        let app = AppContainer()
        let integration = DownloadMusicIntegration(account: account(downloads: store) { nil }, container: app)
        var bridge = OnlineBridge()
        integration.connect(into: &bridge)
        app.installOnlineBridge(bridge)

        let sharedTrack = LibrarySongItem(id: "netease:1:12", title: "Shared", artist: "Artist", album: "Album A",
                                          albumArtist: "Artist", trackNumber: 1, artwork: .missing, isFavorite: true)
        let onlineOnlyTrack = LibrarySongItem(id: "netease:1:22", title: "OnlyOnline", artist: "Artist", album: "Album B",
                                              albumArtist: "Artist", trackNumber: 2, artwork: .missing)
        let localOnlyTrack = LibrarySongItem(id: "netease:1:23", title: "OnlyLocal", artist: "Artist", album: "Album C",
                                             albumArtist: "Artist", trackNumber: 3, artwork: .missing)

        app.songLibrary.replaceOnline([sharedTrack, onlineOnlyTrack, localOnlyTrack])
        let onlineID = "netease-playlist:1:88"
        let onlineItem = LibraryPlaylistItem(id: onlineID, title: "Online B", artwork: .playlist, sourceOwnerID: "1")
        app.playlistLibrary.replaceOnlinePlaylists(items: [onlineItem], songs: [onlineID: [sharedTrack, onlineOnlyTrack]], ownerID: "1")
        let localID = try XCTUnwrap(app.playlistLibrary.createPlaylist(named: "Local C", artwork: .playlist, in: nil)).id
        app.playlistLibrary.addSongs([sharedTrack, localOnlyTrack], to: localID)
        await integration.restore()

        let albumRoute = LibraryRoute.album("catalog:album:10")
        let favoritesRoute = LibraryRoute.playlist("favorites")
        let onlineRoute = LibraryRoute.playlist(onlineID)
        let localRoute = LibraryRoute.playlist(localID)

        // 1. Downloading Album A makes Album A's header active, while Favorites, Online B, and Local C remain inactive!
        try await store.enqueueAlbum(id: 10)
        XCTAssertEqual(app.downloads.state(of: sharedTrack.id), .queued, "Per-song row state stays shared everywhere")
        XCTAssertEqual(app.downloads.collectionState(of: albumRoute)?.isActive, true)
        XCTAssertEqual(app.downloads.collectionState(of: favoritesRoute)?.isActive, false)
        XCTAssertEqual(app.downloads.collectionState(of: onlineRoute)?.isActive, false)
        XCTAssertEqual(app.downloads.collectionState(of: localRoute)?.isActive, false)
        XCTAssertFalse(app.downloads.isDownloading([sharedTrack]), "Un-indexed collection button fallback must not hijack")

        // 2. Tapping Download on Online B and Local C attaches their ownership to Song 12 and activates their headers.
        try await store.enqueuePlaylist(id: 88)
        try await store.enqueue(songIDs: [12, 23], localPlaylistID: localID)
        XCTAssertEqual(app.downloads.collectionState(of: onlineRoute)?.isActive, true)
        XCTAssertEqual(app.downloads.collectionState(of: localRoute)?.isActive, true)
        XCTAssertEqual(app.downloads.collectionState(of: favoritesRoute)?.isActive, false)
        XCTAssertEqual(store.states[12], .queued)
        XCTAssertEqual(store.states[21], .queued)
        XCTAssertEqual(store.states[22], .queued)
        XCTAssertEqual(store.states[23], .queued)

        // 3. Stopping Online B cancels ONLY Song 22 (unique to B), removes B's un-completed collection snapshot,
        //    and keeps Song 12, Album A, and Local C downloading uninterrupted!
        await store.stopCollection(key: "playlist:88")
        XCTAssertNil(store.states[22], "Track owned solely by Online B must be stopped")
        XCTAssertNil(store.collections["playlist:88"], "Un-downloaded collection snapshot should clear when stopped with 0 files")
        XCTAssertEqual(store.states[12], .queued, "Shared track still owned by Album A & Local C must keep downloading")
        XCTAssertEqual(store.states[21], .queued)
        XCTAssertEqual(store.states[23], .queued)
        XCTAssertEqual(app.downloads.collectionState(of: onlineRoute)?.isActive, false)
        XCTAssertEqual(app.downloads.collectionState(of: albumRoute)?.isActive, true)
        XCTAssertEqual(app.downloads.collectionState(of: localRoute)?.isActive, true)

        // 4. Stopping Local C cancels ONLY Song 23 (unique to C) and keeps Song 12 + Album A downloading uninterrupted!
        await store.stopSongSelection(songIDs: [12, 23], localPlaylistID: localID)
        XCTAssertNil(store.states[23], "Track owned solely by Local C must be stopped")
        XCTAssertEqual(store.states[12], .queued, "Shared track still owned by Album A must keep downloading")
        XCTAssertEqual(store.states[21], .queued)
        XCTAssertEqual(app.downloads.collectionState(of: localRoute)?.isActive, false)
        XCTAssertEqual(app.downloads.collectionState(of: albumRoute)?.isActive, true)

        // 5. Stopping an individual song row stops that song directly.
        app.downloads.stop([sharedTrack])
        for _ in 0..<40 where store.states[12] != nil { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertNil(store.states[12])
        XCTAssertEqual(store.states[21], .queued, "Other track in Album A keeps downloading")
        withExtendedLifetime(integration) {}
    }

    @MainActor func testPlaylistDownloadAdoptsInFlightSongWithoutCreatingAnotherJob() async throws {
        let root = try directory(), gate = DownloadProcessingGate()
        var job = try stage(root)
        job.isSongSelection = true
        try persist(Saved(jobs: [job]), root: root)
        let store = store(root, responses: [
            #"{"code":200}"#,
            #"{"code":200,"songs":[{"id":12,"name":"Song","ar":[{"name":"Artist"}],"al":{"id":3,"name":"Album"},"dt":60000}]}"#,
            #"{"code":200,"album":{"id":3,"name":"Album","size":0},"songs":[]}"#
        ]) { source, _, _, staging in
            await gate.pause()
            let output = staging.appending(path: "processed.flac")
            try FileManager.default.copyItem(at: source, to: output)
            return output
        }
        await store.activate(try saved())
        await gate.waitUntilStarted()
        do {
            try await store.enqueue(songIDs: [12], localPlaylistID: "list")
            XCTAssertFalse(store.isSongSelection(12))
            let snapshot = try XCTUnwrap(AtomicJSONStore.read(Saved.self, from: root.appending(path: "index.json")))
            XCTAssertEqual(snapshot.jobs.map(\.id), [job.id])
            XCTAssertEqual(snapshot.jobs.first?.isSongSelection, false)
        } catch {
            await gate.open()
            throw error
        }
        await gate.open()
        await store.waitForProcessing()
        XCTAssertEqual(store.states[12], .downloaded)
    }

    @MainActor func testProfileRefreshKeepsDownloadSessionAndProcessing() async throws {
        let root = try directory(), job = try stage(root), gate = DownloadProcessingGate()
        try persist(Saved(jobs: [job]), root: root)
        let store = store(root, responses: [#"{"code":200}"#]) { source, _, _, staging in
            await gate.pause()
            let output = staging.appending(path: "processed.flac")
            try FileManager.default.copyItem(at: source, to: output)
            return output
        }
        let original = try saved()
        await store.restore()
        await store.activate(original)
        await gate.waitUntilStarted()
        let revision = store.sessionRevision
        let refreshed = NeteaseSavedSession(profile: .init(userID: original.profile.userID,
            nickname: "Updated", avatarURL: URL(string: "https://example.com/new-avatar.jpg")),
            credential: original.credential)

        await store.activate(refreshed)
        XCTAssertEqual(store.sessionRevision, revision)
        XCTAssertEqual(store.states[12], .processing)
        await gate.open()
        await store.waitForProcessing()
        XCTAssertEqual(store.states[12], .downloaded)
        XCTAssertNotNil(store.resource(songID: 12))
    }

    @MainActor func testDifferentAccountCancelsRestoredTransferWithoutPublishing() async throws {
        let root = try directory(), job = try stage(root)
        try persist(Saved(jobs: [job]), root: root)
        let store = store(root)
        await store.restore(); await store.activate(try saved(2)); await store.waitForProcessing()
        XCTAssertTrue(store.records.isEmpty); XCTAssertNil(store.states[12])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "Transfers/" + job.stagedFilename!).path))
    }
    @MainActor func testTruncatedTransferFailsWithoutPublishingFile() async throws {
        let root = try directory(), job = try stage(root, expectedSize: 999)
        try persist(Saved(jobs: [job]), root: root)
        let store = store(root)
        await store.restore(); await store.activate(try saved()); await store.waitForProcessing()
        XCTAssertNil(store.records[12]); XCTAssertNil(store.resource(songID: 12))
        guard case .failed = store.states[12] else { return XCTFail("Missing failure state") }
    }
    @MainActor func testRemovalRetainsCollectionAndUnrelatedLocalFile() async throws {
        let root = try directory(), job = try stage(root)
        let collection = NeteaseDownloadCollection(kind: .playlist, id: 55, ownerID: 1, title: "List", artist: "User", orderedSongIDs: [12])
        try persist(Saved(collections: [collection], jobs: [job]), root: root)
        let store = store(root, responses: [#"{"code":200}"#])
        await store.restore(); await store.activate(try saved()); await store.waitForProcessing()
        let file = try XCTUnwrap(store.resource(songID: 12))
        let path = try XCTUnwrap(store.records[12]?.relativePath)
        XCTAssertEqual(store.recordedSongID(at: path), 12)
        let unrelated = file.deletingLastPathComponent().appending(path: "imported.mp3")
        try Data("user-owned".utf8).write(to: unrelated)
        try await store.remove(songIDs: [12])
        XCTAssertNil(store.records[12]); XCTAssertNil(store.resource(songID: 12))
        XCTAssertNil(store.recordedSongID(at: path))
        let reopened = self.store(root)
        await reopened.restore()
        XCTAssertNil(reopened.records[12])
        XCTAssertNil(reopened.recordedSongID(at: path))
        XCTAssertEqual(reopened.collections[collection.key], collection)
        XCTAssertEqual(store.collections[collection.key], collection)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path)); XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
    }
    @MainActor func testRemovingCollectionKeepsDownloadedSongAndStaysRemoved() async throws {
        let root = try directory(), job = try stage(root)
        let collection = NeteaseDownloadCollection(kind: .playlist, id: 55, ownerID: 1, title: "List", artist: "User", orderedSongIDs: [12])
        try persist(Saved(collections: [collection], jobs: [job]), root: root)
        let first = store(root, responses: [#"{"code":200}"#])
        await first.restore(); await first.activate(try saved()); await first.waitForProcessing()
        let file = try XCTUnwrap(first.resource(songID: 12))
        try await first.removeCollection(key: collection.key)
        XCTAssertNil(first.collections[collection.key])
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        let reopened = store(root)
        await reopened.restore()
        XCTAssertNil(reopened.collections[collection.key])
        XCTAssertNotNil(reopened.resource(songID: 12))
    }
    @MainActor func testExternalDeletionAndReturnUpdateDownloadedAvailability() async throws {
        let root = try directory(), job = try stage(root)
        try persist(Saved(jobs: [job]), root: root)
        let store = store(root, responses: [#"{"code":200}"#])
        await store.restore(); await store.activate(try saved()); await store.waitForProcessing()
        let file = try XCTUnwrap(store.resource(songID: 12))
        let content = try Data(contentsOf: file)
        XCTAssertEqual(store.availableFileIDs, [12])
        try FileManager.default.removeItem(at: file)
        await store.reconcileFiles()
        XCTAssertNotNil(store.records[12]); XCTAssertNil(store.resource(songID: 12)); XCTAssertNil(store.states[12])
        XCTAssertTrue(store.availableFileIDs.isEmpty)
        var publications = 0
        store.onRecordsChanged = { publications += 1 }
        await store.reconcileFiles()
        XCTAssertEqual(publications, 0)

        try content.write(to: file)
        await store.reconcileFiles()
        XCTAssertEqual(store.availableFileIDs, [12])
        XCTAssertEqual(store.states[12], .downloaded)
        XCTAssertEqual(publications, 1)
    }
    @MainActor func testRetainedProvenanceDoesNotSkipDownloadAfterFileRemoval() async throws {
        let root = try directory()
        let record = NeteaseDownloadRecord(metadata: song(), relativePath: "网易云/Album [3]/01 Song [12].flac",
            lyricsRelativePath: nil, quality: .lossless, downloadedAt: Date(), ownerID: 1)
        let original = root.appending(path: "Music/" + record.relativePath)
        try FileManager.default.createDirectory(at: original.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("fLaC-fixture".utf8).write(to: original)
        try persist(Saved(records: [record]), root: root)
        let store = store(root, responses: [
            #"{"code":200,"songs":[{"id":12,"name":"Song","ar":[{"name":"Artist"}],"al":{"id":3,"name":"Album"},"dt":60000,"no":2}]}"#,
            #"{"code":200,"album":{"id":3,"name":"Album","size":1},"songs":[{"id":12,"name":"Song","ar":[{"name":"Artist"}],"al":{"id":3,"name":"Album"},"dt":60000}]}"#,
            #"{"code":200,"data":null}"#, #"{"code":200,"data":null}"#, #"{"code":200,"data":null}"#
        ])
        await store.restore(); await store.activate(try saved())
        try FileManager.default.removeItem(at: original)
        XCTAssertEqual(store.availableFileIDs, [12])
        try await store.enqueue(songIDs: [12]); await store.waitForProcessing()
        XCTAssertEqual(store.records[12], record); XCTAssertNil(store.resource(songID: 12))
        guard case .failed = store.states[12] else { return XCTFail("Expected real download attempt") }
        XCTAssertEqual(NeteaseReplySequenceProtocol.state.withLock { $0.paths.filter { $0.contains("/download/") }.count }, 3)
    }
    @MainActor func testMissingDownloadPublicationRemovesOnlyRequestedCachePaths() async throws {
        let root = try directory()
        let music = try LocalMusicScanner.prepareDirectory(documents: root)
        let localStore = root.appending(path: "Local State")
        try FileManager.default.createDirectory(at: localStore, withIntermediateDirectories: true)
        let downloadStore = root.appending(path: "Download State")
        try FileManager.default.createDirectory(at: downloadStore, withIntermediateDirectories: true)
        let missing = "网易云/Album [3]/deleted.flac", unrelated = "Imported/not-part-of-this-update.flac"
        let tracks = [missing, unrelated].map {
            LocalTrack(id: $0, title: $0, artist: "", album: "", albumArtist: "", trackNumber: 0,
                       duration: 1, artworkData: nil, addedDate: Date())
        }
        let cache = localStore.appending(path: "tracks.json")
        try JSONEncoder().encode(tracks).write(to: cache)
        let record = NeteaseDownloadRecord(metadata: song(), relativePath: missing, lyricsRelativePath: nil,
            quality: .lossless, downloadedAt: Date(), ownerID: 1)
        try persist(Saved(records: [record]), root: downloadStore)
        let transport = NeteaseDownloadTransport(spool: downloadStore.appending(path: "Transfers"), configuration: .ephemeral)
        let store = NeteaseDownloadStore(directory: downloadStore, musicDirectory: music, transport: transport)
        let account = account(downloads: store) { nil }
        let app = AppContainer()
        let runtime = LocalLibraryRuntime(documents: root, store: localStore, songLibrary: app.songLibrary,
            playlistLibrary: app.playlistLibrary, player: app.player, favoriteAlbums: app.favoriteAlbums,
            pinnedAlbums: app.pinnedAlbums, deletedAlbums: app.deletedAlbums, onLocalSongsApplied: app.downloads.setLocalSongs)
        let integration = DownloadMusicIntegration(account: account, container: app, runtime: runtime)
        await runtime.restoreCachedState()
        XCTAssertEqual(Set(app.songLibrary.localSongs.map(\.id)), [missing, unrelated])
        var bridge = OnlineBridge()
        integration.connect(into: &bridge)
        app.installOnlineBridge(bridge)
        integration.scheduleMetadataPublication(removeMissingFiles: true)
        integration.scheduleMetadataPublication(revalidateFiles: true)
        await integration.restore()
        XCTAssertEqual(app.songLibrary.localSongs.map(\.id), [unrelated])
        let updated = try await LocalLibraryTrackCache().read(from: localStore.appending(path: "tracks.sqlite"))
        XCTAssertEqual(updated?.map(\.id), [unrelated])
    }

    @MainActor func testStopCollectionCancelsMetadataPlanningBeforeJobsPublish() async throws {
        let root = try directory(), store = store(root)
        await store.restore(); await store.activate(try saved())
        let started = expectation(description: "playlist metadata requested")
        NeteaseReplySequenceProtocol.state.withLock { value in
            value.holdNext = true
            value.onRequest = { started.fulfill() }
        }
        let request = Task { try await store.enqueuePlaylist(id: 55) }
        await fulfillment(of: [started], timeout: 2)
        await store.stopCollection(key: "playlist:55")
        switch await request.result {
        case .success: XCTFail("Cancelled planning completed")
        case .failure(let error): XCTAssertTrue(error is CancellationError)
        }
        await store.waitForProcessing()
        XCTAssertTrue(store.states.isEmpty); XCTAssertTrue(store.records.isEmpty)
        XCTAssertNil(store.error)
        XCTAssertNil(store.collections["playlist:55"])
        XCTAssertEqual(NeteaseReplySequenceProtocol.state.withLock { $0.paths.count }, 1)
    }

    @MainActor func testStoppingLocalPlaylistCancelsSongSelectionPlanning() async throws {
        let root = try directory(), store = store(root)
        await store.restore()
        await store.activate(try saved())
        let started = expectation(description: "song selection metadata requested")
        NeteaseReplySequenceProtocol.state.withLock {
            $0.holdNext = true
            $0.onRequest = { started.fulfill() }
        }
        let preparation = Task { try await store.enqueue(songIDs: [12, 99, 12], localPlaylistID: "list") }
        await fulfillment(of: [started], timeout: 2)

        await store.stopSongSelection(songIDs: [99, 12], localPlaylistID: "list")

        switch await preparation.result {
        case .success: XCTFail("Cancelled selection published jobs")
        case .failure(let error): XCTAssertTrue(error is CancellationError)
        }
        await store.waitForProcessing()
        XCTAssertTrue(store.states.isEmpty)
        XCTAssertTrue(store.records.isEmpty)
        XCTAssertNil(store.error)
        XCTAssertEqual(NeteaseReplySequenceProtocol.state.withLock { $0.paths.count }, 1)
    }
    @MainActor func testConcurrentSameSongRequestsSharePlanningAndTransferAttempt() async throws {
        let root = try directory()
        let store = store(root, responses: [
            #"{"code":200,"songs":[{"id":12,"name":"Song","ar":[{"name":"Artist"}],"al":{"id":3,"name":"Album"},"dt":60000}]}"#,
            #"{"code":200,"album":{"id":3,"name":"Album","size":1},"songs":[{"id":12,"name":"Song","ar":[{"name":"Artist"}],"al":{"id":3,"name":"Album"},"dt":60000}]}"#,
            #"{"code":200,"data":null}"#, #"{"code":200,"data":null}"#, #"{"code":200,"data":null}"#
        ])
        await store.restore(); await store.activate(try saved())
        async let first: Void = store.enqueue(songIDs: [12, 12])
        async let second: Void = store.enqueue(songIDs: [12])
        _ = try await (first, second)
        await store.waitForProcessing()
        let paths = NeteaseReplySequenceProtocol.state.withLock { $0.paths }
        XCTAssertEqual(paths.filter { $0.contains("/v3/song/detail") }.count, 1)
        XCTAssertEqual(paths.filter { $0.contains("/download/") }.count, 3)
        XCTAssertEqual(store.states.count, 1)
    }
    @MainActor func testGuestSongMenusUseAnExistingDownloadAndRejectItsRemovedFile() async throws {
        let root = try directory()
        let path = "网易云/Album [3]/Song [12].flac"
        let file = root.appending(path: "Music/" + path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: file)
        let record = NeteaseDownloadRecord(metadata: song(), relativePath: path, lyricsRelativePath: nil,
                                          quality: .lossless, downloadedAt: Date(), ownerID: 1)
        try persist(Saved(records: [record]), root: root)
        let store = store(root)
        await store.restore()
        let account = account(downloads: store) { nil }
        let app = AppContainer()
        let downloads = DownloadMusicIntegration(account: account, container: app)
        var bridge = OnlineBridge()
        downloads.connect(into: &bridge)
        app.installOnlineBridge(bridge)
        defer { withExtendedLifetime(downloads) {} }
        let home = HomeMusicIntegration(account: account, container: app)
        let artist = ArtistMusicIntegration(account: account, container: app)
        let search = SearchMusicIntegration(account: account, container: app)
        let rows = [(home.songActions(forPlaylist: "home:playlist:1"), "home-guest:12"),
                    (artist.songActions(.artist("catalog:artist:1")), "catalog-guest:12"),
                    (search.songActions, "netease:search-guest:12")]
        var offlineNotices = 0
        var feedback: [LibraryHaptics.Feedback] = []
        func invoke(offline: Bool) {
            LibraryNetworkAccess.$override.withValue(.init(isOffline: { offline }, reportOffline: { offlineNotices += 1 })) {
                LibraryHaptics.$output.withValue(.init { feedback.append($0) }) {
                    for (actions, id) in rows {
                        let row = LibrarySongItem(id: id, title: "Song", artist: "Artist", album: "Album",
                                                  albumArtist: "Artist", trackNumber: 1, artwork: .missing)
                        actions.playNext(row)
                        actions.playLater(row)
                    }
                }
            }
        }
        invoke(offline: true)
        XCTAssertEqual(app.player.queue.map(\.id), Array(repeating: path, count: 6))
        XCTAssertEqual(feedback, Array(repeating: .impact, count: 6))
        try FileManager.default.removeItem(at: file)
        XCTAssertTrue(store.availableFileIDs.contains(12))
        invoke(offline: true)
        XCTAssertEqual(offlineNotices, 6)
        XCTAssertFalse(home.showsLogin || artist.showsLogin || search.showsLogin)
        invoke(offline: false)
        XCTAssertTrue(home.showsLogin && artist.showsLogin && search.showsLogin)
        XCTAssertEqual(app.player.queue.count, 6)
        XCTAssertEqual(feedback.count, 6)

        let otherPath = "网易云/Other [55].flac"
        let cachedRow = LibrarySongItem(id: otherPath, title: "Other", artist: "Artist", album: "Album",
                                        albumArtist: "Artist", trackNumber: 1, artwork: .missing)
        app.songLibrary.replace([cachedRow])
        XCTAssertNil(store.records[55])
        LibraryNetworkAccess.$override.withValue(.init(isOffline: { false }, reportOffline: { XCTFail() })) {
            for (actions, _) in rows { actions.playNext(cachedRow) }
            guard case .error = app.toasts.current?.toast else { return XCTFail("Missing file must report an error") }
        }
        XCTAssertEqual(app.player.queue.count, 6)
        LibraryNetworkAccess.$override.withValue(.init(isOffline: { true }, reportOffline: { offlineNotices += 1 })) {
            for (actions, _) in rows { actions.playLater(cachedRow) }
        }
        XCTAssertEqual(offlineNotices, 9)
        XCTAssertEqual(app.player.queue.count, 6)

        try Data([2]).write(to: root.appending(path: "Music/" + otherPath))
        LibraryNetworkAccess.$override.withValue(.init(isOffline: { true }, reportOffline: { XCTFail() })) {
            for (actions, _) in rows { actions.playLater(cachedRow) }
        }
        XCTAssertEqual(app.player.queue.suffix(3).map(\.id), Array(repeating: otherPath, count: 3))
    }

    @MainActor func testAccountCredentialReadFailurePreservesDownloadJobsAndFiles() async throws {
        let root = try directory(), job = try stage(root)
        let path = "网易云/Album [3]/01 Existing [99].flac"
        let file = root.appending(path: "Music/" + path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("existing-audio".utf8).write(to: file)
        let record = NeteaseDownloadRecord(metadata: song(99), relativePath: path, lyricsRelativePath: nil,
                                           quality: .lossless, downloadedAt: Date(), ownerID: 1)
        try persist(Saved(records: [record], jobs: [job]), root: root)
        let originalIndex = try Data(contentsOf: root.appending(path: "index.json"))
        let store = store(root)
        await store.restore()
        let account = account(downloads: store) { throw NeteaseAccountError.keychain(-25308) }
        await account.restoreCachedContent()
        await account.resumeRestoredDownloads()
        XCTAssertEqual(account.restoredPlaybackIdentity, .pending)
        XCTAssertEqual(store.states[12], .queued)
        XCTAssertEqual(store.records[99], record); XCTAssertEqual(store.resource(songID: 99), file)
        XCTAssertEqual(try Data(contentsOf: root.appending(path: "index.json")), originalIndex)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appending(path: "Transfers/" + job.stagedFilename!).path))
    }
    @MainActor func testAccountLogoutCancelsProcessingAndKeepsOfflineFile() async throws {
        let root = try directory(), job = try stage(root), gate = DownloadProcessingGate()
        let path = "网易云/Album [3]/01 Existing [99].flac"
        let file = root.appending(path: "Music/" + path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("existing-audio".utf8).write(to: file)
        let record = NeteaseDownloadRecord(metadata: song(99), relativePath: path, lyricsRelativePath: nil,
                                           quality: .lossless, downloadedAt: Date(), ownerID: 1)
        try persist(Saved(records: [record], jobs: [job]), root: root)
        let store = store(root, responses: [#"{"code":200}"#]) { source, _, _, staging in
            await gate.pause()
            let output = staging.appending(path: "late.flac")
            try FileManager.default.copyItem(at: source, to: output)
            return output
        }
        let session = try saved()
        let account = account(downloads: store) { session }
        await account.restoreCachedContent()
        XCTAssertEqual(store.states[12], .queued)
        XCTAssertNil(store.userID)
        XCTAssertTrue(NeteaseReplySequenceProtocol.state.withLock { $0.paths.isEmpty })
        await account.resumeRestoredDownloads()
        await gate.waitUntilStarted()
        let logout = Task { try await account.logout() }
        while store.userID != nil { await Task.yield() }
        await gate.open(); try await logout.value
        XCTAssertEqual(account.restoredPlaybackIdentity, .signedOut)
        XCTAssertNil(store.states[12]); XCTAssertNil(store.records[12])
        XCTAssertEqual(store.records[99], record); XCTAssertEqual(store.resource(songID: 99), file)
        XCTAssertEqual(try Data(contentsOf: file), Data("existing-audio".utf8))
    }
    @MainActor func testFinalCommitRemainsConsistentDuringStopAndAccountSwitch() async throws {
        for switchingAccount in [false, true] {
            let root = try directory(), job = try stage(root), gate = DownloadProcessingGate()
            try persist(Saved(jobs: [job]), root: root)
            let held = Mutex(false)
            let store = store(root, responses: [#"{"code":200}"#], writer: { data, url in
                let snapshot = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                let shouldPause = (snapshot?["records"] as? [Any])?.count == 1 && held.withLock { value in
                    if value { return false }; value = true; return true
                }
                if shouldPause { await gate.pause() }
                try await NeteaseDownloadStore.writeIndexFile(data, url)
            })
            await store.activate(try saved())
            await gate.waitUntilStarted()
            let replacement = try saved(2)
            let action = Task {
                if switchingAccount { await store.activate(replacement) }
                else { await store.stop(songIDs: [12]) }
            }
            if switchingAccount { while store.userID != 2 { await Task.yield() } }
            else { await Task.yield() }
            await gate.open()
            await action.value
            await store.waitForProcessing()
            let data = try Data(contentsOf: root.appending(path: "index.json"))
            let snapshot = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual((snapshot["jobs"] as? [Any])?.count, 0)
            XCTAssertEqual((snapshot["records"] as? [Any])?.count, 1)
            XCTAssertNotNil(store.resource(songID: 12))
        }
    }

    @MainActor func testCorruptIndexDoesNotOverwriteSavedData() async throws {
        let root = try directory(), original = Data("broken-index".utf8)
        try original.write(to: root.appending(path: "index.json"))
        let store = store(root)
        await store.restore(); await store.activate(try saved())
        XCTAssertFalse(store.isRestored)
        XCTAssertNotNil(store.error)
        XCTAssertNotNil(store.storageRestoreError)
        XCTAssertEqual(try Data(contentsOf: root.appending(path: "index.json")), original)
    }
    @MainActor func testAccountSwitchWaitsForProcessingAndRejectsLateResult() async throws {
        let root = try directory(), job = try stage(root), gate = DownloadProcessingGate()
        try persist(Saved(jobs: [job]), root: root)
        let store = store(root, responses: [#"{"code":200}"#]) { file, _, _, staging in
            await gate.pause()
            let output = staging.appending(path: "late.flac")
            try FileManager.default.copyItem(at: file, to: output)
            return output
        }
        await store.restore(); await store.activate(try saved()); await gate.waitUntilStarted()
        let replacement = try saved(2)
        let switchTask = Task { await store.activate(replacement) }
        while store.userID != 2 { await Task.yield() }
        await gate.open(); await switchTask.value
        XCTAssertEqual(store.userID, 2); XCTAssertTrue(store.records.isEmpty)
        XCTAssertNil(store.resource(songID: 12)); XCTAssertNil(store.states[12])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "Processing/" + job.id.uuidString).path))
    }
    @MainActor func testRepeatedCredentialSwitchCleansCancelledProcessing() async throws {
        let root = try directory(), job = try stage(root), gate = DownloadProcessingGate()
        try persist(Saved(jobs: [job]), root: root)
        let store = store(root, responses: [#"{"code":200}"#]) { source, _, _, staging in
            await gate.pause()
            let output = staging.appending(path: "late.flac")
            try FileManager.default.copyItem(at: source, to: output)
            return output
        }
        await store.restore()
        await store.activate(try saved())
        await gate.waitUntilStarted()
        let replacement = NeteaseSavedSession(profile: try saved().profile,
            credential: try .init(musicU: "replacement"))
        let originalRevision = store.sessionRevision
        let first = Task { await store.activate(replacement) }
        while store.sessionRevision == originalRevision { await Task.yield() }
        let firstRevision = store.sessionRevision
        let second = Task { await store.activate(replacement) }
        while store.sessionRevision == firstRevision { await Task.yield() }
        await gate.open()
        await first.value
        await second.value
        await store.waitForProcessing()
        XCTAssertEqual(store.userID, replacement.profile.userID)
        XCTAssertNil(store.states[12])
        XCTAssertNil(store.resource(songID: 12))
        let data = try Data(contentsOf: root.appending(path: "index.json"))
        let snapshot = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual((snapshot["jobs"] as? [Any])?.count, 0)
    }

    @MainActor func testStoppingProcessingRetainsExistingCompletedFiles() async throws {
        let root = try directory(), job = try stage(root), gate = DownloadProcessingGate()
        let path = "网易云/Other [4]/01 Existing [99].flac"
        let existingURL = root.appending(path: "Music/" + path)
        try FileManager.default.createDirectory(at: existingURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("existing".utf8).write(to: existingURL)
        let record = NeteaseDownloadRecord(metadata: song(99), relativePath: path, lyricsRelativePath: nil, quality: .high, downloadedAt: Date())
        try persist(Saved(records: [record], jobs: [job]), root: root)
        let store = store(root, responses: [#"{"code":200}"#]) { file, _, _, staging in
            await gate.pause()
            let output = staging.appending(path: "late.flac")
            try FileManager.default.copyItem(at: file, to: output)
            return output
        }
        await store.restore(); await store.activate(try saved()); await gate.waitUntilStarted()
        let stop = Task { await store.stop(songIDs: [12, 99]) }
        await Task.yield(); await gate.open(); await stop.value
        XCTAssertNil(store.records[12]); XCTAssertEqual(store.records[99], record)
        XCTAssertEqual(try Data(contentsOf: existingURL), Data("existing".utf8))
    }

    @MainActor func testStoppingAnOldAttemptPreservesReplacementDownloadState() async throws {
        let root = try directory(), oldJob = try stage(root), gate = DownloadProcessingGate()
        try persist(Saved(jobs: [oldJob]), root: root)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PendingDownloadProtocol.self]
        let transport = NeteaseDownloadTransport(spool: root.appending(path: "Transfers"), configuration: configuration)
        let cancelled = expectation(description: "old processor cancelled")
        let replacementStarted = expectation(description: "replacement transfer started")
        let store = store(root, transport: transport, responses: [
            #"{"code":200}"#,
            #"{"code":200,"songs":[{"id":12,"name":"Song","ar":[{"name":"Artist"}],"al":{"id":3,"name":"Album"},"dt":60000}]}"#,
            #"{"code":200,"album":{"id":3,"name":"Album","size":0},"songs":[]}"#,
            #"{"code":200,"data":{"id":12,"url":"https://download.invalid/pending","type":"flac","level":"lossless"}}"#
        ], processor: { _, _, _, _ in
            await withTaskCancellationHandler { await gate.pause() } onCancel: { cancelled.fulfill() }
            throw CancellationError()
        })
        await store.activate(try saved())
        await gate.waitUntilStarted()
        store.onProgressChanged = { [weak store] id in
            if id == 12, store?.states[id] == .downloading(0) { replacementStarted.fulfill() }
        }

        let stop = Task { await store.stop(songIDs: [12]) }
        await fulfillment(of: [cancelled], timeout: 2)
        let replacement = await Task { try await store.enqueue(songIDs: [12]) }.result
        if case .success = replacement { await fulfillment(of: [replacementStarted], timeout: 2) }
        await gate.open()
        await stop.value
        try replacement.get()

        XCTAssertEqual(store.states[12], .downloading(0))
        let indexURL = root.appending(path: "index.json")
        let index = try JSONDecoder().decode(Saved.self, from: Data(contentsOf: indexURL))
        XCTAssertEqual(index.jobs.count, 1)
        let replacementJob = try XCTUnwrap(index.jobs.first)
        XCTAssertNotEqual(replacementJob.id, oldJob.id)
        XCTAssertFalse(replacementJob.cancelled)
        XCTAssertNil(store.resource(songID: 12))

        await store.stop(songIDs: [12])
        XCTAssertNil(store.states[12])
        XCTAssertTrue(try JSONDecoder().decode(Saved.self, from: Data(contentsOf: indexURL)).jobs.isEmpty)
    }

    @MainActor func testFailedReplacementDoesNotRestoreTheStoppedDownload() async throws {
        let root = try directory(), oldJob = try stage(root)
        var otherJob = NeteaseDownloadJob(id: UUID(), ownerID: 1, metadata: song(99), requestedQuality: .lossless)
        otherJob.error = "Previous transfer failed"
        try persist(Saved(jobs: [oldJob, otherJob]), root: root)
        let processor = DownloadProcessingGate(), indexWrite = DownloadProcessingGate()
        let cancelled = expectation(description: "old processor cancelled")
        let hasFailedWrite = Mutex(false)
        let store = store(root, responses: [
            #"{"code":200}"#,
            #"{"code":200,"songs":[{"id":12,"name":"Song","ar":[{"name":"Artist"}],"al":{"id":3,"name":"Album"},"dt":60000}]}"#,
            #"{"code":200,"album":{"id":3,"name":"Album","size":0},"songs":[]}"#
        ], processor: { _, _, _, _ in
            await withTaskCancellationHandler { await processor.pause() } onCancel: { cancelled.fulfill() }
            throw CancellationError()
        }, writer: { data, url in
            let snapshot = try JSONDecoder().decode(Saved.self, from: data)
            let includesReplacement = snapshot.jobs.contains { $0.metadata.song.id == 12 && $0.id != oldJob.id }
            if includesReplacement, hasFailedWrite.withLock({ value in
                if value { return false }
                value = true
                return true
            }) {
                await indexWrite.pause()
                throw CocoaError(.fileWriteUnknown)
            }
            try await NeteaseDownloadStore.writeIndexFile(data, url)
        })
        await store.activate(try saved())
        await processor.waitUntilStarted()

        let stop = Task { await store.stop(songIDs: [12, 99]) }
        await fulfillment(of: [cancelled], timeout: 2)
        let replacement = Task { try await store.enqueue(songIDs: [12]) }
        await indexWrite.waitUntilStarted()
        await processor.open()
        let deadline = ContinuousClock.now + .seconds(2)
        while store.states[99] != nil, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertNil(store.states[99])

        await indexWrite.open()
        if case .success = await replacement.result { XCTFail("Expected the replacement index write to fail") }
        await stop.value

        XCTAssertNil(store.states[12])
        XCTAssertNil(store.resource(songID: 12))
        let index = try JSONDecoder().decode(Saved.self, from: Data(contentsOf: root.appending(path: "index.json")))
        XCTAssertTrue(index.jobs.isEmpty)
        XCTAssertFalse(NeteaseReplySequenceProtocol.state.withLock { $0.paths.contains { $0.contains("/download/") } })
    }

    @MainActor func testFailedPlanIsRemovedFromAnUnrelatedPendingIndexWrite() async throws {
        let root = try directory(), indexWrite = DownloadProcessingGate()
        var stoppedJob = NeteaseDownloadJob(id: UUID(), ownerID: 1, metadata: song(99), requestedQuality: .lossless)
        stoppedJob.error = "Previous transfer failed"
        try persist(Saved(jobs: [stoppedJob]), root: root)
        let store = store(root, responses: [
            #"{"code":200,"songs":[{"id":12,"name":"Song","ar":[{"name":"Artist"}],"al":{"id":3,"name":"Album"},"dt":60000}]}"#,
            #"{"code":200,"album":{"id":3,"name":"Album","size":0},"songs":[]}"#
        ], writer: { data, url in
            let index = try JSONDecoder().decode(Saved.self, from: data)
            let ids = Set(index.jobs.map { $0.metadata.song.id })
            if ids == [12, 99] {
                await indexWrite.pause()
                throw CocoaError(.fileWriteUnknown)
            }
            try await NeteaseDownloadStore.writeIndexFile(data, url)
        })
        await store.activate(try saved())

        let plan = Task { try await store.enqueue(songIDs: [12]) }
        await indexWrite.waitUntilStarted()
        XCTAssertEqual(store.states[12], .queued)

        let stop = Task { await store.stop(songIDs: [99]) }
        let deadline = ContinuousClock.now + .seconds(2)
        while store.states[99] != nil, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertNil(store.states[99])
        await indexWrite.open()
        guard case let .failure(error) = await plan.result else {
            XCTFail("Expected the initial plan index write to fail")
            return
        }
        XCTAssertEqual((error as? CocoaError)?.code, .fileWriteUnknown)
        await stop.value

        XCTAssertNil(store.states[12])
        let index = try JSONDecoder().decode(Saved.self, from: Data(contentsOf: root.appending(path: "index.json")))
        XCTAssertTrue(index.jobs.isEmpty)
    }

    @MainActor func testDownloadSourceFallsBackToRequestedQualityWhenCloudLevelIsMissing() async throws {
        let client = client([
            #"{"code":200,"data":{"id":88001,"url":"http://m7.music.126.net/cloud.mp3","type":"mp3","level":null,"size":4096}}"#
        ])
        let source = try await client.downloadSource(id: 88001, quality: .lossless, credential: saved().credential)
        XCTAssertEqual(source.type, "mp3")
        XCTAssertEqual(source.quality, .lossless)
        XCTAssertEqual(source.size, 4096)
    }

    @MainActor func testCloudDownloadPlanningSkipsZeroAlbumIDAndStripsPlaceholderTags() async throws {
        let client = client([
            #"{"code":200,"songs":[{"id":88001,"name":"云盘无标签","ar":[{"id":0,"name":null}],"al":{"id":0,"name":null,"picUrl":null},"dt":60000}]}"#
        ])
        let planned = try await client.downloadSongs(ids: [88001], credential: saved().credential)
        let item = try XCTUnwrap(planned.first)
        XCTAssertEqual(NeteaseReplySequenceProtocol.state.withLock(\.paths), ["/eapi/v3/song/detail"])
        XCTAssertNil(item.song.albumID)
        XCTAssertNil(item.song.artists)

        let root = try directory()
        let jobID = UUID()
        let transfers = root.appending(path: "Transfers", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: transfers, withIntermediateDirectories: true)
        let stagedName = NeteaseDownloadStore.transferFilename(jobID)
        let stagedData = Data("fLaC-cloud".utf8)
        try stagedData.write(to: transfers.appending(path: stagedName))
        let job = NeteaseDownloadJob(id: jobID, ownerID: 1, metadata: item, requestedQuality: .lossless,
            actualQuality: .lossless, type: "flac", expectedSize: Int64(stagedData.count), stagedFilename: stagedName)
        try persist(Saved(jobs: [job]), root: root)
        let captured = Mutex<DownloadedAudioTags.Metadata?>(nil)
        let store = store(root, responses: [#"{"code":200}"#]) { file, _, tags, staging in
            captured.withLock { $0 = tags }
            let output = staging.appending(path: "processed.flac")
            try FileManager.default.copyItem(at: file, to: output)
            return output
        }
        await store.activate(try saved())
        await store.waitForProcessing()

        let tags = try XCTUnwrap(captured.withLock { $0 })
        XCTAssertEqual(tags.title, "云盘无标签")
        XCTAssertEqual(tags.artist, "")
        XCTAssertEqual(tags.album, "")
        XCTAssertEqual(tags.albumArtist, "")
        let relativePath = try XCTUnwrap(store.records[88001]?.relativePath)
        XCTAssertTrue(relativePath.hasPrefix("网易云/未归类单曲 [88001]/"))
        XCTAssertFalse(relativePath.contains("——"))
        XCTAssertFalse(relativePath.contains("[0]"))
    }

    func testOptionalArtworkCancellationCompletesWithoutHanging() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PendingDownloadProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let url = try XCTUnwrap(URL(string: "https://example.com/cover.jpg"))

        for _ in 0..<8 {
            let fetch = Task {
                await NeteaseDownloadStore.optionalArtwork(url, session: session)
            }
            fetch.cancel()
            let data = await fetch.value
            XCTAssertNil(data)
        }
    }
}

private final class PendingDownloadProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}

private actor DownloadProcessingGate {
    var started = false
    var waitingForStart: CheckedContinuation<Void, Never>?
    var release: CheckedContinuation<Void, Never>?
    func pause() async {
        started = true; waitingForStart?.resume(); waitingForStart = nil
        await withCheckedContinuation { release = $0 }
    }
    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { waitingForStart = $0 }
    }
    func open() { release?.resume(); release = nil }
}

final class NeteaseReplySequenceProtocol: URLProtocol, @unchecked Sendable {
    struct State {
        var replies: [String]
        var paths: [String] = []
        var headerFields: [String: String] = [:]
        var holdNext = false
        var onRequest: (@Sendable () -> Void)?
    }
    static let state = Mutex(State(replies: []))
    static func session(_ replies: [String]) -> URLSession {
        state.withLock { $0 = .init(replies: replies) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NeteaseReplySequenceProtocol.self]
        return URLSession(configuration: configuration)
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (response, callback) = Self.state.withLock { value -> (String?, (@Sendable () -> Void)?) in
            value.paths.append(request.url?.path ?? "")
            if value.holdNext { value.holdNext = false; return (nil, value.onRequest) }
            return (value.replies.isEmpty ? #"{"code":200}"# : value.replies.removeFirst(), value.onRequest)
        }
        callback?()
        guard let response else { return }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: Self.state.withLock { $0.headerFields })!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(response.utf8)); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
