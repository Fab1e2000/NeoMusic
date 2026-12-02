import XCTest
import SwiftUI
@testable import NeoMusic

@MainActor
final class AppStartupPerformanceTests: XCTestCase {
    func testVisibleCatalogReusesSongBuffersUntilAnAlbumIsHidden() throws {
        let suite = "VisibleCatalog.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppContainer(albumDefaults: defaults)
        let songs = (0..<256).map { index in
            LibrarySongItem(id: "local/\(index)", title: "Song", artist: "Artist", album: "Album \(index % 2)",
                            albumArtist: "Artist", trackNumber: index, artwork: .missing)
        }
        let online = LibrarySongItem(id: "netease:42:123", title: "Online", artist: "Artist", album: "Album 0",
                                     albumArtist: "Artist", trackNumber: 1, artwork: .missing)
        app.songLibrary.replace(songs)
        app.songLibrary.replaceOnline([online])

        func sharesBuffer(_ lhs: [LibrarySongItem], _ rhs: [LibrarySongItem]) -> Bool {
            lhs.withUnsafeBufferPointer { first in
                rhs.withUnsafeBufferPointer { second in first.baseAddress == second.baseAddress }
            }
        }
        XCTAssertTrue(sharesBuffer(app.songs, app.songLibrary.songs))
        XCTAssertTrue(sharesBuffer(app.allSongs, app.songLibrary.allSongs))
        app.deletedAlbums.insert(songs[0].albumID)
        XCTAssertEqual(app.songs, songs.filter { $0.albumID != songs[0].albumID })
        XCTAssertEqual(app.allSongs, app.songLibrary.allSongs.filter { $0.isOnline || $0.albumID != songs[0].albumID })
        XCTAssertTrue(app.allSongs.contains { $0.id == online.id })
    }

    func testPlaybackReadinessEvaluatesCatalogOnlyForFirstEligibleCall() {
        let app = AppContainer()
        let song = LibrarySongItem(id: "local/song", title: "Song", artist: "Artist", album: "Album",
                                   albumArtist: "Artist", trackNumber: 1, artwork: .missing)
        var catalogReads = 0
        func catalog() -> [LibrarySongItem] {
            catalogReads += 1
            return [song]
        }
        app.runtime.completeInitialPlaybackRestoration(ownerID: nil, songs: catalog())
        XCTAssertEqual(catalogReads, 0)
        XCTAssertFalse(app.runtime.isInitialPlaybackReady)
        app.player.occurrences = [.init(song)]
        app.runtime.completeInitialPlaybackRestoration(ownerID: nil, songs: catalog())
        XCTAssertTrue(app.runtime.isInitialPlaybackReady)
        for _ in 0..<8 {
            app.runtime.completeInitialPlaybackRestoration(ownerID: nil, songs: catalog())
        }
        XCTAssertEqual(catalogReads, 1)
    }

    func testPinnedShelfProjectionKeepsArtistArtworkAndUsesVisiblePinnedAlbumIDs() throws {
        let defaults = UserDefaults.standard
        let key = AppDefaultsKey.libraryArtistPreferences
        let original = defaults.object(forKey: key)
        defer { defaults.set(original, forKey: key) }
        let suite = "AppStartupPerformanceTests.\(UUID())"
        let albumDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { albumDefaults.removePersistentDomain(forName: suite) }
        let app = AppContainer(albumDefaults: albumDefaults)
        let prefix = UUID().uuidString
        func song(_ suffix: String, artist: String, artwork: Artwork) -> LibrarySongItem {
            LibrarySongItem(id: "\(prefix)/\(suffix).flac", title: suffix, artist: artist, album: suffix,
                albumArtist: artist, trackNumber: 1, artwork: artwork, albumDirectory: "\(prefix)/\(suffix)")
        }
        let target = song("A", artist: "Pinned \(prefix)", artwork: .favorites)
        let hidden = song("B", artist: "Hidden \(prefix)", artwork: .playlist)
        let unrelated = (0..<100).map { song("Other \($0)", artist: "Unrelated \($0)", artwork: .missing) }
        app.songLibrary.replace([target, hidden] + unrelated)
        app.artistPreferences.registerLocalCredits(in: [target, hidden])
        let identity = try XCTUnwrap(app.artistPreferences.localIdentity(for: target.artist))
        app.artistPreferences.togglePin(identity, name: target.artist, owner: nil)
        app.pinnedAlbums.insert(target.albumID)
        app.pinnedAlbums.insert(hidden.albumID)
        app.deletedAlbums.insert(hidden.albumID)

        let pinned = app.pinned
        XCTAssertEqual(pinned.compactMap { item -> String? in
            if case .album(let id) = item.route { return id }
            return nil
        }, [target.albumID])
        let item = try XCTUnwrap(pinned.first { $0.route == .libraryArtist(identity) })
        let full = try XCTUnwrap(app.libraryArtists.first { $0.id == identity })
        XCTAssertEqual(item.title, full.name)
        guard case .album(let artwork, _) = item.artistAvatar else { return XCTFail("Pinned artist lost its album cover") }
        XCTAssertEqual(artwork, target.artwork)
    }

