import FrontAMNavigation
import SwiftUI
import Network
import XCTest
@testable import NeoMusic

@MainActor
final class AuditAppPlayerTests: XCTestCase {
    private func makeSong(_ id: String) -> LibrarySongItem {
        LibrarySongItem(id: id, title: id, artist: "Artist", album: "Album",
                        albumArtist: "Artist", trackNumber: 0, artwork: .missing, duration: 180)
    }

    func testTabBarFollowsIncomingPageAndReturn() throws {
        let incoming: ColorScheme?
        if #available(iOS 27, *) { incoming = nil } else { incoming = .dark }
        let tabs = AppTabNavigationRegistry(initialTabs: [.library, .home])
        let stack = tabs.navigation(for: .library)
        let nav = stack.makeNavigationController(root: AnyView(EmptyView()))
        let root = try XCTUnwrap(nav.topViewController)
        let detail = stack.makePage(AnyView(EmptyView()), route: nil)
        detail.chrome.setColorScheme(.dark)
        stack.navigationController(nav, willShow: detail, animated: true)
        XCTAssertEqual(tabs.tabBarColorScheme(for: .library), incoming)
        XCTAssertNil(tabs.tabBarColorScheme(for: .home))
        stack.navigationController(nav, willShow: root, animated: true)
        XCTAssertNil(tabs.tabBarColorScheme(for: .library))
        stack.navigationController(nav, willShow: detail, animated: true)
        XCTAssertEqual(tabs.tabBarColorScheme(for: .library), incoming)
    }

    func testTabBarRestoresSystemStyleAfterDarkDetail() async throws {
        struct Host: View {
            let tabs: AppTabNavigationRegistry
            var body: some View {
                FrontAMTabs(selection: .constant(AppTab.library),
                            colorScheme: tabs.tabBarColorScheme(for: .library), order: { [.library] }) { _ in
                    [FrontAMTabItem(id: .library, identifier: "library", title: "资料库", makeController: {
                        tabs.navigation(for: .library).makeNavigationController(root: AnyView(Text("资料库")))
                    })]
                }
            }
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let tabs = AppTabNavigationRegistry(initialTabs: [.library])
        let stack = tabs.navigation(for: .library)
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = .light
        window.rootViewController = UIHostingController(rootView: Host(tabs: tabs))
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        let nav = try XCTUnwrap(stack.navigationController)
        let bar = try XCTUnwrap(nav.tabBarController?.tabBar)
        func checkStyle(_ style: UIUserInterfaceStyle) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while bar.traitCollection.userInterfaceStyle != style && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(bar.traitCollection.userInterfaceStyle, style)
        }
        try await checkStyle(.light)
        let detail = stack.makePage(AnyView(Color.black), route: nil)
        detail.chrome.setColorScheme(.dark)
        nav.pushViewController(detail, animated: false)
        try await checkStyle(.dark)
        nav.popViewController(animated: false)
        try await checkStyle(.light)
    }

    func testBridgePublishesBothProvidersTogether() {
        let app = AppContainer()
        let track = makeSong("local")
        var bridge = OnlineBridge()
        bridge.resolveQueueDownload = { _ in nil }
        bridge.prepareSongForLibraryAction = { _ in nil }
        bridge.favoriteForAccountSong = { _ in nil }
        XCTAssertEqual(app.resolveQueueDownload(track)?.id, track.id)
        XCTAssertNil(app.favoriteForAccountSong)
        app.installOnlineBridge(bridge)
        XCTAssertNil(app.resolveQueueDownload(track))
        XCTAssertNotNil(app.prepareSongForLibraryAction)
        XCTAssertNotNil(app.favoriteForAccountSong)
    }

    func testDisablingShufflePreservesPlayNextAfterCurrentOccurrence() {
        let model = NowPlayingModel(queue: ["a", "b", "c", "d"].map(makeSong), currentIndex: 0, isPlaying: false)
        let original = model.occurrences
        model.isShuffled = true
        model.occurrences = [original[0], original[2], original[1], original[3]]
        model.currentIndex = 1
        model.insertNext([makeSong("x")])
        let insertedID = model.occurrences[2].id
        model.isShuffled = false
        XCTAssertEqual(model.originalOrder, [original[0].id, original[1].id, original[2].id,
                                             insertedID, original[3].id])
    }

