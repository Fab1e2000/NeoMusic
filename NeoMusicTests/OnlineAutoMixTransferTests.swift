import XCTest
@testable import NeoMusic

@MainActor
final class OnlineAutoMixTransferTests: XCTestCase {
    func testTimeoutDoesNotFailOtherConsumers() async throws {
        let completion = OnlineTrackCompletion { _, _ in XCTFail("Unexpected publish") }
        do {
            _ = try await completion.wait(timeout: .zero)
            XCTFail("Unfinished data reached the analyzer")
        } catch OnlineTrackCompletion.Failure.timeout {}
        let lease = AutoMixFileLease(url: .temporaryDirectory, version: "v", analysisDirectory: .temporaryDirectory,
                                     access: AutoMixFileAccess(), release: {})
        completion.finish(.success(lease))
        let late = try await completion.wait()
        XCTAssertTrue(late === lease)
    }
}

extension OnlineAutoMixTransferTests {
    private func makeStore() async throws -> NeteaseMusicStore {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let store = NeteaseMusicStore(directory: root, defaults: autoplayTestDefaults())
        await store.activate(NeteaseSavedSession(profile: NeteaseProfile(userID: 1, nickname: "Test", avatarURL: nil),
                                                 credential: try NeteaseCredential(musicU: "fixture")), refresh: false)
        await store.streamCache.refreshUsage()
        store.updateNetworkType(isCellular: false)
        return store
    }

    private func stream(checksum: String? = nil) -> NeteaseMusicStream {
        NeteaseMusicStream(url: URL(string: "https://example.invalid/song.flac")!,
                           expiresAt: Date().addingTimeInterval(300), quality: .lossless,
                           fileExtension: "flac", byteCount: 3, checksum: checksum)
    }

    @discardableResult
    private func complete(_ cache: OnlineStreamCachePlan, bytes: String = "abc", reported: Int64 = 3) throws -> URL {
        let partial = try XCTUnwrap(cache.partialFileURL)
        try FileManager.default.createDirectory(at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(bytes.utf8).write(to: partial)
        try XCTUnwrap(cache.onComplete)(partial, reported)
        return partial
    }

    func testSharedWaitersSurviveCancellationEvictionAndRepeatedAcquisition() async throws {
        let store = try await makeStore()
        let audio = stream(checksum: "900150983cd24fb0d6963f7d28e17f72")
        let (cache, remote) = store.playbackAttachments(owner: 1, songID: 7, stream: audio, autoMixEnabled: true)
        let source = try XCTUnwrap(remote)
        let first = Task { try await source.acquire() }
        let second = Task { try await source.acquire() }
        let cancelled = Task { try await source.acquire() }
        await Task.yield()
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            XCTFail("Cancelled consumer received a file")
        } catch is CancellationError {}
        try complete(cache)
        let lease = try await first.value
        let other = try await second.value
        XCTAssertTrue(lease === other)
        XCTAssertEqual(lease.version, audio.contentVersion)
        let cached = try XCTUnwrap(store.cachedStreamURL(owner: 1, songID: 7, stream: audio))
        let inode = try FileManager.default.attributesOfItem(atPath: cached.path)[.systemFileNumber] as? NSNumber
        XCTAssertNotNil(inode)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: lease.url.path)[.systemFileNumber] as? NSNumber, inode)
        await store.streamCache.clearCache()
        XCTAssertFalse(FileManager.default.fileExists(atPath: cached.path))
        XCTAssertEqual(try Data(contentsOf: lease.url), Data("abc".utf8))
        let replay = try await source.acquire()
        XCTAssertTrue(replay === lease)
        await store.activate(nil)
        XCTAssertFalse(lease.access.isValid)
        XCTAssertFalse(FileManager.default.fileExists(atPath: lease.url.path))
    }

    func testInvalidBytesNeverReachAnalysisOrCache() async throws {
        let store = try await makeStore()
        let audio = stream(checksum: "900150983cd24fb0d6963f7d28e17f72")
        for (bytes, size) in [("bad", 3), ("ab", 2), ("abc", 2)] {
            let (cache, remote) = store.playbackAttachments(owner: 1, songID: 7, stream: audio, autoMixEnabled: true)
            let partial = try complete(cache, bytes: bytes, reported: Int64(size))
            do {
                _ = try await XCTUnwrap(remote).acquire()
                XCTFail("Invalid file was accepted")
            } catch OnlineTrackCompletion.Failure.incomplete {}
            XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
            XCTAssertNil(store.cachedStreamURL(owner: 1, songID: 7, stream: audio))
        }
    }

    func testClearAndLogoutRejectLateCompletions() async throws {
        let store = try await makeStore()
        for logout in [false, true] {
            let (cache, remote) = store.playbackAttachments(owner: 1, songID: 7, stream: stream(), autoMixEnabled: true)
            let source = try XCTUnwrap(remote)
            let pending = Task { try await source.acquire() }
            await Task.yield()
            if logout { await store.activate(nil) } else { await store.streamCache.clearCache() }
            do {
                _ = try await pending.value
                XCTFail("Stale consumer received a file")
            } catch is CancellationError {}
            await store.streamCache.refreshUsage()
            let file = try complete(cache)
            for _ in 0..<100 where FileManager.default.fileExists(atPath: file.path) { await Task.yield() }
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            XCTAssertNil(store.cachedStreamURL(owner: 1, songID: 7, stream: stream()))
        }
    }

    func testCellularAndDisabledCachePolicy() async throws {
        let store = try await makeStore()
        func plan(_ enabled: Bool = true) -> (OnlineStreamCachePlan, AutoMixRemoteSource?) {
            store.playbackAttachments(owner: 1, songID: 7, stream: stream(), autoMixEnabled: enabled)
        }
        store.updateNetworkType(isCellular: true)
        XCTAssertFalse(plan().0.prefetchFullTrack)
        XCTAssertNil(plan().1)
        store.streamCache.allowsCellular = true
        XCTAssertTrue(plan().0.prefetchFullTrack)
        XCTAssertNotNil(plan().1)
        store.streamCache.limit = .disabled
        XCTAssertNil(plan().0.partialFileURL)
        XCTAssertNil(plan().1)
        await store.streamCache.refreshUsage()
        store.updateNetworkType(isCellular: false)
        XCTAssertNil(plan(false).0.partialFileURL)
        XCTAssertNil(plan(false).1)
        let link: URL
        do {
            let (cache, remote) = plan()
            XCTAssertTrue(cache.prefetchFullTrack)
            let partial = try complete(cache)
            let lease = try await XCTUnwrap(remote).acquire()
            link = lease.url
            XCTAssertEqual(lease.version, "lossless:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
            XCTAssertEqual(try Data(contentsOf: link), Data("abc".utf8))
            XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
            XCTAssertEqual(store.streamCache.cachedBytes, 0)
        }
        for _ in 0..<100 where FileManager.default.fileExists(atPath: link.path) { await Task.yield() }
        XCTAssertFalse(FileManager.default.fileExists(atPath: link.path))
    }

    func testUnsupportedSizeAndAccountAreNeverAttached() async throws {
        let store = try await makeStore()
        var audio = stream()
        audio.byteCount = NeteaseAutoMixFiles.fileLimit + 1
        XCTAssertNil(store.playbackAttachments(owner: 1, songID: 7, stream: audio, autoMixEnabled: true).source)
        XCTAssertNil(store.playbackAttachments(owner: 2, songID: 7, stream: stream(), autoMixEnabled: true).source)
    }
}
