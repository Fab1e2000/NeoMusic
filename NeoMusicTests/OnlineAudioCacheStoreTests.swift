import XCTest
@testable import NeoMusic

@MainActor
final class OnlineAudioCacheStoreTests: XCTestCase {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "OnlineAudioCacheStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (defaults, suite)
    }

    private func makeStream(id: Int64 = 1001, quality: NeteaseMusicQuality = .lossless,
                            ext: String = "flac", size: Int64? = nil, checksum: String? = nil) -> NeteaseMusicStream {
        NeteaseMusicStream(
            url: URL(string: "https://example.com/song/\(id).\(ext)")!,
            expiresAt: Date().addingTimeInterval(300),
            quality: quality,
            fileExtension: ext,
            byteCount: size,
            checksum: checksum
        )
    }

    func testDisableMeasuresExistingDiskCacheBeforeDeciding() async throws {
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = dir.appendingPathComponent("song.flac")
        try Data([1, 2, 3]).write(to: file)
        let store = OnlineAudioCacheStore(directory: dir, defaults: defaults)
        XCTAssertEqual(store.cachedBytes, 0)
        let confirm = await store.needsDisableConfirmation()
        XCTAssertTrue(confirm)
        XCTAssertEqual(store.cachedBytes, 3)
        XCTAssertTrue(store.limit.isEnabled)
        try FileManager.default.removeItem(at: file)
        let empty = await store.needsDisableConfirmation()
        XCTAssertFalse(empty)
    }

    func testPreferencesPersistLimitAndCellularPolicy() {
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = OnlineAudioCacheStore(directory: dir, defaults: defaults)
        XCTAssertEqual(store.limit, .mb512)
        XCTAssertFalse(store.allowsCellular)

        store.limit = .gb1
        store.allowsCellular = true

        let reloaded = OnlineAudioCacheStore(directory: dir, defaults: defaults)
        XCTAssertEqual(reloaded.limit, .gb1)
        XCTAssertTrue(reloaded.allowsCellular)
    }

    func testCachedFileLookupRespectsQualityVersionAndDisabledLimit() async throws {
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = OnlineAudioCacheStore(directory: dir, defaults: defaults)
        let owner: Int64 = 42
        let payload = Data(repeating: 0xAB, count: 4096)
        let stream = makeStream(id: 7, quality: .lossless, ext: "flac", size: Int64(payload.count))
        let key = OnlineAudioCacheStore.cacheKey(songID: 7, quality: stream.quality, version: stream.contentVersion)
        let audioDir = dir.appendingPathComponent("\(owner)/Audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        let file = audioDir.appendingPathComponent(key).appendingPathExtension("flac")
        try payload.write(to: file)

        store.open(owner: owner)
        await store.refreshUsage()
        XCTAssertEqual(store.cachedBytes, Int64(payload.count))

        // Matching quality hits cache.
        XCTAssertEqual(store.cachedFileURL(owner: owner, songID: 7, stream: stream)?.standardizedFileURL,
                       file.standardizedFileURL)

        // Different quality does not hit cache.
        let highStream = makeStream(id: 7, quality: .high, ext: "mp3", size: Int64(payload.count))
        XCTAssertNil(store.cachedFileURL(owner: owner, songID: 7, stream: highStream))

        // Disabling cache immediately stops hits and clears files.
        store.limit = .disabled
        XCTAssertNil(store.cachedFileURL(owner: owner, songID: 7, stream: stream))
    }

    func testManualClearCacheRemovesAllFilesAndResetsUsage() async throws {
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = OnlineAudioCacheStore(directory: dir, defaults: defaults)
        let owner: Int64 = 88
        let audioDir = dir.appendingPathComponent("\(owner)/Audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        let file = audioDir.appendingPathComponent("sample.flac")
        try Data(repeating: 0x11, count: 8192).write(to: file)

        store.open(owner: owner)
        await store.refreshUsage()
        XCTAssertEqual(store.cachedBytes, 8192)

        await store.clearCache()
        XCTAssertEqual(store.cachedBytes, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testAccountSwitchRemovesPreviousOwnerCache() async throws {
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = OnlineAudioCacheStore(directory: dir, defaults: defaults)
        let firstAudio = dir.appendingPathComponent("10/Audio", isDirectory: true)
        try FileManager.default.createDirectory(at: firstAudio, withIntermediateDirectories: true)
        let firstFile = firstAudio.appendingPathComponent("a.flac")
        try Data(repeating: 0x22, count: 2048).write(to: firstFile)

        store.open(owner: 20)
        // Wait briefly for async prepareOwnerStorage to complete.
        for _ in 0..<20 where FileManager.default.fileExists(atPath: firstFile.path) {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstFile.path))
        await store.refreshUsage()
        XCTAssertEqual(store.cachedBytes, 0)
    }

    func testSingleChannelStreamCacheConfigurationCommitsCompletedFile() async throws {
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = OnlineAudioCacheStore(directory: dir, defaults: defaults)
        let owner: Int64 = 77
        store.open(owner: owner)

        let payload = Data(repeating: 0x5A, count: 16_384)
        let stream = makeStream(id: 99, quality: .lossless, ext: "flac", size: Int64(payload.count))

        // On cellular with allowsCellular == false, prefetch is off, but partial file is still allocated for replay.
        let cellularConfig = store.makeStreamCacheConfiguration(owner: owner, songID: 99, stream: stream, isCellular: true)
        XCTAssertFalse(cellularConfig.prefetchFullTrack)
        XCTAssertNotNil(cellularConfig.partialFileURL)

        // On Wi-Fi, prefetch is enabled and completing the partial file promotes it into the audio cache.
        let wifiConfig = store.makeStreamCacheConfiguration(owner: owner, songID: 99, stream: stream, isCellular: false)
        XCTAssertTrue(wifiConfig.prefetchFullTrack)
        let partialURL = try XCTUnwrap(wifiConfig.partialFileURL)
        try FileManager.default.createDirectory(at: partialURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try payload.write(to: partialURL)

        wifiConfig.onComplete?(partialURL, Int64(payload.count))

        // The atomic rename precedes pruning and publication of usage on the main actor.
        for _ in 0..<40 where store.cachedBytes != Int64(payload.count) {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertNotNil(store.cachedFileURL(owner: owner, songID: 99, stream: stream))
        XCTAssertEqual(store.cachedBytes, Int64(payload.count))
    }

    func testRemoveFollowedImmediatelyByOpenForSameOwnerPreservesNewCache() async throws {
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = OnlineAudioCacheStore(directory: dir, defaults: defaults)
        let owner: Int64 = 77
        let staleDir = dir.appendingPathComponent("\(owner)/Audio", isDirectory: true)
        try FileManager.default.createDirectory(at: staleDir, withIntermediateDirectories: true)
        let staleFile = staleDir.appendingPathComponent("stale.flac")
        try Data(repeating: 0x01, count: 1024).write(to: staleFile)

        store.open(owner: owner)
        await store.refreshUsage()
        XCTAssertEqual(store.cachedBytes, 1024)

        // Simulate same-account re-login where remove(owner:) and open(owner:) happen back-to-back.
        store.remove(owner: owner)
        store.open(owner: owner)
        await store.refreshUsage()

        XCTAssertFalse(FileManager.default.fileExists(atPath: staleFile.path))
        XCTAssertEqual(store.cachedBytes, 0)

        let payload = Data(repeating: 0x7E, count: 4096)
        let stream = makeStream(id: 505, quality: .lossless, ext: "flac", size: Int64(payload.count))
        let config = store.makeStreamCacheConfiguration(owner: owner, songID: 505, stream: stream, isCellular: false)
        let partialURL = try XCTUnwrap(config.partialFileURL)
        try FileManager.default.createDirectory(at: partialURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try payload.write(to: partialURL)
        config.onComplete?(partialURL, Int64(payload.count))
        for _ in 0..<40 where store.cachedFileURL(owner: owner, songID: 505, stream: stream) == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        await store.refreshUsage()

        XCTAssertNotNil(store.cachedFileURL(owner: owner, songID: 505, stream: stream))
        XCTAssertEqual(store.cachedBytes, Int64(payload.count))
    }

    func testCacheLimitsMatchDecimalFileDisplayUnits() {
        XCTAssertEqual(OnlineAudioCacheLimit.disabled.byteLimit, 0)
        XCTAssertEqual(OnlineAudioCacheLimit.disabled.title, "关闭缓存")
        XCTAssertEqual(OnlineAudioCacheLimit.mb256.byteLimit, 256_000_000)
        XCTAssertEqual(OnlineAudioCacheLimit.mb512.byteLimit, 512_000_000)
        XCTAssertEqual(OnlineAudioCacheLimit.gb1.byteLimit, 1_000_000_000)
        XCTAssertEqual(OnlineAudioCacheLimit.gb2.byteLimit, 2_000_000_000)

        for limit in OnlineAudioCacheLimit.allCases where limit.isEnabled {
            let formatted = ByteCountFormatter.string(fromByteCount: limit.byteLimit, countStyle: .file)
            XCTAssertEqual(formatted, limit.title)
        }
    }
}