    func testSeekDoesNotCountAsListeningTime() throws {
        let model = NowPlayingModel(queue: [makeSong("a")], currentIndex: 0, isPlaying: false, elapsed: 0)
        model.noteReportingTrackLoad(position: 0, uptime: 10)
        model.beginOrUpdateReportingSession(entry: try XCTUnwrap(model.currentEntryID), currentElapsed: 0, uptime: 10)
        model.recordReportingSeek(to: 120, uptime: 10)
        model.sampleActiveReportingSession(currentElapsed: 121, isActivelyPlaying: true, uptime: 11)
        XCTAssertEqual(model.activeReportingSession?.accumulatedSeconds, 1)
    }

    func testReportingDistinguishesEndReasonsAndEnforcesSkipThreshold() throws {
        let model = NowPlayingModel(queue: [makeSong("a"), makeSong("b")], currentIndex: 0, isPlaying: true, elapsed: 0)
        var events: [NowPlayingModel.PlaybackReportingEvent] = []
        model.onPlaybackFinished = { events.append($0) }

        model.noteReportingTrackLoad(position: 0, uptime: 10)
        model.beginOrUpdateReportingSession(entry: try XCTUnwrap(model.currentEntryID), currentElapsed: 0, uptime: 10)
        model.sampleActiveReportingSession(currentElapsed: 2, isActivelyPlaying: true, uptime: 12)
        model.finishReportingSession(reason: .ui, uptime: 12)
        XCTAssertTrue(events.isEmpty)

        model.noteReportingTrackLoad(position: 0, uptime: 20)
        model.beginOrUpdateReportingSession(entry: try XCTUnwrap(model.currentEntryID), currentElapsed: 0, uptime: 20)
        model.sampleActiveReportingSession(currentElapsed: 15, isActivelyPlaying: true, uptime: 35)
        model.finishReportingSession(reason: .ui, uptime: 35)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.last?.endReason, .ui)
        XCTAssertEqual(events.last?.playedSeconds, 15)

