import AVFoundation
import Observation
import XCTest
@testable import NeoMusic

@MainActor
final class AppRuntimeTests: XCTestCase {
    func testApplicationOwnerRestoresDownloadsBeforeAccountWithoutMountingAPage() async {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = NeteaseDownloadTransport(spool: root.appending(path: "Transfers"), configuration: .ephemeral)
        let downloads = NeteaseDownloadStore(directory: root, musicDirectory: root.appending(path: "Music"),
                                             transport: transport)
        var reads = 0
        let account = NeteaseAccount(
            readSession: {
                XCTAssertTrue(downloads.isRestored)
                reads += 1
                return nil
            }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in throw NeteaseAccountError.authenticationRequired },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in throw URLError(.badURL) },
            clearAvatarCache: {}, downloads: downloads)
        let runtime = AppRuntime(account: account, container: AppContainer())
        XCTAssertEqual(reads, 0)
        XCTAssertNil(runtime.startupTask)
        runtime.sceneDidChange(from: .background, to: .active)
        XCTAssertEqual(reads, 0)

        runtime.start()
        runtime.start()
        await runtime.startupTask?.value

        XCTAssertEqual(reads, 1)
        XCTAssertTrue(runtime.container.runtime.isInitialPresentationReady)
        XCTAssertFalse(runtime.container.runtime.isScanning)
        XCTAssertTrue(account.hasRestored)
        XCTAssertEqual(account.restoredPlaybackIdentity, .signedOut)
    }

    func testLibraryStaysHiddenWhenCredentialRestorationIsCancelled() async throws {
        let entered = expectation(description: "Startup reads saved credentials")
        let saved = NeteaseSavedSession(profile: .init(userID: 42, nickname: "Fixture", avatarURL: nil),
                                        credential: try .init(musicU: "fixture"))
        let (readCompletion, finishRead) = AsyncStream<Void>.makeStream()
        var readWasCancelled = false
        let account = NeteaseAccount(
            readSession: {
                entered.fulfill()
                var completion = readCompletion.makeAsyncIterator()
                _ = await completion.next()
                readWasCancelled = Task.isCancelled
                return saved
            }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in XCTFail("Cancelled startup must not revalidate"); return saved.profile },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {})
        let runtime = AppRuntime(account: account, container: AppContainer())
        let localReady = expectation(description: "Local restore finishes while credentials are pending")
        withObservationTracking {
            _ = runtime.container.runtime.isInitialLibraryReady
        } onChange: {
            localReady.fulfill()
        }
        runtime.start()
        let startup = try XCTUnwrap(runtime.startupTask)
        await fulfillment(of: [entered, localReady], timeout: 5)
        XCTAssertTrue(runtime.container.runtime.isInitialLibraryReady)
        XCTAssertFalse(runtime.container.runtime.isInitialPresentationReady)
        XCTAssertFalse(runtime.container.runtime.isInitialPlaybackReady)
        startup.cancel()
        finishRead.finish()
        await startup.value

        XCTAssertTrue(runtime.container.runtime.isInitialLibraryReady)
        XCTAssertFalse(runtime.container.runtime.isInitialPresentationReady)
        XCTAssertTrue(readWasCancelled)
        XCTAssertFalse(account.hasRestored)
        XCTAssertNil(account.profile)
        XCTAssertEqual(account.restoredPlaybackIdentity, .pending)
    }

    func testLibraryOpensBeforeOnlineValidationAndSettlesAfterFailure() async throws {
        let saved = NeteaseSavedSession(profile: .init(userID: 42, nickname: "Fixture", avatarURL: nil),
                                        credential: try .init(musicU: "fixture"))
        let validationStarted = expectation(description: "Startup revalidates the restored account")
        let localReady = expectation(description: "Local cache is restored while validation is pending")
        let presentationReady = expectation(description: "Library opens before online validation settles")
        let (validationCompletion, finishValidation) = AsyncStream<Void>.makeStream()
        let account = NeteaseAccount(
            readSession: { saved }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in
                validationStarted.fulfill()
                var completion = validationCompletion.makeAsyncIterator()
                _ = await completion.next()
                throw URLError(.notConnectedToInternet)
            }, cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {})
        let runtime = AppRuntime(account: account, container: AppContainer())
        let library = runtime.container.runtime
        withObservationTracking {
            _ = library.isInitialLibraryReady
        } onChange: {
            localReady.fulfill()
        }
        withObservationTracking {
            _ = library.isInitialPresentationReady
        } onChange: {
            presentationReady.fulfill()
        }

        runtime.start()
        let startup = try XCTUnwrap(runtime.startupTask)
        await fulfillment(of: [localReady, presentationReady, validationStarted], timeout: 5)
        XCTAssertTrue(library.isInitialPresentationReady)
        XCTAssertNil(account.error)
        finishValidation.finish()
        await startup.value

        XCTAssertTrue(library.isInitialPresentationReady)
        XCTAssertFalse(library.isScanning)
        XCTAssertNotNil(account.error)
        XCTAssertEqual(account.profile?.userID, saved.profile.userID)
    }

    func testLibraryOpensBeforeLocalDirectoryScanCompletes() async throws {
        let documents = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: documents) }
        let root = try LocalMusicScanner.prepareDirectory(documents: documents)
        let store = documents.appending(path: "state")
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        let cached = LocalTrack(id: "cached.mp3", title: "Cached", artist: "Artist", album: "Album",
                                albumArtist: "Artist", trackNumber: 1, duration: 10, artworkData: nil,
                                addedDate: .distantPast)
        try await LocalLibraryTrackCache().write([cached], to: store.appending(path: "tracks.sqlite"))
        do {
            let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
            let audioFile = try AVAudioFile(forWriting: root.appending(path: "new.wav"), settings: format.settings)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4410)!
            buffer.frameLength = 4410
            for index in 0..<4410 { buffer.floatChannelData![0][index] = 0 }
            try audioFile.write(from: buffer)
        }
        let cover = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        try XCTUnwrap(cover.pngData()).write(to: root.appending(path: "cover.png"))

        let scanReached = expectation(description: "Background scan reached backdrop preparation")
        let presentationReady = expectation(description: "Initial presentation opened before scan finished")
        let releaseScan = DispatchSemaphore(value: 0)
        let preparer = AlbumArtworkBackdropPreparer { _ in
            scanReached.fulfill()
            _ = releaseScan.wait(timeout: .now() + 5)
            return nil
        }
        let container = AppContainer(documents: documents, store: store, backdropPreparer: preparer)
        let account = NeteaseAccount(
            readSession: { nil }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in throw NeteaseAccountError.authenticationRequired },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {})
        let runtime = AppRuntime(account: account, container: container)
        withObservationTracking {
            _ = container.runtime.isInitialPresentationReady
        } onChange: {
            presentationReady.fulfill()
        }

        runtime.start()
        let startup = try XCTUnwrap(runtime.startupTask)
        await fulfillment(of: [presentationReady, scanReached], timeout: 5)
        XCTAssertTrue(container.runtime.isInitialPresentationReady)
        XCTAssertEqual(container.songLibrary.localSongs.map(\.id), [cached.id])
        releaseScan.signal()
        await startup.value
        XCTAssertFalse(container.runtime.isScanning)
        XCTAssertEqual(container.songLibrary.localSongs.map(\.id), ["new.wav"])
    }
}
