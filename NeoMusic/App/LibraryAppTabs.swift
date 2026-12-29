import FrontAMCore
import FrontAMNavigation
import Observation
import SwiftUI
import UIKit

struct LibraryAppTabs<Library: View>: View {
    @Binding var selection: AppTab
    var tabOrder: [AppTab] = AppTab.defaultOrder
    var storesOrder = true
    @AppStorage(AppTabOrder.storageKey) private var storedOrder = AppTabOrder.defaultRaw
    @AppStorage(AppTabOrder.hiddenKey) private var hiddenTabs: String?
    var navigation: LibraryDetailNavigation? = nil
    let library: Library
    let destination: (LibraryRoute) -> AnyView
    var initialPath: [LibraryRoute] = []
    var colorScheme: ColorScheme?
    var homeNavigation: LibraryDetailNavigation? = nil
    var homeContent: AnyView? = nil
    var homeDestination: ((LibraryRoute) -> AnyView)? = nil
    var searchNavigation: LibraryDetailNavigation? = nil
    var searchContent: AnyView? = nil
    var searchDestination: ((LibraryRoute) -> AnyView)? = nil
    var sectionNavigation: ((AppTab) -> LibraryDetailNavigation)? = nil
    var playlistTabs: [AppTabPlaylist] = []
    var playlistFolders: [AppTabFolder] = []
    var favoritesArtwork: Artwork = .favorites
    var onCreatePlaylist: (@MainActor () -> Void)? = nil
    var sidebarContextMenu: ((AppTab) -> UIMenu?)? = nil
    var artistsSplit: (@MainActor (LibraryDetailNavigation) -> (primary: AnyView, secondary: AnyView))? = nil
    var onSidebarVisibilityChange: ((Bool) -> Void)? = nil
    @Environment(NeteaseAccount.self) private var account
    @Environment(\.artworkLoadAction) private var loadArtwork
    @Environment(\.displayScale) private var displayScale
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.songPlaybackIndicatorsActive) private var songPlaybackIndicatorsActive
    @State private var fallbackNavigations = AppTabNavigationRegistry(initialTabs: [])
    @State private var sidebarArtworks = SidebarPlaylistArtworkStore()
    @State private var emptyHome = HomeContentModel()

    private struct SidebarArtworkTaskKey: Equatable {
        let playlists: [AppTabPlaylist]
        let favoritesArtwork: Artwork
        let isOffline: Bool
    }

    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    var body: some View {
        let _ = (horizontalSizeClass, songPlaybackIndicatorsActive, isPad ? sidebarArtworks.revision : 0)
        let artworkTask = isPad ? SidebarArtworkTaskKey(
            playlists: playlistTabs, favoritesArtwork: favoritesArtwork, isOffline: account.music?.isOffline == true
        ) : nil
        let configuredOrder = storesOrder
            ? AppTabOrder.displayed(order: storedOrder, hidden: hiddenTabs, playlists: playlistTabs.map(\.id))
            : tabOrder
        let playlistTitles = Dictionary(playlistTabs.lazy.filter { !$0.id.isEmpty && !$0.id.contains(",") }
            .map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        let playlistArtworks = Dictionary(playlistTabs.lazy.filter { !$0.id.isEmpty && !$0.id.contains(",") }
            .map { ($0.id, $0.artwork) }, uniquingKeysWith: { first, _ in first })
        let folderTitles = Dictionary(playlistFolders.lazy.filter { !$0.id.isEmpty && !$0.id.contains(",") }
            .map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        let compactPlaylists = isPad && horizontalSizeClass == .compact && !configuredOrder.contains(.playlists)
        let sidebarGroups = sidebarTabGroups(excluding: Set(configuredOrder), compactPlaylists: compactPlaylists)
        let allTabIDs = configuredOrder + sidebarGroups.flatMap(\.children)
        // In a narrow iPad window UIKit presents the sidebar group as a bottom tab.
        let order = compactPlaylists ? configuredOrder + [.playlists] : configuredOrder
        FrontAMTabs(selection: $selection, colorScheme: colorScheme,
                    customizationIdentifier: "com.neomusic.tabs",
                    order: { order },
                    sidebarGroups: { sidebarGroups },
                    retainsHiddenTab: {
            switch $0 {
            case .playlist(let id): return playlistTitles[id] != nil
            case .playlistFolder(let id): return folderTitles[id] != nil
            default: return true
            }
        },
                    sidebarBottomView: isPad ? { environment in
                        AnyView(
                            SidebarAccountFooter()
                                .environment(environment[NeteaseAccount.self] ?? account)
                                .environment(environment[PlaylistLibrary.self])
                                .environment(\.openAccountPage, environment.openAccountPage)
                                .environment(\.songRowPlayback, environment.songRowPlayback)
                                .environment(\.libraryToastCenter, environment.libraryToastCenter)
                                .environment(\.libraryDownloads, environment.libraryDownloads)
                                .environment(\.artworkLoadAction, environment.artworkLoadAction)
                                .environment(\.playlistSignInPage, environment.playlistSignInPage)
                                .environment(\.colorScheme, colorScheme ?? environment.colorScheme)
                                .environment(\.locale, environment.locale)
                                .environment(\.dynamicTypeSize, environment.dynamicTypeSize)
                        )
                    } : nil,
                    sidebarContextMenu: isPad ? sidebarContextMenu : nil,
                    onSidebarVisibilityChange: onSidebarVisibilityChange) { environment in
            fallbackNavigations.prunePlaylists(keeping: Set(playlistTitles.keys),
                                               keepingFolders: Set(folderTitles.keys))
            return items(for: allTabIDs, playlistTitles: playlistTitles,
                         playlistArtworks: playlistArtworks, folderTitles: folderTitles, environment: environment)
        }
        .task(id: artworkTask) {
            guard let artworkTask else { return }
            await sidebarArtworks.loadMissing(for: artworkTask.playlists, loadArtwork: loadArtwork,
                                              displayScale: displayScale, isOffline: artworkTask.isOffline)
        }
    }

    private func sidebarTabGroups(excluding topLevel: Set<AppTab>, compactPlaylists: Bool) -> [FrontAMTabGroup<AppTab>] {
        var groups: [FrontAMTabGroup<AppTab>] = []

        let libraryChildren: [AppTab] = [.library, .artists, .albums, .songs, .downloaded]
            .filter { $0 == .library || !topLevel.contains($0) }
        if !libraryChildren.isEmpty {
            groups.append(FrontAMTabGroup(
                identifier: "sidebar.library",
                title: "资料库",
                image: UIImage(systemName: "music.note.square.stack.fill"),
                replacesTopTab: topLevel.contains(.library) ? .library : nil,
                children: libraryChildren,
                sidebarOnly: !topLevel.contains(.library)
            ))
        }

        let validFolders = playlistFolders.filter { !$0.id.isEmpty && !$0.id.contains(",") }
        let validFolderIDs = Set(validFolders.map(\.id))
        let foldersByParent = Dictionary(grouping: validFolders) { folder -> String? in
            guard let parent = folder.parentID, parent != folder.id, validFolderIDs.contains(parent) else { return nil }
            return parent
        }
        let playlistsByFolder = Dictionary(grouping: playlistTabs.filter { !$0.id.isEmpty && !$0.id.contains(",") }) { item -> String? in
            guard let folder = item.folderID, validFolderIDs.contains(folder) else { return nil }
            return folder
        }

        func buildFolderGroup(_ folder: AppTabFolder, ancestors: Set<String>) -> FrontAMTabGroup<AppTab>? {
            guard !ancestors.contains(folder.id) else { return nil }
            let destTab = AppTab.playlistFolder(folder.id)
            guard !topLevel.contains(destTab) else { return nil }
            let nextAncestors = ancestors.union([folder.id])
            let childFolders = (foldersByParent[folder.id] ?? [])
                .sorted { $0.addedOrder < $1.addedOrder }
                .compactMap { buildFolderGroup($0, ancestors: nextAncestors) }
                .map(FrontAMTabNode.group)
            let childPlaylists = (playlistsByFolder[folder.id] ?? [])
                .map { AppTab.playlist($0.id) }
                .filter { !topLevel.contains($0) }
                .map(FrontAMTabNode.tab)
            return FrontAMTabGroup(
                identifier: "sidebar.folder.\(folder.id)",
                title: folder.title,
                image: UIImage(systemName: "folder"),
                destinationTab: destTab,
                collapsedByDefault: true,
                nodes: childFolders + childPlaylists,
                sidebarOnly: true,
                allowsReordering: false
            )
        }

        let fixedNodes: [FrontAMTabNode<AppTab>] = [AppTab.playlists, .favorites]
            .filter { !topLevel.contains($0) }
            .map(FrontAMTabNode.tab)
        let rootFolderNodes: [FrontAMTabNode<AppTab>] = (foldersByParent[nil] ?? [])
            .sorted { $0.addedOrder < $1.addedOrder }
            .compactMap { buildFolderGroup($0, ancestors: []) }
            .map(FrontAMTabNode.group)
        let rootPlaylistNodes: [FrontAMTabNode<AppTab>] = (playlistsByFolder[nil] ?? [])
            .map { AppTab.playlist($0.id) }
            .filter { !topLevel.contains($0) }
            .map(FrontAMTabNode.tab)

        let playlistsGroupNodes = fixedNodes + rootFolderNodes + rootPlaylistNodes
        if !playlistsGroupNodes.isEmpty {
            let actions: [FrontAMTabSidebarAction] = onCreatePlaylist.map { handler in
                [FrontAMTabSidebarAction(
                    identifier: "sidebar.newPlaylist",
                    title: "新建播放列表",
                    image: UIImage(systemName: "plus"),
                    handler: handler
                )]
            } ?? []
            groups.append(FrontAMTabGroup(
                identifier: "sidebar.playlists",
                title: "播放列表",
                image: UIImage(systemName: "music.note.list"),
                replacesTopTab: compactPlaylists ? .playlists : nil,
                nodes: playlistsGroupNodes,
                sidebarOnly: !compactPlaylists,
                sidebarActions: actions
            ))
        }
        return groups
    }

    func items(for order: [AppTab], playlistTitles: [String: String],
               playlistArtworks: [String: Artwork] = [:],
               folderTitles: [String: String] = [:],
               environment: EnvironmentValues) -> [FrontAMTabItem<AppTab>] {
        order.compactMap { id in
            switch id {
            case .home:
                let bridge = homeNavigation ?? sectionNavigation?(.home) ?? fallbackNavigations.navigation(for: .home)
                bridge.configure(environment: environment, destination: homeDestination ?? destination)
                let root = homeContent ?? AnyView(HomeFeedView(model: emptyHome))
                return tab(id, image: UIImage(named: "HomeTabIcon"), navigation: bridge) {
                    bridge.makeNavigationController(root: root, rootTitle: id.title)
                }
            case .library:
                let navigation = self.navigation ?? sectionNavigation?(.library) ?? fallbackNavigations.navigation(for: .library)
                navigation.configure(environment: environment, destination: destination)
                let usesRecentlyAddedTitle = isPad && environment.horizontalSizeClass != .compact
                let libraryTitle = usesRecentlyAddedTitle ? "最近添加" : id.title
                let libraryIcon = usesRecentlyAddedTitle ? UIImage(systemName: "clock") : UIImage(systemName: id.systemImage)
                if let rootPage = navigation.navigationController?.viewControllers.first as? LibraryDetailHostingController,
                   rootPage.chrome.title != libraryTitle {
                    rootPage.chrome.title = libraryTitle
                    rootPage.chrome.apply()
                }
                return tab(id, title: libraryTitle, image: libraryIcon, navigation: navigation) {
                    navigation.makeNavigationController(root: AnyView(library), initialPath: initialPath, rootTitle: libraryTitle)
                }
            case .search:
                let searchNavigation = self.searchNavigation ?? sectionNavigation?(.search)
                searchNavigation?.configure(environment: environment, destination: searchDestination ?? destination)
                return FrontAMTabItem(id: id, identifier: id.rawValue, title: id.title,
                                      image: UIImage(systemName: id.systemImage), isSearch: true, makeController: {
                    if let searchNavigation, let searchContent {
                        return searchNavigation.makeNavigationController(root: searchContent, rootTitle: id.title)
                    }
                    return UIHostingController(rootView: EmptyView())
                }, updateNavigationAppearance: searchNavigation.map { navigation in
                    { style in
                        navigation.navigationController?.navigationBar.overrideUserInterfaceStyle =
                            navigation.navigationBarColorScheme.map { UIUserInterfaceStyle($0) } ?? style
                    }
                })
            default:
                guard let route = id.rootRoute else { return nil }
                var title: String?
                var icon: UIImage?
                var pageTitle: String?
                if case .playlist(let key) = id {
                    guard let playlistTitle = playlistTitles[key] else { return nil }
                    title = playlistTitle
                    if isPad {
                        let artwork = playlistArtworks[key] ?? .playlist
                        icon = sidebarArtworks.icon(for: key, artwork: artwork,
                                                    provider: loadArtwork.provider, displayScale: displayScale)
                    }
                } else if case .playlistFolder(let key) = id {
                    guard let folderTitle = folderTitles[key] else { return nil }
                    title = folderTitle
                    icon = UIImage(systemName: "folder")
                    pageTitle = folderTitle
                } else if isPad && id == .playlists {
                    title = "所有播放列表"
                    icon = UIImage(systemName: "square.grid.2x2")
                    pageTitle = "播放列表"
                } else if isPad && id == .favorites {
                    icon = sidebarArtworks.icon(for: "favorites", artwork: favoritesArtwork,
                                                provider: loadArtwork.provider, displayScale: displayScale)
                }
                let bridge = configureSection(id, environment: environment)
                if isPad && id == .artists, let artistsSplit {
                    return tab(id, title: nil, image: nil, navigation: bridge) { [destination] in
                        let pair = artistsSplit(bridge)
                        return bridge.makeSplitViewController(
                            primary: pair.primary,
                            primaryTitle: id.title,
                            secondary: pair.secondary,
                            compact: destination(route)
                        )
                    }
                }
                let rootTitle = pageTitle ?? ((title != nil || id == .favorites) ? "" : id.title)
                return tab(id, title: title, image: icon, navigation: bridge) { [destination] in
                    let nav = bridge.makeNavigationController(root: destination(route), rootTitle: rootTitle)
                    if id == .downloaded,
                       let rootPage = nav.viewControllers.first as? LibraryDetailHostingController {
                        rootPage.chrome.locksLargeTitleOnRoot = true
                        rootPage.chrome.apply()
                    }
                    return nav
                }
            }
        }
    }

    private func configureSection(_ id: AppTab, environment: EnvironmentValues) -> LibraryDetailNavigation {
        let bridge = sectionNavigation?(id) ?? fallbackNavigations.navigation(for: id)
        bridge.configure(environment: environment, destination: destination)
        return bridge
    }

    private func tab(_ id: AppTab, title: String? = nil, image: UIImage? = nil, navigation: LibraryDetailNavigation,
                     makeController: @escaping @MainActor () -> UIViewController) -> FrontAMTabItem<AppTab> {
        FrontAMTabItem(id: id, identifier: id.rawValue, title: title ?? id.title,
                       image: image ?? UIImage(systemName: id.systemImage), makeController: makeController,
                       updateNavigationAppearance: { style in
            navigation.navigationController?.navigationBar.overrideUserInterfaceStyle =
                navigation.navigationBarColorScheme.map { UIUserInterfaceStyle($0) } ?? style
        })
    }
}

@MainActor
@Observable
final class SidebarPlaylistArtworkStore {
    private(set) var revision = 0
    @ObservationIgnored private var badgesByURL: [URL: UIImage] = [:]
    @ObservationIgnored private var customBadgesByID: [String: (artwork: Artwork, badge: UIImage)] = [:]

    func icon(for id: String, artwork: Artwork,
              provider: any FrontAMArtworkProvider, displayScale: CGFloat) -> UIImage {
        switch artwork {
        case .favorites:
            return SidebarBadgeImages.favorites
        case .playlist, .missing, .folder:
            return SidebarBadgeImages.playlistPlaceholder
        case .image(let swiftUIImage):
            if let cached = customBadgesByID[id], cached.artwork == artwork {
                return cached.badge
            }
            let renderer = ImageRenderer(
                content: swiftUIImage
                    .resizable()
                    .scaledToFill()
                    .frame(width: SidebarBadgeImages.size.width, height: SidebarBadgeImages.size.height)
                    .clipped()
            )
            let scale = max(displayScale, 2)
            renderer.scale = scale
            if let rendered = renderer.uiImage {
                let badge = SidebarBadgeImages.coverBadge(from: rendered, scale: scale)
                customBadgesByID[id] = (artwork, badge)
                return badge
            }
            return SidebarBadgeImages.playlistPlaceholder
        case .file(let url):
            return cachedBadge(for: url, provider: provider, displayScale: displayScale) ?? SidebarBadgeImages.playlistPlaceholder
        case .deferred(let deferredID, _):
            if let url = provider.resolvedURL(for: deferredID),
               let badge = cachedBadge(for: url, provider: provider, displayScale: displayScale) {
                return badge
            }
            return SidebarBadgeImages.playlistPlaceholder
        }
    }

    private func cachedBadge(for url: URL, provider: any FrontAMArtworkProvider, displayScale: CGFloat) -> UIImage? {
        if let existing = badgesByURL[url] { return existing }
        let pixels = LocalArtworkImages.pixelSize(SidebarBadgeImages.size.width)
        guard let cached = provider.cached(url, pixels: pixels) else { return nil }
        let badge = SidebarBadgeImages.coverBadge(from: cached, scale: max(displayScale, 2))
        badgesByURL[url] = badge
        return badge
    }

    private enum PendingSource: Hashable {
        case file(URL)
        case deferred(String)
    }

    func loadMissing(for playlists: [AppTabPlaylist], loadArtwork: ArtworkLoadAction, displayScale: CGFloat,
                     isOffline: Bool, retryDelay: Duration = .seconds(3)) async {
        let provider = loadArtwork.provider
        let liveIDs = Set(playlists.map(\.id)).union(["favorites"])
        customBadgesByID = customBadgesByID.filter { liveIDs.contains($0.key) }

        var pending: [PendingSource] = []
        var seen = Set<PendingSource>()
        for item in playlists {
            let source: PendingSource
            switch item.artwork {
            case .file(let url):
                if badgesByURL[url] != nil { continue }
                source = .file(url)
            case .deferred(let id, _):
                if let url = provider.resolvedURL(for: id), badgesByURL[url] != nil { continue }
                source = .deferred(id)
            default:
                continue
            }
            if seen.insert(source).inserted {
                pending.append(source)
            }
        }
        guard !pending.isEmpty, !Task.isCancelled else { return }
        let failed = await load(pending, loadArtwork: loadArtwork, displayScale: displayScale)
        // Offline loads can still hit disk. Reconnection starts a fresh task.
        guard !isOffline, !failed.isEmpty, !Task.isCancelled else { return }
        do { try await Task.sleep(for: retryDelay) } catch { return }
        _ = await load(failed, loadArtwork: loadArtwork, displayScale: displayScale)
    }

    private func load(_ pending: [PendingSource], loadArtwork: ArtworkLoadAction,
                      displayScale: CGFloat) async -> [PendingSource] {
        var failed: [PendingSource] = []
        let scale = max(displayScale, 2)
        let pixels = LocalArtworkImages.pixelSize(SidebarBadgeImages.size.width)
        let requestDeferred = loadArtwork.handler
        let resolveDeferred = loadArtwork.resolve
        let maxConcurrency = 4
        await withTaskGroup(of: (PendingSource, URL?, UIImage?).self) { group in
            var nextIndex = 0
            for _ in 0..<min(maxConcurrency, pending.count) {
                let source = pending[nextIndex]
                nextIndex += 1
                _ = group.addTaskUnlessCancelled {
                    await Self.loadSingleBadge(source, pixels: pixels, scale: scale,
                                               requestDeferred: requestDeferred,
                                               resolveDeferred: resolveDeferred)
                }
            }
            while let (source, url, badge) = await group.next() {
                guard !Task.isCancelled else { return }
                if let url, let badge {
                    badgesByURL[url] = badge
                    revision &+= 1
                } else {
                    failed.append(source)
                }
                if nextIndex < pending.count {
                    let source = pending[nextIndex]
                    nextIndex += 1
                    _ = group.addTaskUnlessCancelled {
                        await Self.loadSingleBadge(source, pixels: pixels, scale: scale,
                                                   requestDeferred: requestDeferred,
                                                   resolveDeferred: resolveDeferred)
                    }
                }
            }
        }
        return failed
    }

    private static func loadSingleBadge(_ source: PendingSource,
                                        pixels: Int,
                                        scale: CGFloat,
                                        requestDeferred: (@MainActor (String) -> Void)?,
                                        resolveDeferred: (@MainActor (String) async -> URL?)?) async -> (PendingSource, URL?, UIImage?) {
        let resolvedURL: URL?
        switch source {
        case .file(let url):
            resolvedURL = url
        case .deferred(let id):
            if let existing = LocalArtworkImages.resolvedURL(for: id) {
                resolvedURL = existing
            } else {
                requestDeferred?(id)
                let fetched = await resolveDeferred?(id)
                if let fetched, !Task.isCancelled {
                    LocalArtworkImages.registerResolvedArtwork(id, url: fetched)
                }
                resolvedURL = fetched
            }
        }
        guard !Task.isCancelled, let url = resolvedURL else {
            return (source, nil, nil)
        }
        let raw = await LocalArtworkImages.loadThumbnail(url, pixels: pixels)
        guard !Task.isCancelled, let raw else {
            return (source, url, nil)
        }
        return (source, url, SidebarBadgeImages.coverBadge(from: raw, scale: scale))
    }
}

private enum SidebarBadgeImages {
    static let size = CGSize(width: 22, height: 22)
    static let cornerRadius: CGFloat = 5

    static let favorites: UIImage = {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { _ in
            let rect = CGRect(origin: .zero, size: size)
            let path = UIBezierPath(roundedRect: rect, cornerRadius: cornerRadius)
            UIColor(DesignTokens.Colors.favoritesBackground).setFill()
            path.fill()
            let config = UIImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
            if let star = UIImage(systemName: "star.fill", withConfiguration: config)?
                .withTintColor(UIColor(DesignTokens.Colors.favoritesRed), renderingMode: .alwaysOriginal) {
                let starSize = star.size
                let origin = CGPoint(x: (size.width - starSize.width) / 2,
                                     y: (size.height - starSize.height) / 2)
                star.draw(at: origin)
            }
        }.withRenderingMode(.alwaysOriginal)
    }()

    @MainActor static let playlistPlaceholder: UIImage = {
        @MainActor func makeVariant(scale: CGFloat, background: UIColor, symbolColor: UIColor, borderColor: UIColor) -> UIImage {
            let format = UIGraphicsImageRendererFormat()
            format.scale = scale
            format.opaque = false
            let renderer = UIGraphicsImageRenderer(size: size, format: format)
            return renderer.image { _ in
                let rect = CGRect(origin: .zero, size: size)
                let path = UIBezierPath(roundedRect: rect, cornerRadius: cornerRadius)
                background.setFill()
                path.fill()
                let config = UIImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
                if let symbol = UIImage(systemName: "music.note.list", withConfiguration: config)?
                    .withTintColor(symbolColor, renderingMode: .alwaysOriginal) {
                    let symSize = symbol.size
                    let origin = CGPoint(x: (size.width - symSize.width) / 2,
                                         y: (size.height - symSize.height) / 2)
                    symbol.draw(at: origin)
                }
                let border = UIBezierPath(roundedRect: rect.insetBy(dx: 0.25, dy: 0.25),
                                          cornerRadius: cornerRadius - 0.25)
                border.lineWidth = 0.5
                borderColor.setStroke()
                border.stroke()
            }.withRenderingMode(.alwaysOriginal)
        }

        let asset = UIImageAsset()
        for scale: CGFloat in [1, 2, 3] {
            let light = makeVariant(
                scale: scale,
                background: UIColor(white: 0.0, alpha: 0.07),
                symbolColor: UIColor(white: 0.0, alpha: 0.36),
                borderColor: UIColor(white: 0.0, alpha: 0.06)
            )
            let dark = makeVariant(
                scale: scale,
                background: UIColor(white: 1.0, alpha: 0.13),
                symbolColor: UIColor(white: 1.0, alpha: 0.48),
                borderColor: UIColor(white: 1.0, alpha: 0.08)
            )
            asset.register(light, with: UITraitCollection { traits in
                traits.userInterfaceStyle = .light
                traits.displayScale = scale
            })
            asset.register(dark, with: UITraitCollection { traits in
                traits.userInterfaceStyle = .dark
                traits.displayScale = scale
            })
        }
        return asset.image(with: UITraitCollection { traits in
            traits.userInterfaceStyle = .light
            traits.displayScale = 2
        }).withRenderingMode(.alwaysOriginal)
    }()

    static func coverBadge(from source: UIImage, scale: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = max(scale, 2)
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { _ in
            let rect = CGRect(origin: .zero, size: size)
            let clip = UIBezierPath(roundedRect: rect, cornerRadius: cornerRadius)
            clip.addClip()

            let srcSize = source.size
            if srcSize.width > 0, srcSize.height > 0 {
                let scale = max(rect.width / srcSize.width, rect.height / srcSize.height)
                let drawSize = CGSize(width: srcSize.width * scale, height: srcSize.height * scale)
                let drawRect = CGRect(
                    x: (rect.width - drawSize.width) / 2,
                    y: (rect.height - drawSize.height) / 2,
                    width: drawSize.width,
                    height: drawSize.height
                )
                source.draw(in: drawRect)
            }

            let border = UIBezierPath(roundedRect: rect.insetBy(dx: 0.25, dy: 0.25),
                                      cornerRadius: cornerRadius - 0.25)
            border.lineWidth = 0.5
            UIColor(white: 0.5, alpha: 0.22).setStroke()
            border.stroke()
        }.withRenderingMode(.alwaysOriginal)
    }
}