        model.noteReportingTrackLoad(position: 0, uptime: 40)
        model.beginOrUpdateReportingSession(entry: try XCTUnwrap(model.currentEntryID), currentElapsed: 0, uptime: 40)
        model.sampleActiveReportingSession(currentElapsed: 180, isActivelyPlaying: true, uptime: 220)
        model.finishReportingSession(reason: .playend, uptime: 220)
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events.last?.endReason, .playend)
        XCTAssertEqual(events.last?.playedSeconds, 180)
    }

    func testBackgroundDraftSnapshotsOnlyWhenPausedAndMergesOnResume() throws {
        let model = NowPlayingModel(queue: [makeSong("a")], currentIndex: 0, isPlaying: true, elapsed: 0)
        var drafts: [NowPlayingModel.PlaybackReportingEvent?] = []
        var finished: [NowPlayingModel.PlaybackReportingEvent] = []
        model.onReportingDraftChanged = { drafts.append($0) }
        model.onPlaybackFinished = { finished.append($0) }

        model.noteReportingTrackLoad(position: 0, uptime: 10)
        model.beginOrUpdateReportingSession(entry: try XCTUnwrap(model.currentEntryID), currentElapsed: 0, uptime: 10)
        model.sampleActiveReportingSession(currentElapsed: 40, isActivelyPlaying: true, uptime: 50)

        // Actively playing in background should not snapshot a draft.
        model.snapshotReportingDraftForBackground(uptime: 50)
        XCTAssertTrue(drafts.isEmpty)

        // Pausing and backgrounding snapshots a draft without finishing the session.
        model.isPlaying = false
        model.pauseReportingSegment(uptime: 50)
        model.snapshotReportingDraftForBackground(uptime: 50)
        XCTAssertEqual(drafts.count, 1)
        XCTAssertEqual(drafts.last??.endReason, .interrupt)
        XCTAssertEqual(drafts.last??.playedSeconds, 40)
        XCTAssertTrue(finished.isEmpty)

        // Resuming clears the draft and merges into one single completion event.
        model.isPlaying = true
        model.sampleActiveReportingSession(currentElapsed: 40, isActivelyPlaying: true, uptime: 100)
        XCTAssertEqual(drafts.count, 2)
        XCTAssertNil(drafts.last ?? nil)
        model.sampleActiveReportingSession(currentElapsed: 180, isActivelyPlaying: true, uptime: 240)
        model.finishReportingSession(reason: .playend, uptime: 240)
        XCTAssertEqual(finished.count, 1)
        XCTAssertEqual(finished.first?.endReason, .playend)
        XCTAssertEqual(finished.first?.playedSeconds, 180)
    }

    func testNetworkPathClassificationAndDebounceSuppressUnstableWiFiFlaps() async throws {
        XCTAssertEqual(
            NeteaseMusicStore.classifyNetworkPath(status: .satisfied, interfaceTypes: [.wifi, .cellular]).isCellular,
            false
        )
        XCTAssertEqual(
            NeteaseMusicStore.classifyNetworkPath(status: .satisfied, interfaceTypes: [.other, .wifi, .cellular]).isCellular,
            false
        )
        XCTAssertEqual(
            NeteaseMusicStore.classifyNetworkPath(status: .satisfied, interfaceTypes: [.cellular, .wifi]).isCellular,
            true
        )
        let offline = NeteaseMusicStore.classifyNetworkPath(status: .unsatisfied, interfaceTypes: [])
        XCTAssertTrue(offline.isOffline)
        XCTAssertNil(offline.isCellular)

        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let suiteName = "NeoMusicTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: dir)
        }

        let artworkSession = PlayerTestFixtures.makeOfflineURLSession()
        defer { artworkSession.invalidateAndCancel() }
        let store = NeteaseMusicStore(directory: dir, defaults: defaults, artworkSession: artworkSession, networkTypeDebounce: .milliseconds(80))
        store.wifiQuality = .lossless
        store.cellularQuality = .standard

        var manualChanges = 0
        var networkChanges = 0
        store.onQualityChange = { manualChanges += 1 }
        store.onNetworkQualityChange = { networkChanges += 1 }

        // Initial network type resolves immediately without waiting for debounce.
        store.applyMonitoredNetworkPath(isOffline: false, isCellular: false)
        XCTAssertFalse(store.isCellular)
        XCTAssertEqual(manualChanges, 0)
        XCTAssertEqual(networkChanges, 0)

        // Rapid Wi-Fi Assist flaps and brief offline drops do not trigger quality switches.
        store.applyMonitoredNetworkPath(isOffline: false, isCellular: true)
        try await Task.sleep(for: .milliseconds(25))
        store.applyMonitoredNetworkPath(isOffline: false, isCellular: false)
        store.applyMonitoredNetworkPath(isOffline: false, isCellular: true)
        try await Task.sleep(for: .milliseconds(25))
        store.applyMonitoredNetworkPath(isOffline: true, isCellular: nil)
        store.applyMonitoredNetworkPath(isOffline: false, isCellular: false)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertFalse(store.isCellular)
        XCTAssertEqual(manualChanges, 0)
        XCTAssertEqual(networkChanges, 0)

        // Sustained transition to cellular fires only onNetworkQualityChange, never onQualityChange.
        store.applyMonitoredNetworkPath(isOffline: false, isCellular: true)
        XCTAssertFalse(store.isCellular)
        try await Task.sleep(for: .milliseconds(130))
        XCTAssertTrue(store.isCellular)
        XCTAssertEqual(store.playbackQuality, .standard)
        XCTAssertEqual(manualChanges, 0)
        XCTAssertEqual(networkChanges, 1)

        // Manual setting edit for the active network fires onQualityChange immediately.
        store.cellularQuality = .high
        XCTAssertEqual(manualChanges, 1)
        XCTAssertEqual(networkChanges, 1)
    }

    func testImmediateCellularTransitionDisablesFullTrackPrefetchDuringDebounce() throws {
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let suiteName = "NeoMusicTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: dir)
        }

        let artworkSession = PlayerTestFixtures.makeOfflineURLSession()
        defer { artworkSession.invalidateAndCancel() }
        let store = NeteaseMusicStore(directory: dir, defaults: defaults, artworkSession: artworkSession, networkTypeDebounce: .seconds(3))
        store.streamCache.allowsCellular = false
        let stream = NeteaseMusicStream(
            url: URL(string: "https://example.com/song/1.flac")!,
            expiresAt: Date().addingTimeInterval(300),
            quality: .lossless,
            fileExtension: "flac",
            byteCount: 20_000_000,
            checksum: nil
        )

        store.applyMonitoredNetworkPath(isOffline: false, isCellular: false)
        XCTAssertTrue(store.streamCacheConfiguration(owner: 1, songID: 1, stream: stream).prefetchFullTrack)

        // Immediately upon leaving Wi-Fi, quality stays debounced but cellular prefetch is blocked right away.
        store.applyMonitoredNetworkPath(isOffline: false, isCellular: true)
        XCTAssertFalse(store.isCellular)
        XCTAssertTrue(store.isImmediateCellular)
        XCTAssertFalse(store.streamCacheConfiguration(owner: 1, songID: 1, stream: stream).prefetchFullTrack)

        // Returning to Wi-Fi within debounce re-enables prefetch immediately.
        store.applyMonitoredNetworkPath(isOffline: false, isCellular: false)
        XCTAssertFalse(store.isImmediateCellular)
        XCTAssertTrue(store.streamCacheConfiguration(owner: 1, songID: 1, stream: stream).prefetchFullTrack)
    }
}
