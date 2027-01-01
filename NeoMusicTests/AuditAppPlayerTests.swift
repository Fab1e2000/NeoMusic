import FrontAMNavigation
import SwiftUI
import Network
import XCTest
@testable import NeoMusic

@MainActor
@Observable
private final class SheetPresentationProbeModel {
    var showsSheet = false
    var observedSchemes: [ColorScheme] = []
}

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

    func testSheetColorSchemeFollowsIncomingLightRootBeforeDidShowAndNeverFlips() async throws {
        // 1. State transition check: willShow(root) immediately clears activeColorScheme while
        //    iOS 27 Scheme A keeps tabBarColorScheme/colorScheme on displayedChrome until didShow.
        let registry = AppTabNavigationRegistry(initialTabs: [.library])
        let regStack = registry.navigation(for: .library)
        let regNav = regStack.makeNavigationController(root: AnyView(EmptyView()))
        let regRoot = try XCTUnwrap(regNav.topViewController)
        let regDetail = regStack.makePage(AnyView(EmptyView()), route: nil)
        regDetail.chrome.setColorScheme(.dark)

        regNav.pushViewController(regDetail, animated: false)
        regStack.navigationController(regNav, willShow: regDetail, animated: false)
        regStack.navigationController(regNav, didShow: regDetail, animated: false)
        let pushDeadline = ContinuousClock.now + .seconds(3)
        while registry.colorScheme(for: .library) != .dark && ContinuousClock.now < pushDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(registry.colorScheme(for: .library), .dark)
        XCTAssertEqual(registry.activeColorScheme(for: .library), .dark)
        XCTAssertEqual(
            AppShell<EmptyView>.resolvedPresentationColorScheme(
                isPlayerPresented: false,
                playerColorScheme: .dark,
                activePageColorScheme: registry.activeColorScheme(for: .library),
                systemColorScheme: .light
            ),
            .dark
        )

        // Simulate pop starting (willShow root) BEFORE didShow fires:
        regStack.navigationController(regNav, willShow: regRoot, animated: true)
        if #available(iOS 27, *) {
            // Scheme A preserved: bottom tab bar & mini-player chrome stay dark until didShow.
            XCTAssertEqual(registry.colorScheme(for: .library), .dark)
            XCTAssertEqual(registry.tabBarColorScheme(for: .library), .dark)
        }
        // Active page is already light root; sheets resolve immediately to system appearance:
        XCTAssertNil(registry.activeColorScheme(for: .library))
        XCTAssertEqual(
            AppShell<EmptyView>.resolvedPresentationColorScheme(
                isPlayerPresented: false,
                playerColorScheme: .dark,
                activePageColorScheme: registry.activeColorScheme(for: .library),
                systemColorScheme: .light
            ),
            .light
        )
        // In system Dark mode, light root must still follow system Dark mode (not hardcoded light).
        XCTAssertEqual(
            AppShell<EmptyView>.resolvedPresentationColorScheme(
                isPlayerPresented: false,
                playerColorScheme: .dark,
                activePageColorScheme: registry.activeColorScheme(for: .library),
                systemColorScheme: .dark
            ),
            .dark
        )
        // Full-screen player open still takes precedence over active page.
        XCTAssertEqual(
            AppShell<EmptyView>.resolvedPresentationColorScheme(
                isPlayerPresented: true,
                playerColorScheme: .dark,
                activePageColorScheme: registry.activeColorScheme(for: .library),
                systemColorScheme: .light
            ),
            .dark
        )

        // 2. Live UIKit + SwiftUI sheet check: dark sheet -> pop tail -> open sheet before didShow.
        struct SheetProbe: View {
            @Environment(\.colorScheme) var scheme
            let model: SheetPresentationProbeModel
            var body: some View {
                Text("Sheet")
                    .onAppear { model.observedSchemes.append(scheme) }
                    .onChange(of: scheme) { _, updated in model.observedSchemes.append(updated) }
            }
        }
        struct Host: View {
            @Environment(\.colorScheme) private var systemColorScheme
            let tabs: AppTabNavigationRegistry
            let model: SheetPresentationProbeModel
            private var resolvedSheetScheme: ColorScheme {
                AppShell<EmptyView>.resolvedPresentationColorScheme(
                    isPlayerPresented: false,
                    playerColorScheme: .dark,
                    activePageColorScheme: tabs.activeColorScheme(for: .library),
                    systemColorScheme: systemColorScheme
                )
            }
            var body: some View {
                FrontAMTabs(selection: .constant(AppTab.library),
                            colorScheme: tabs.tabBarColorScheme(for: .library), order: { [.library] }) { _ in
                    [FrontAMTabItem(id: .library, identifier: "library", title: "资料库", makeController: {
                        tabs.navigation(for: .library).makeNavigationController(root: AnyView(Text("资料库")))
                    })]
                }
                .sheet(isPresented: Bindable(model).showsSheet) {
                    SheetProbe(model: model)
                        .preferredColorScheme(resolvedSheetScheme)
                        .presentationSizing(.page)
                }
            }
        }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let tabs = AppTabNavigationRegistry(initialTabs: [.library])
        let stack = tabs.navigation(for: .library)
        let model = SheetPresentationProbeModel()
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = .light
        let rootHost = UIHostingController(rootView: Host(tabs: tabs, model: model))
        window.rootViewController = rootHost
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()

        let nav = try XCTUnwrap(stack.navigationController)
        let bar = try XCTUnwrap(nav.tabBarController?.tabBar)
        let rootPage = try XCTUnwrap(nav.viewControllers.first)

        // Push dark detail and verify sheet opens dark on dark page.
        let detail = stack.makePage(AnyView(Color.black), route: nil)
        detail.chrome.setColorScheme(.dark)
        nav.pushViewController(detail, animated: false)
        let darkDeadline = ContinuousClock.now + .seconds(5)
        while bar.traitCollection.userInterfaceStyle != .dark && ContinuousClock.now < darkDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(bar.traitCollection.userInterfaceStyle, .dark)

        model.observedSchemes.removeAll()
        model.showsSheet = true
        let darkSheetDeadline = ContinuousClock.now + .seconds(5)
        while (rootHost.presentedViewController?.traitCollection.userInterfaceStyle != .dark
               || model.observedSchemes.last != .dark)
                && ContinuousClock.now < darkSheetDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(rootHost.presentedViewController?.traitCollection.userInterfaceStyle, .dark)
        XCTAssertEqual(model.observedSchemes.last, .dark)
        model.showsSheet = false
        let dismissDeadline = ContinuousClock.now + .seconds(5)
        while rootHost.presentedViewController != nil && ContinuousClock.now < dismissDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }

        // Now start animated pop back to light root and immediately open sheet BEFORE didShow completes.
        model.observedSchemes.removeAll()
        nav.popViewController(animated: true)
        model.showsSheet = true

        let lightSheetDeadline = ContinuousClock.now + .seconds(5)
        while (model.observedSchemes.isEmpty || bar.traitCollection.userInterfaceStyle != .light || stack.displayedChrome?.colorScheme != nil)
                && ContinuousClock.now < lightSheetDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let presented = try XCTUnwrap(rootHost.presentedViewController)
        XCTAssertEqual(presented.traitCollection.userInterfaceStyle, .light)
        XCTAssertEqual(model.observedSchemes, [.light], "Sheet must open in light mode and never flip mid-presentation when didShow arrives")
        XCTAssertTrue(nav.topViewController === rootPage)
        XCTAssertNil(stack.displayedChrome?.colorScheme, "displayedChrome must still settle to light root even when a sheet presents mid-pop")
        XCTAssertEqual(bar.traitCollection.userInterfaceStyle, .light)

        model.showsSheet = false
    }

    func testBridgePublishesBothProvidersTogether() {
        let app = AppContainer()
        let bridge = OnlineBridge(
            downloads: StubManagedDownloadQuery(),
            accountSongs: StubAccountSongServices(favorite: { _ in nil })
        )
        XCTAssertNil(app.onlineBridge.downloads)
        XCTAssertNil(app.onlineBridge.accountSongs)
        app.installOnlineBridge(bridge)
        XCTAssertNotNil(app.onlineBridge.downloads)
        XCTAssertNotNil(app.onlineBridge.accountSongs)
    }

    func testSongLibraryConfigureServicesRebuildsAlbumIndexAndCatalogAtomically() {
        let imported = LibrarySongItem(
            id: "Imported/song.flac", title: "Local", artist: "Artist", album: "Local Album",
            albumArtist: "Artist", trackNumber: 1, artwork: .missing
        )
        let onlineTrack = LibrarySongItem(
            id: "netease:1:42", title: "Cloud", artist: "Artist", album: "Cloud Album",
            albumArtist: "Artist", trackNumber: 1, artwork: .missing, onlineAlbumID: 99
        )
        let backedCloud = LibrarySongItem(
            id: "netease:1:42", title: "Cloud", artist: "Artist", album: "Cloud Album",
            albumArtist: "Artist", trackNumber: 1, artwork: .missing, onlineAlbumID: 99
        )
        let library = SongLibrary(songs: [imported])
        library.replaceOnline([onlineTrack])
        library.replaceOfflineBacked([backedCloud])
        XCTAssertEqual(library.albumIndex.items.map(\.title), ["Local Album"])
        XCTAssertEqual(library.allSongs.map(\.id), [imported.id, onlineTrack.id])

        library.configureServices(
            downloads: StubManagedDownloadQuery(),
            favorites: nil
        )
        XCTAssertEqual(library.albumIndex.items.map(\.title), ["Local Album"])
        XCTAssertEqual(library.allSongs.map(\.id), [imported.id, onlineTrack.id])
    }

    func testLocalLibraryRuntimeResourceResolutionIsOrderIndependent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let audio = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("online.wav"), seconds: 1)
        let probe4Ch = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("acc.wav"), seconds: 1)
        let onlineSong = makeSong("netease:1:99")

        func runScenario(configureBeforeRestore: Bool) async throws {
            let dir = root.appendingPathComponent(configureBeforeRestore ? "before" : "after")
            let app = AppContainer(documents: dir.appendingPathComponent("docs"),
                                   store: dir.appendingPathComponent("store"))
            defer { app.player.shutdownPlayback() }
            let provider = StubRemotePlaybackResourceProvider(
                supportsSingAlong: true,
                online: { id in PlaybackResource(url: audio, quality: "lossless", songID: id) },
                probeSingAlong: { $0 == onlineSong.id },
                resolveSingAlong: { id, level in
                    PlaybackResource(url: probe4Ch, quality: "exhigh", songID: id, disablesAutoMix: true,
                                     channelMix: .fourChannelSingAlong(initialVocalLevel: level))
                }
            )
            if configureBeforeRestore {
                app.runtime.configureServices(downloads: nil, remoteResources: provider)
                await app.runtime.restoreCachedState()
            } else {
                await app.runtime.restoreCachedState()
                app.runtime.configureServices(downloads: nil, remoteResources: provider)
            }
            let resolver = try XCTUnwrap(app.player.resourceResolver)
            XCTAssertFalse(resolver.usesSynchronousLocalResolution)
            XCTAssertTrue(resolver.supportsSingAlong)
            let resolved = try await resolver.resolveResource(for: onlineSong.id)
            XCTAssertEqual(resolved.url, audio)
            let singAlongAvailable = await resolver.probeSingAlongAvailability(for: onlineSong.id)
            XCTAssertEqual(singAlongAvailable, true)
            let accompaniment = try await resolver.resolveSingAlongResource(for: onlineSong.id, initialVocalLevel: 0.3)
            XCTAssertEqual(accompaniment?.url, probe4Ch)
        }

        try await runScenario(configureBeforeRestore: true)
        try await runScenario(configureBeforeRestore: false)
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
        model.configureReporting(StubPlaybackReportingObserver(onFinished: { events.append($0) }))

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

    func testHandoffSettlesPreviousTimelineAndDoesNotCountIncomingOffset() throws {
        let model = NowPlayingModel(queue: [makeSong("a")], currentIndex: 0, isPlaying: true, elapsed: 0)
        var events: [NowPlayingModel.PlaybackReportingEvent] = []
        model.configureReporting(StubPlaybackReportingObserver(onFinished: { events.append($0) }))
        let entry = try XCTUnwrap(model.currentEntryID)
        model.noteReportingTrackLoad(position: 0, uptime: 0)
        model.beginOrUpdateReportingSession(entry: entry, currentElapsed: 176, uptime: 176)
        model.finishReportingSession(reason: .playend, finalElapsed: 180, uptime: 180)
        model.noteReportingTrackLoad(position: 18, uptime: 180)
        model.beginOrUpdateReportingSession(entry: entry, currentElapsed: 22, uptime: 184)
        model.finishReportingSession(reason: .ui, finalElapsed: 53, uptime: 215)
        XCTAssertEqual(events.map(\.playedSeconds), [180, 35])
    }

    func testReportHandoffsForVeryShortAndLongTracksAfterSeekAndPauses() throws {
        for length in [2, 10800] {
            let song = LibrarySongItem(id: "track", title: "Track", artist: "", album: "",
                                       albumArtist: "", trackNumber: 0, artwork: .missing, duration: length)
            let model = NowPlayingModel(queue: [song], currentIndex: 0, isPlaying: true, elapsed: 0)
            var events: [NowPlayingModel.PlaybackReportingEvent] = []
            model.configureReporting(StubPlaybackReportingObserver(onFinished: { events.append($0) }))
            let entry = try XCTUnwrap(model.currentEntryID)
            model.noteReportingTrackLoad(position: 0, uptime: 0)
            model.beginOrUpdateReportingSession(entry: entry, currentElapsed: 0, uptime: 0)
            let offset = Double(length - 2)
            if offset > 0 {
                model.recordReportingSeek(to: offset, uptime: 0)
                model.sampleActiveReportingSession(currentElapsed: offset, isActivelyPlaying: true, uptime: 0)
            }
            for time in [0.0, 60.0] {
                model.sampleActiveReportingSession(currentElapsed: offset, isActivelyPlaying: false, uptime: time)
                model.sampleActiveReportingSession(currentElapsed: offset, isActivelyPlaying: true, uptime: time + 60)
            }
            model.finishReportingSession(reason: .playend, finalElapsed: Double(length), uptime: 122)
            XCTAssertEqual(events.map(\.playedSeconds), [2])
        }
    }

    func testStreamCacheIsNotAnExplicitDownload() throws {
        let model = NowPlayingModel(queue: [makeSong("a")], currentIndex: 0, isPlaying: true, elapsed: 0)
        model.loadedResourceURL = URL(fileURLWithPath: "/StreamCache/a")
        model.isPlayingDownloadedResource = false
        model.beginOrUpdateReportingSession(entry: try XCTUnwrap(model.currentEntryID), currentElapsed: 0)
        XCTAssertFalse(try XCTUnwrap(model.activeReportingSession).isDownloaded)
    }

    func testBackgroundDraftSnapshotsOnlyWhenPausedAndMergesOnResume() throws {
        let model = NowPlayingModel(queue: [makeSong("a")], currentIndex: 0, isPlaying: true, elapsed: 0)
        var drafts: [NowPlayingModel.PlaybackReportingEvent?] = []
        var finished: [NowPlayingModel.PlaybackReportingEvent] = []
        model.configureReporting(StubPlaybackReportingObserver(
            onFinished: { finished.append($0) },
            onDraftChanged: { drafts.append($0) }
        ))

        model.noteReportingTrackLoad(position: 0, uptime: 10)
        model.beginOrUpdateReportingSession(entry: try XCTUnwrap(model.currentEntryID), currentElapsed: 0, uptime: 10)
        model.sampleActiveReportingSession(currentElapsed: 40, isActivelyPlaying: true, uptime: 50)

        // Actively playing in background should not snapshot a draft.
        model.snapshotReportingDraftForBackground(uptime: 50)
        XCTAssertTrue(drafts.isEmpty)

        // Pausing and backgrounding snapshots a draft without finishing the session.
        model.isPlaying = false
        model.pauseReportingSegment(uptime: 50)
        XCTAssertEqual(drafts.count, 1, "A lock-screen pause must persist before the next scene change")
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
