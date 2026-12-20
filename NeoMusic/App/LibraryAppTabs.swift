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
    @State private var fallbackNavigations = AppTabNavigationRegistry(initialTabs: [])
    @State private var emptyHome = HomeContentModel()

    var body: some View {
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
        }) { environment in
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
        let hasSeparatePlaylistsGroup = !playlistChildren.isEmpty && !topLevel.contains(.playlists)

        let baseLibraryChildren: [AppTab] = hasSeparatePlaylistsGroup
            ? [.library, .favorites, .albums, .artists, .songs, .downloaded]
            : [.library, .favorites, .playlists, .albums, .artists, .songs, .downloaded]
        let libraryChildren = baseLibraryChildren.filter { $0 == .library || !topLevel.contains($0) }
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
        if hasSeparatePlaylistsGroup {
            groups.append(FrontAMTabGroup(
                identifier: "sidebar.playlists",
                title: "播放列表",
                image: UIImage(systemName: "music.note.list"),
                children: [.playlists] + playlistChildren,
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
                return tab(id, navigation: navigation) {
                    navigation.makeNavigationController(root: AnyView(library), initialPath: initialPath)
                }
            case .search:
                let searchNavigation = self.searchNavigation ?? sectionNavigation?(.search)
                searchNavigation?.configure(environment: environment, destination: searchDestination ?? destination)
                return FrontAMTabItem(id: id, identifier: id.rawValue, title: id.title, isSearch: true, makeController: {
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
                if case .playlist(let key) = id {
                    guard let playlistTitle = playlistTitles[key] else { return nil }
                    title = playlistTitle
                }
                let bridge = configureSection(id, environment: environment)
                let rootTitle = title != nil || id == .favorites ? "" : id.title
                return tab(id, title: title, navigation: bridge) { [destination] in
                    bridge.makeNavigationController(root: destination(route), rootTitle: rootTitle)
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
                       image: id == .home ? image : UIImage(systemName: id.systemImage), makeController: makeController,
                       updateNavigationAppearance: { style in
            navigation.navigationController?.navigationBar.overrideUserInterfaceStyle =
                navigation.navigationBarColorScheme.map { UIUserInterfaceStyle($0) } ?? style
        })
    }
}
