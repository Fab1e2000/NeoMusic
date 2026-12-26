import FrontAMCore
import FrontAMNavigation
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
    var onSidebarVisibilityChange: ((Bool) -> Void)? = nil
    @Environment(NeteaseAccount.self) private var account
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.songPlaybackIndicatorsActive) private var songPlaybackIndicatorsActive
    @State private var fallbackNavigations = AppTabNavigationRegistry(initialTabs: [])
    @State private var emptyHome = HomeContentModel()

    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    var body: some View {
        let _ = (horizontalSizeClass, songPlaybackIndicatorsActive)
        let order = storesOrder
            ? AppTabOrder.displayed(order: storedOrder, hidden: hiddenTabs, playlists: playlistTabs.map(\.id))
            : tabOrder
        let playlistTitles = Dictionary(playlistTabs.lazy.filter { !$0.id.isEmpty && !$0.id.contains(",") }
            .map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        let sidebarGroups = sidebarTabGroups(excluding: Set(order))
        let allTabIDs = order + sidebarGroups.flatMap(\.children)
        FrontAMTabs(selection: $selection, colorScheme: colorScheme,
                    customizationIdentifier: "com.neomusic.tabs",
                    order: { order },
                    sidebarGroups: { sidebarGroups },
                    retainsHiddenTab: {
            if case .playlist(let id) = $0 { return playlistTitles[id] != nil }
            return true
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
                                .environment(\.locale, environment.locale)
                                .environment(\.dynamicTypeSize, environment.dynamicTypeSize)
                        )
                    } : nil,
                    onSidebarVisibilityChange: onSidebarVisibilityChange) { environment in
            fallbackNavigations.prunePlaylists(keeping: Set(playlistTitles.keys))
            return items(for: allTabIDs, playlistTitles: playlistTitles, environment: environment)
        }
    }

    private func sidebarTabGroups(excluding topLevel: Set<AppTab>) -> [FrontAMTabGroup<AppTab>] {
        var groups: [FrontAMTabGroup<AppTab>] = []
        let playlistChildren = playlistTabs
            .filter { !$0.id.isEmpty && !$0.id.contains(",") }
            .map { AppTab.playlist($0.id) }
            .filter { !topLevel.contains($0) }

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

        let playlistsGroupChildren = ([.playlists, .favorites] + playlistChildren)
            .filter { !topLevel.contains($0) }
        if !playlistsGroupChildren.isEmpty {
            groups.append(FrontAMTabGroup(
                identifier: "sidebar.playlists",
                title: "播放列表",
                image: UIImage(systemName: "music.note.list"),
                children: playlistsGroupChildren,
                sidebarOnly: true
            ))
        }
        return groups
    }

    func items(for order: [AppTab], playlistTitles: [String: String],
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
                } else if isPad && id == .playlists {
                    title = "所有播放列表"
                    icon = UIImage(systemName: "square.grid.2x2")
                    pageTitle = "播放列表"
                } else if isPad && id == .favorites {
                    icon = SidebarBadgeImages.favorites
                }
                let bridge = configureSection(id, environment: environment)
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

private enum SidebarBadgeImages {
    static let favorites: UIImage = {
        let size = CGSize(width: 22, height: 22)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { _ in
            let rect = CGRect(origin: .zero, size: size)
            let path = UIBezierPath(roundedRect: rect, cornerRadius: 5)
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
}
