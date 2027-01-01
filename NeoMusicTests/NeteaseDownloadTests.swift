import Foundation
import Observation
import Synchronization
import XCTest
@testable import NeoMusic

final class NeteaseDownloadTests: XCTestCase, @unchecked Sendable {
    struct Saved: Codable {
        var records: [NeteaseDownloadRecord] = []
        var collections: [NeteaseDownloadCollection] = []
        var jobs: [NeteaseDownloadJob] = []
    }
    func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url.standardizedFileURL
    }
    func saved(_ id: Int64 = 1) throws -> NeteaseSavedSession {
        try .init(profile: .init(userID: id, nickname: "User", avatarURL: nil), credential: .init(musicU: "test-secret"))
    }
    func song(_ id: Int64 = 12) -> NeteaseDownloadSong {
        .init(song: .init(id: id, title: "Song", artist: "Artist", album: "Album", artworkURL: nil, duration: 60, albumID: 3),
              albumArtist: "Album Artist", trackNumber: 2, discNumber: 1)
    }
    private func client(_ responses: [String]) -> NeteaseMusicClient {
        let session = NeteaseReplySequenceProtocol.session(responses)
        addTeardownBlock { session.invalidateAndCancel() }
        return NeteaseMusicClient(transport: NeteaseAccountClient(session: session))
    }
    @MainActor func store(_ root: URL, transport override: NeteaseDownloadTransport? = nil,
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
    func persist(_ snapshot: Saved, root: URL) throws {
        try JSONEncoder().encode(snapshot).write(to: root.appending(path: "index.json"))
    }
    @MainActor func account(downloads: NeteaseDownloadStore,
                                   read: @escaping @MainActor () async throws -> NeteaseSavedSession?) -> NeteaseAccount {
        NeteaseAccount(readSession: read, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in .init(userID: 1, nickname: "User", avatarURL: nil) },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {}, downloads: downloads)
    }
    func stage(_ root: URL, owner: Int64 = 1, expectedSize: Int64? = nil) throws -> NeteaseDownloadJob {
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
        integration.connect()
        await store.restore()
        await store.activate(try saved())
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
        await store.activate(try saved())

        let expected = try XCTUnwrap(store.records.values.first { $0.relativePath == path }?.songID)
        XCTAssertEqual(changes.withLock { $0 }, 1)
        XCTAssertEqual(store.recordedSongID(at: path), expected)
        XCTAssertNil(store.recordedSongID(at: "Imported.flac"))

        let app = AppContainer()
        let integration = DownloadMusicIntegration(account: account(downloads: store) { nil }, container: app)
        integration.connect()
        withExtendedLifetime(integration) {
            XCTAssertTrue(integration.isOwnedBackingPath(path, provenance: nil))
            XCTAssertFalse(integration.isOwnedBackingPath("Imported.flac", provenance: nil))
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
        integration.connect()
        await account.restoreCachedContent()
        await integration.restore()

        XCTAssertEqual(account.profile?.userID, 1)
        XCTAssertNil(store.userID)
        XCTAssertNotNil(app.downloads.storageRestoreError)
        XCTAssertEqual(try Data(contentsOf: index), original)

        var requestsLogin = false
        let loginPresenter = StubDownloadLoginPresenter { requestsLogin = true }
        integration.setLoginPresenter(loginPresenter)
        let online = LibrarySongItem(id: "netease:1:12", title: "Song", artist: "Artist", album: "Album",
                                     albumArtist: "Artist", trackNumber: 1, artwork: .missing)
        LibraryNetworkAccess.$override.withValue(.init(isOffline: { false }, reportOffline: { XCTFail() })) {
            app.downloads.download([online])
        }
        XCTAssertFalse(requestsLogin)
        XCTAssertEqual(app.toasts.current?.toast.title, app.downloads.storageRestoreError)

        try persist(Saved(), root: root)
        await app.downloads.retryStorageRestore()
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
    @MainActor func testDownloadSourceKeepsHighestSupportedQualityRegardlessOfTagSupport() async throws {
        let fallbackClient = client([
            #"{"code":200,"data":{"id":12,"url":"https://example.com/song.m4a","level":"hires","type":"m4a","size":500}}"#,
            #"{"code":200,"data":{"id":12,"url":"https://example.com/song.ogg","level":"lossless","type":"ogg","size":400}}"#,
            #"{"code":200,"data":{"id":12,"url":"https://example.com/song.aac","level":"exhigh","type":"aac","size":300}}"#,
            #"{"code":200,"data":{"id":12,"url":"https://example.com/song.mp3","level":"standard","type":"mp3","size":200}}"#
        ])
        let source = try await fallbackClient.downloadSource(id: 12, quality: .hiRes, credential: saved().credential)
        XCTAssertEqual(source.type, "m4a")
        XCTAssertEqual(source.quality, .hiRes)
        XCTAssertEqual(source.size, 500)
        XCTAssertEqual(NeteaseReplySequenceProtocol.state.withLock { $0.paths.count }, 1)

        let wavOnlyClient = client([
            #"{"code":200,"data":{"id":12,"url":"https://example.com/song.wav","level":"standard","type":"wav","size":900}}"#
        ])
        let wavSource = try await wavOnlyClient.downloadSource(id: 12, quality: .standard, credential: saved().credential)
        XCTAssertEqual(wavSource.type, "wav")
        XCTAssertEqual(wavSource.size, 900)

        let m4aOnlyClient = client([
            #"{"code":200,"data":{"id":12,"url":"https://example.com/song.m4a","level":"lossless","type":"m4a","size":1200}}"#,
            #"{"code":200,"data":{"id":12,"url":"https://example.com/song.m4a","level":"exhigh","type":"m4a","size":1200}}"#,
            #"{"code":200,"data":{"id":12,"url":"https://example.com/song.m4a","level":"standard","type":"m4a","size":1200}}"#
        ])
        let m4aSource = try await m4aOnlyClient.downloadSource(id: 12, quality: .lossless, credential: saved().credential)
        XCTAssertEqual(m4aSource.type, "m4a")
        XCTAssertEqual(m4aSource.quality, .lossless)
        XCTAssertEqual(m4aSource.size, 1200)

        let oggOnlyClient = client([
            #"{"code":200,"data":{"id":12,"url":"https://example.com/song.ogg","level":"standard","type":"ogg","size":400}}"#
        ])
        do {
            _ = try await oggOnlyClient.downloadSource(id: 12, quality: .standard, credential: saved().credential)
            XCTFail("Expected unsupported ogg format to be rejected")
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
        XCTAssertNil(store.resource(songID: 12))
        XCTAssertNil(store.states[12])
        await store.activate(try saved())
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
        XCTAssertNil(store.resource(songID: 99))
        await store.activate(try saved())
        XCTAssertEqual(store.resource(songID: 99)?.path, audio.path)
        for url in [unrelated, liveProcess.appending(path: leaf), unrelatedProcess.appending(path: "notes.txt"), audio] {
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
    }

    @MainActor func testDownloadSourceFallsBackToRequestedQualityWhenCloudLevelIsMissing() async throws {
        let client = client([
            #"{"code":200,"data":{"id":88001,"url":"http://m7.music.126.net/cloud.mp3","type":"mp3","level":null,"size":4096}}"#,
            #"{"code":200,"data":{"id":88002,"url":"http://m7.music.126.net/cloud.flac","type":"flac","level":null,"size":8192}}"#
        ])
        let mp3Source = try await client.downloadSource(id: 88001, quality: .lossless, credential: saved().credential)
        XCTAssertEqual(mp3Source.type, "mp3")
        XCTAssertEqual(mp3Source.quality, .high)
        XCTAssertEqual(mp3Source.size, 4096)

        let flacSource = try await client.downloadSource(id: 88002, quality: .lossless, credential: saved().credential)
        XCTAssertEqual(flacSource.type, "flac")
        XCTAssertEqual(flacSource.quality, .lossless)
        XCTAssertEqual(flacSource.size, 8192)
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

final class PendingDownloadProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}

actor DownloadProcessingGate {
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
