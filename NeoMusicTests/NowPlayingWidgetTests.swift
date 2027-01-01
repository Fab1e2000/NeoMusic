import XCTest
import CryptoKit
import FrontAMCore
import Synchronization
import UIKit
@testable import NeoMusic

@MainActor
final class NowPlayingWidgetTests: XCTestCase {
    func testWidgetReusesArtworkColorAndOriginalThumbnailName() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let data = try XCTUnwrap(PlayerTestFixtures.artwork().pngData())
        let count = Mutex(0)
        let colors = AlbumArtworkBackdropPreparer { _ in
            count.withLock { $0 += 1 }
            return AlbumArtworkBackdrop(red: 0.2, green: 0.4, blue: 0.6)
        }
        let request = NowPlayingWidgetCoordinator.TrackPublishRequest(
            id: "song", title: "Song", artist: "Artist", artworkFileURL: nil, artworkData: data, backdrop: nil)
        let first = await NowPlayingWidgetCoordinator.buildTrack(request, artworkDir: directory, colors: colors)
        let second = await NowPlayingWidgetCoordinator.buildTrack(request, artworkDir: directory, colors: colors)
        let prefix = SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(first.artworkFileName, prefix + "-384.jpg")
        XCTAssertEqual(first.backdrop, NowPlayingWidgetBackdrop(red: 0.2, green: 0.4, blue: 0.6))
        XCTAssertEqual(first, second)
        XCTAssertEqual(count.withLock { $0 }, 1)
    }

    func testSnapshotStoreRoundTripAndArtworkPruning() throws {
        let tempBase = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        XCTAssertEqual(NowPlayingWidgetStore.readSnapshot(baseURL: tempBase), .empty)

        let artworkDir = try XCTUnwrap(NowPlayingWidgetStore.artworkDirectoryURL(baseURL: tempBase))
        try FileManager.default.createDirectory(at: artworkDir, withIntermediateDirectories: true)
        let keptFile = artworkDir.appending(path: "keep.jpg")
        let staleFile = artworkDir.appending(path: "stale.jpg")
        try Data([0xFF, 0xD8, 0xFF]).write(to: keptFile)
        try Data([0x00, 0x01]).write(to: staleFile)

        let track = NowPlayingWidgetTrack(
            id: "song-1",
            title: "星夜巡航",
            artist: "陈粒",
            artworkFileName: "keep.jpg",
            backdrop: NowPlayingWidgetBackdrop(red: 0.2, green: 0.3, blue: 0.7)
        )
        let snapshot = NowPlayingWidgetSnapshot(
            version: NowPlayingWidgetSnapshot.currentVersion,
            updatedAt: Date(timeIntervalSince1970: 1_750_000_000),
            sourceKind: .queue,
            current: track
        )

        XCTAssertTrue(NowPlayingWidgetStore.writeSnapshot(snapshot, baseURL: tempBase))
        let loaded = NowPlayingWidgetStore.readSnapshot(baseURL: tempBase)
        XCTAssertEqual(loaded.current, track)
        XCTAssertEqual(loaded.sourceKind, .queue)

        XCTAssertEqual(
            NowPlayingWidgetStore.artworkFileURL(named: "keep.jpg", baseURL: tempBase)?.standardizedFileURL,
            keptFile.standardizedFileURL
        )
        XCTAssertNil(NowPlayingWidgetStore.artworkFileURL(named: "../keep.jpg", baseURL: tempBase))
        XCTAssertNil(NowPlayingWidgetStore.artworkFileURL(named: "missing.jpg", baseURL: tempBase))

        NowPlayingWidgetStore.pruneArtwork(keeping: ["keep.jpg"], baseURL: tempBase)
        XCTAssertTrue(FileManager.default.fileExists(atPath: keptFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleFile.path))
    }

    func testSnapshotStoreRejectsIncompatibleVersion() throws {
        let tempBase = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let invalid = NowPlayingWidgetSnapshot(
            version: NowPlayingWidgetSnapshot.currentVersion + 99,
            updatedAt: Date(),
            sourceKind: .queue,
            current: nil
        )
        XCTAssertTrue(NowPlayingWidgetStore.writeSnapshot(invalid, baseURL: tempBase))
        XCTAssertEqual(NowPlayingWidgetStore.readSnapshot(baseURL: tempBase), .empty)
    }

    func testNowPlayingModelWidgetStateCallback() {
        let songA = LibrarySongItem(id: "a", title: "Track A", artist: "Artist A", album: "Album", albumArtist: "Artist A", trackNumber: 1, artwork: .missing)
        let songB = LibrarySongItem(id: "b", title: "Track B", artist: "Artist B", album: "Album", albumArtist: "Artist B", trackNumber: 2, artwork: .missing)
        let model = NowPlayingModel(queue: [songA, songB], currentIndex: 0, isPlaying: false, elapsed: 0)
        defer { model.shutdownPlayback() }

        var changeCount = 0
        let observer = StubWidgetStateObserver { changeCount += 1 }
        model.setWidgetStateObserver(observer)

        model.currentIndex = 1
        XCTAssertGreaterThan(changeCount, 0)

        let before = changeCount
        model.isPlaying = true
        XCTAssertGreaterThan(changeCount, before)
    }

    func testWidgetCoordinatorLogoutAndAccountSwitchIsolation() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let widgetBase = root.appending(path: "Widget", directoryHint: .isDirectory)
        let stateDir = root.appending(path: "State", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: widgetBase, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionA = try NeteaseSavedSession(
            profile: .init(userID: 100, nickname: "Alice", avatarURL: nil),
            credential: .init(musicU: "cookie-a")
        )
        let sessionB = try NeteaseSavedSession(
            profile: .init(userID: 200, nickname: "Bob", avatarURL: nil),
            credential: .init(musicU: "cookie-b")
        )
        var persistedSession: NeteaseSavedSession? = sessionA
        var validationProfile = sessionA.profile
        let account = NeteaseAccount(
            readSession: { persistedSession },
            saveSession: { persistedSession = $0 },
            deleteSession: { persistedSession = nil },
            validateCredential: { _ in validationProfile },
            cachedAvatar: { _ in nil },
            loadAvatar: { _ in Data() },
            clearAvatarCache: {}
        )
        let container = AppContainer(albumDefaults: autoplayTestDefaults(), documents: root, store: stateDir)
        var reloadCount = 0
        let coordinator = NowPlayingWidgetCoordinator(baseURL: widgetBase, reloadTimelines: { reloadCount += 1 })
        let runtime = AppRuntime(account: account, container: container, widgetCoordinator: coordinator)
        defer { container.player.shutdownPlayback() }

        await account.restoreCachedContent()
        coordinator.attach(runtime: runtime)

        // 1. Signed in as User A with User A's online track + cover artwork.
        let makeSolidPNG: (UIColor) throws -> Data = { color in
            let image = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).image { ctx in
                color.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
            }
            return try XCTUnwrap(image.pngData())
        }
        let coverAData = try makeSolidPNG(.systemIndigo)
        let songA = LibrarySongItem(
            id: OnlineSongIdentity.format(owner: 100, song: 1),
            title: "Alice Track", artist: "Alice Artist", album: "Alice Album",
            albumArtist: "Alice Artist", trackNumber: 1, artwork: .missing, artworkData: coverAData
        )
        container.player.restoreOnlineIdentity(ownerID: "100")
        container.player.play([songA], from: "Cloud", shuffled: false)
        coordinator.scheduleRefresh(immediate: true)
        await coordinator.waitForPendingPublish()

        let snapA = NowPlayingWidgetStore.readSnapshot(baseURL: widgetBase)
        XCTAssertEqual(snapA.sourceKind, .queue)
        XCTAssertEqual(snapA.current?.id, songA.id)
        let coverAFileName = try XCTUnwrap(snapA.current?.artworkFileName)
        XCTAssertNotNil(NowPlayingWidgetStore.artworkFileURL(named: coverAFileName, baseURL: widgetBase))
        XCTAssertGreaterThan(reloadCount, 0)

        // 2. Logout with no pure local songs -> clears User A's snapshot and prunes User A's cover file.
        try await account.logout()
        await Task.yield()
        await coordinator.waitForPendingPublish()

        let snapLoggedOutEmpty = NowPlayingWidgetStore.readSnapshot(baseURL: widgetBase)
        XCTAssertEqual(snapLoggedOutEmpty.sourceKind, .empty)
        XCTAssertNil(snapLoggedOutEmpty.current)
        XCTAssertNil(
            NowPlayingWidgetStore.artworkFileURL(named: coverAFileName, baseURL: widgetBase),
            "User A's cached widget cover must be pruned on logout"
        )

        // 3. Sign back in as User A with a pure local song also in library, then logout ->
        // User A's track clears and widget falls back cleanly to pure local track.
        validationProfile = sessionA.profile
        try await account.completeLogin(credential: sessionA.credential)
        let pureLocalCover = try makeSolidPNG(.systemTeal)
        let pureLocal = LibrarySongItem(
            id: "Local/PureLocal.flac",
            title: "Pure Local Track", artist: "Local Artist", album: "Local Album",
            albumArtist: "Local Artist", trackNumber: 1, artwork: .missing, artworkData: pureLocalCover
        )
        container.songLibrary.replace([pureLocal])
        container.player.restoreOnlineIdentity(ownerID: "100")
        container.player.play([songA], from: "Cloud", shuffled: false)
        coordinator.scheduleRefresh(immediate: true)
        await coordinator.waitForPendingPublish()
        XCTAssertEqual(NowPlayingWidgetStore.readSnapshot(baseURL: widgetBase).current?.id, songA.id)

        try await account.logout()
        await Task.yield()
        await coordinator.waitForPendingPublish()

        let snapLocalFallback = NowPlayingWidgetStore.readSnapshot(baseURL: widgetBase)
        XCTAssertEqual(snapLocalFallback.sourceKind, .localFallback)
        XCTAssertEqual(snapLocalFallback.current?.id, pureLocal.id)
        XCTAssertNil(
            NowPlayingWidgetStore.artworkFileURL(named: coverAFileName, baseURL: widgetBase),
            "User A's cover must not linger after fallback to pure local song"
        )

        // 4. Direct account switch User A -> User B (without intermediate logout) ->
        // User A's snapshot + cover MUST be cleared/replaced and never leak into User B.
        container.songLibrary.replace([])
        validationProfile = sessionA.profile
        try await account.completeLogin(credential: sessionA.credential)
        container.player.restoreOnlineIdentity(ownerID: "100")
        container.player.play([songA], from: "Cloud", shuffled: false)
        coordinator.scheduleRefresh(immediate: true)
        await coordinator.waitForPendingPublish()
        let snapBeforeSwitch = NowPlayingWidgetStore.readSnapshot(baseURL: widgetBase)
        XCTAssertEqual(snapBeforeSwitch.current?.id, songA.id)
        let coverABeforeSwitch = try XCTUnwrap(snapBeforeSwitch.current?.artworkFileName)

        validationProfile = sessionB.profile
        try await account.completeLogin(credential: sessionB.credential)
        await Task.yield()
        await coordinator.waitForPendingPublish()

        let snapAfterSwitch = NowPlayingWidgetStore.readSnapshot(baseURL: widgetBase)
        XCTAssertNotEqual(snapAfterSwitch.current?.id, songA.id, "User A's track must never remain after switching to User B")
        XCTAssertEqual(snapAfterSwitch.sourceKind, .empty)
        XCTAssertNil(NowPlayingWidgetStore.artworkFileURL(named: coverABeforeSwitch, baseURL: widgetBase))
    }
}