    func testArtistShelfKeepsCardHeightAndRequestsOnlyVisibleCovers() async throws {
        let scene = try await applicationWindowScene()
        let window = UIWindow(windowScene: scene)
        var requested = Set<String>()
        let albums = (0..<30).map { index in
            LibraryShelfItem(id: "album-\(index)", title: "Album \(index)", subtitle: "2026",
                artwork: .deferred(id: "cover-\(index)", placeholder: .missing), route: .album("album-\(index)"))
        }
        let page = ArtistDetailView(detail: ArtistDetail(name: "Artist", albums: albums))
            .environment(\.artworkLoadAction, ArtworkLoadAction { requested.insert($0) })
        let host = UIHostingController(rootView: page)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !requested.contains("cover-0"), ContinuousClock.now < deadline {
            host.view.layoutIfNeeded()
            if let scroll = verticalPageScroll(in: host.view), scroll.contentSize.height > scroll.bounds.height {
                scroll.setContentOffset(CGPoint(x: 0, y: scroll.contentSize.height - scroll.bounds.height), animated: false)
                scroll.layoutIfNeeded()
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        host.view.layoutIfNeeded()
        XCTAssertTrue(requested.contains("cover-0"), "The visible artist album requests artwork")
        func horizontal(_ view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView, scroll.contentSize.width > scroll.bounds.width + 100 { return scroll }
            return view.subviews.lazy.compactMap(horizontal).first
        }
        let shelf = try XCTUnwrap(horizontal(host.view))
        XCTAssertGreaterThan(shelf.bounds.height, 180)
        XCTAssertLessThan(shelf.bounds.height, 260)
        XCTAssertLessThan(requested.count, albums.count)
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        let screenshot = XCTAttachment(image: image)
        screenshot.name = "Artist lazy shelf"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    private func verticalPageScroll(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView, scroll.contentSize.height > scroll.bounds.height + 100 { return scroll }
        return view.subviews.lazy.compactMap { self.verticalPageScroll(in: $0) }.first
    }

    func testSongThumbnailAvoidsNestedHostingWhileAlbumKeepsNativeZoomSurface() async throws {
        let scene = try await applicationWindowScene()
        let window = UIWindow(windowScene: scene)
        let appeared = expectation(description: "Song row and album card appeared")
        let song = LibrarySongItem(id: "song", title: "Song", artist: "Artist", album: "Album",
            albumArtist: "Artist", trackNumber: 1, artwork: .missing)
        let album = LibraryShelfItem(id: "album", title: "Album", artwork: .missing, route: .album("album"))
        let page = VStack(alignment: .leading, spacing: 20) {
            SongRow(song: song).frame(width: 320)
            AlbumCard(item: album).frame(width: 180)
        }
        .environment(\.nativeArtworkSurfaceEnabled, true)
        .onAppear { appeared.fulfill() }
        let host = UIHostingController(rootView: page)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        await fulfillment(of: [appeared], timeout: 3)
        host.view.layoutIfNeeded()

        func surfaces(in view: UIView) -> [LibraryArtworkSurfaceView] {
            (view as? LibraryArtworkSurfaceView).map { [$0] } ?? view.subviews.flatMap { surfaces(in: $0) }
        }
        let covers = surfaces(in: host.view)
        XCTAssertEqual(covers.count, 1, "Only the album cover needs a UIKit zoom source")
        let cover = try XCTUnwrap(covers.first)
        XCTAssertEqual(cover.bounds.width, 180, accuracy: 1)
        XCTAssertEqual(cover.bounds.height, 180, accuracy: 1)
    }

    func testTabsKeepUnselectedContentUnloadedAndRetainNavigationWhenReturning() async throws {
        let account = NeteaseAccount(readSession: { nil }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in throw NeteaseAccountError.authenticationRequired },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in throw URLError(.badURL) }, clearAvatarCache: {})
        let library = LibraryDetailNavigation()
        let home = LibraryDetailNavigation()
        let content = LibraryAppTabs(selection: .constant(.library), navigation: library,
            library: Text("Library"), destination: { _ in AnyView(Text("Detail")) },
            homeNavigation: home, homeContent: AnyView(Text("Home")))
            .environment(account)
        let scene = try await applicationWindowScene()
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: content)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))

        func findTabs(_ controller: UIViewController) -> UITabBarController? {
            if let tabs = controller as? UITabBarController { return tabs }
            return controller.children.lazy.compactMap(findTabs).first
        }
        let tabs = try XCTUnwrap(findTabs(host))
        let original = try XCTUnwrap(library.navigationController)
        XCTAssertFalse(home.navigationController?.topViewController?.isViewLoaded ?? false,
                       "Unselected home must not load its initial SwiftUI view tree")
        library.open(.category(.songs), animated: false)
        let detail = try XCTUnwrap(original.topViewController)
        tabs.selectedTab = tabs.tabs.first { $0.identifier == AppTab.home.rawValue }
        tabs.view.layoutIfNeeded()
        XCTAssertNotNil(home.navigationController)
        tabs.selectedTab = tabs.tabs.first { $0.identifier == AppTab.library.rawValue }
        XCTAssertTrue(tabs.selectedViewController === original)
        XCTAssertTrue(original.topViewController === detail)
    }

    func testRemovedTabsStayOutAndStoredOrderReordersTheBar() async throws {
        XCTAssertEqual(AppTabOrder.resolve("radio,search,home,home,missing"),
                       [.home, .library, .favorites, .playlists, .albums, .artists, .songs])
        XCTAssertEqual(AppTabOrder.displayed(order: "library"), [.library, .home, .search])
        XCTAssertEqual(AppTabOrder.displayed(order: "home,library", playlists: ["demo"]), [.home, .library, .search])
        XCTAssertEqual(AppTabOrder.displayed(order: "playlist:demo,home",
                                            hidden: "library,favorites,playlists,albums,artists,songs",
                                            playlists: ["demo"]),
                       [.playlist("demo"), .home, .search])
        XCTAssertFalse(AppTabOrder.resolve("playlist:gone", playlists: ["demo"]).contains(.playlist("gone")))
        XCTAssertEqual(AppTabOrder.displayed(order: "home,favorites,library", hidden: "playlists,albums,artists,songs"),
                       [.home, .favorites, .library, .search])
        XCTAssertEqual(AppTabOrder.visible(order: "home,library,favorites,playlists,albums,artists,songs", hidden: "").count, 4)
        let suite = "AppTabTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("home,library", forKey: AppTabOrder.storageKey)
        let account = NeteaseAccount(readSession: { nil }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in throw NeteaseAccountError.authenticationRequired },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in throw URLError(.badURL) }, clearAvatarCache: {})
        let content = LibraryAppTabs(selection: .constant(.library), navigation: LibraryDetailNavigation(),
            library: Text("Library"), destination: { _ in AnyView(Text("Detail")) },
            homeContent: AnyView(Text("Home")), searchContent: AnyView(Text("Search")))
            .environment(account).defaultAppStorage(defaults)
        let scene = try await applicationWindowScene()
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: content)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(100))
        func findTabs(_ controller: UIViewController) -> UITabBarController? {
            if let tabs = controller as? UITabBarController { return tabs }
            return controller.children.lazy.compactMap(findTabs).first
        }
        let tabs = try XCTUnwrap(findTabs(window.rootViewController!))
        XCTAssertEqual(tabs.tabs.map(\.title), ["主页", "资料库", "搜索"])
        defaults.set("library,home", forKey: AppTabOrder.storageKey)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(tabs.tabs.map(\.title), ["资料库", "主页", "搜索"])
        defaults.set("playlists,albums,artists,songs", forKey: AppTabOrder.hiddenKey)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(tabs.tabs.map(\.title), ["资料库", "主页", "喜爱歌曲", "搜索"])
        XCTAssertEqual(tabs.selectedTab?.identifier, AppTab.library.rawValue)
        window.rootViewController = UIHostingController(rootView: LibraryAppTabs(
            selection: .constant(.library), tabOrder: [.playlist("demo"), .home, .search], storesOrder: false,
            navigation: LibraryDetailNavigation(), library: Text("Library"), destination: { _ in AnyView(Text("Detail")) },
            playlistTabs: [AppTabPlaylist(id: "demo", title: "夜游")]).environment(account).defaultAppStorage(defaults))
        window.makeKeyAndVisible()
        try await Task.sleep(for: .milliseconds(100))
        let playlistTabs = try XCTUnwrap(findTabs(window.rootViewController!))
        XCTAssertEqual(playlistTabs.tabs.map(\.title), ["夜游", "主页", "搜索"])
    }

    func testTabEditorUsesAndRetainsTheFallbackAfterItsOnlyPlaylistDisappears() {
        let order = AppTabOrder.raw([.playlist("removed")] + AppTab.reorderable)
        let hidden = AppTabOrder.raw(AppTab.reorderable)
        XCTAssertEqual(AppTabOrder.displayed(order: order, hidden: hidden, playlists: ["removed"]),
                       [.playlist("removed"), .search])
        XCTAssertEqual(AppTabOrder.visible(order: order, hidden: hidden), [.library])

        let hiddenInEditor = AppTabOrder.effectiveHidden(order: order, hidden: hidden)
        XCTAssertFalse(hiddenInEditor.contains(.library))
        XCTAssertTrue(hiddenInEditor.contains(.songs))
        let updatedHidden = AppTabOrder.raw(hiddenInEditor.subtracting([.songs]))
        XCTAssertEqual(AppTabOrder.displayed(order: order, hidden: updatedHidden), [.library, .songs, .search])
    }
}
