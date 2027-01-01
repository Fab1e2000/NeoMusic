import FrontAMCore
import FrontAMNavigation
import FrontAMPages
import FrontAMPlayer
import SwiftUI

extension EnvironmentValues {
    @Entry var searchMusicIntegration: SearchMusicIntegration? = nil
    @Entry var artistMusicIntegration: ArtistMusicIntegration? = nil
    @Entry var homeMusicIntegration: HomeMusicIntegration? = nil
}

struct AppShell<Library: View>: View {
    @ViewBuilder var library: Library
    let detailDestination: (LibraryRoute) -> AnyView
    let nowPlaying: NowPlayingModel?
    let playlistLibrary: PlaylistLibrary
    let toasts: LibraryToastCenter
    let referencePlayer: PlayerState
    let referenceLibrary: ReferenceLibrary
    let makePlayerActions: (@escaping (LibraryRoute, LibraryNavigationPreview?) -> Void, (() -> Void)?) -> PlayerActions
    var isInitialContentReady = true
    var libraryRuntime: LocalLibraryRuntime? = nil
    var searchContent: AnyView? = nil
    var searchDestination: ((LibraryRoute) -> AnyView)? = nil
    @State var selection = AppTab.library
    @State var libraryPath: [LibraryRoute] = []
    @State var isPlayerPresented = false
    var playlistEditorSongs: @MainActor () -> [LibrarySongItem] = { [] }
    var artistsSplit: (@MainActor (LibraryDetailNavigation) -> (primary: AnyView, secondary: AnyView))? = nil
    @State private var showsAccount = false
    @State private var showsAudioQualitySettings = false
    @State private var showsSidebarNewPlaylist = false
    @State private var renamingSidebarFolder: PlaylistFolder?
    @State private var deletingSidebarFolder: PlaylistFolder?
    @State private var playerPresentationColorScheme: ColorScheme = .dark
    @State private var isSidebarVisible = false
    @State private var tabNavigations = AppTabNavigationRegistry(initialTabs: [])
    @State private var emptyHome = HomeContentModel()
    @State private var emptyHeroDeck = HomeHeroDeckModel()
    @State private var playerActionsCache = PlayerActionsCache()
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.collectionMenuActions) private var collectionMenuActions
    @Environment(\.homeMusicIntegration) private var home
    @Environment(\.artistMusicIntegration) private var artists
    @Environment(\.searchMusicIntegration) private var search
    @Environment(NeteaseAccount.self) private var account
    @AppStorage(AppDefaultsKey.immersiveModeEnabled) private var immersiveModeEnabled = false
    @AppStorage(AppDefaultsKey.lyricsControlsAutoHideEnabled) private var lyricsControlsAutoHideEnabled = LyricsControlsAutoHideSettings.defaultEnabled
    @AppStorage(AppDefaultsKey.lyricsControlsAutoHideDuration) private var lyricsControlsAutoHideDuration = LyricsControlsAutoHideSettings.defaultDuration
    private var detailNavigation: LibraryDetailNavigation { tabNavigations.navigation(for: .library) }
    private var playlistFolderTabItems: [AppTabFolder] {
        playlistLibrary.folders.compactMap { folder in
            guard !folder.id.isEmpty, !folder.id.contains(",") else { return nil }
            return AppTabFolder(id: folder.id, title: folder.name, parentID: folder.parentID, addedOrder: folder.addedOrder)
        }
    }
    private var playlistTabItems: [AppTabPlaylist] {
        let validFolders = Set(playlistFolderTabItems.map(\.id))
        return playlistLibrary.playlists.compactMap { item in
            guard !item.isSystem, !item.isDownloadedSnapshot, !item.id.isEmpty, !item.id.contains(",") else { return nil }
            let folderID = playlistLibrary.placement[item.id].flatMap { validFolders.contains($0) ? $0 : nil }
            return AppTabPlaylist(id: item.id, title: item.title, folderID: folderID,
                                  artwork: playlistLibrary.displayArtwork(of: item))
        }
    }
    private var favoritesTabArtwork: Artwork {
        playlistLibrary.playlist("favorites")?.artwork ?? .favorites
    }
    private var artworkSessions: Set<UUID> {
        Set([account.music?.sessionRevision, account.home?.sessionRevision,
             account.artists?.sessionRevision, account.search?.sessionID].compactMap { $0 })
    }
    private var activePageColorScheme: ColorScheme? {
        tabNavigations.activeColorScheme(for: selection)
    }

    private var presentationColorScheme: ColorScheme? {
        isPlayerPresented ? playerPresentationColorScheme : activePageColorScheme
    }

    private var resolvedSheetColorScheme: ColorScheme {
        Self.resolvedPresentationColorScheme(
            isPlayerPresented: isPlayerPresented,
            playerColorScheme: playerPresentationColorScheme,
            activePageColorScheme: activePageColorScheme,
            systemColorScheme: systemColorScheme
        )
    }

    private var resolvedPageSheetColorScheme: ColorScheme {
        activePageColorScheme ?? systemColorScheme
    }

    static func resolvedPresentationColorScheme(
        isPlayerPresented: Bool,
        playerColorScheme: ColorScheme,
        activePageColorScheme: ColorScheme?,
        systemColorScheme: ColorScheme
    ) -> ColorScheme {
        (isPlayerPresented ? playerColorScheme : activePageColorScheme) ?? systemColorScheme
    }

    var body: some View {
        FrontAMShell(isPlayerPresented: $isPlayerPresented, currentRoute: { currentNavigation.topRoute },
                     openInCurrentTab: openInCurrentTab) { openFromPlayer, popupClosed in
            let tabBarScheme = tabNavigations.tabBarColorScheme(for: selection)
            LibraryAppTabs(selection: $selection,
                library: library.libraryToasts(toasts),
                destination: { route in
                    AnyView(LibraryStartupContent(runtime: libraryRuntime) {
                        (artists?.destination(route) ?? detailDestination(route)).libraryToasts(toasts)
                    })
                },
                initialPath: libraryPath, colorScheme: tabBarScheme,
                homeContent: AnyView(
                    NeoMusicHomeFeedView(model: home?.model ?? emptyHome,
                                         heroModel: home?.heroDeckModel ?? emptyHeroDeck)
                        .libraryToasts(toasts)
                ),
                homeDestination: { AnyView((artists?.destination($0) ?? home?.destination(for: $0) ?? detailDestination($0)).libraryToasts(toasts)) },
                searchContent: effectiveSearchContent, searchDestination: searchDestination ?? searchDetail,
                sectionNavigation: tabNavigations.navigation(for:),
                playlistTabs: playlistTabItems,
                playlistFolders: playlistFolderTabItems,
                favoritesArtwork: favoritesTabArtwork,
                onCreatePlaylist: {
                    DispatchQueue.main.async { showsSidebarNewPlaylist = true }
                },
                sidebarContextMenu: sidebarContextMenu(for:),
                artistsSplit: artistsSplit.map { factory in
                    { bridge in
                        let pair = factory(bridge)
                        return (
                            primary: AnyView(LibraryStartupContent(runtime: libraryRuntime) {
                                pair.primary.libraryToasts(toasts)
                            }),
                            secondary: AnyView(LibraryStartupContent(runtime: libraryRuntime) {
                                pair.secondary.libraryToasts(toasts)
                            })
                        )
                    }
                },
                onSidebarVisibilityChange: { isSidebarVisible = $0 })
            .environment(\.frontAMSidebarVisible, isSidebarVisible)
            .environment(\.openAccountPage, OpenAccountPageAction { showsAccount = true })
            .onChange(of: playlistTabItems.map(\.id)) { _, ids in
                let kept = Set(ids)
                tabNavigations.prunePlaylists(keeping: kept, keepingFolders: Set(playlistFolderTabItems.map(\.id)))
                if case .playlist(let id) = selection, !kept.contains(id) {
                    selection = .playlists
                }
            }
            .onChange(of: playlistFolderTabItems.map(\.id)) { _, folderIDs in
                let keptFolders = Set(folderIDs)
                tabNavigations.prunePlaylists(keeping: Set(playlistTabItems.map(\.id)), keepingFolders: keptFolders)
                if case .playlistFolder(let id) = selection, !keptFolders.contains(id) {
                    selection = .playlists
                }
            }
            .ignoresSafeArea()
            .sheet(isPresented: $showsAccount) {
                AccountPage(account: account)
                    .preferredColorScheme(resolvedSheetColorScheme)
                    .presentationSizing(.page)
            }
            .sheet(isPresented: loginPresentation) {
                AccountPage(account: account, initialRoute: .login, onLoginCompleted: finishSuccessfulLogin)
                    .preferredColorScheme(resolvedSheetColorScheme)
                    .presentationSizing(.page)
            }
            .sheet(isPresented: $showsAudioQualitySettings) {
                if let music = account.music {
                    NavigationStack {
                        MusicQualitySettingsPage(music: music, downloads: account.downloads)
                            .toolbar {
                                ToolbarItem(placement: .topBarTrailing) {
                                    Button("关闭", systemImage: "xmark", role: .close) {
                                        showsAudioQualitySettings = false
                                    }
                                }
                            }
                    }
                    .modifier(MusicQualityFeedback())
                    .environment(\.songRowPlayback, nowPlaying)
                    .environment(\.libraryToastCenter, toasts)
                    .preferredColorScheme(resolvedSheetColorScheme)
                }
            }
            .onChange(of: artworkSessions) { previous, current in
                LocalArtworkImages.removeResolvedArtwork(sessions: previous.subtracting(current))
            }
            .onChange(of: selection) { _, current in
                AppLogger.navigation.notice("nav.tab tab=\(current.diagnosticLabel, privacy: .public)")
                home?.cancelPendingNavigationActions()
            }
            .onChange(of: isPlayerPresented) { _, presented in
                AppLogger.navigation.notice("nav.player presented=\(presented)")
            }
            .onChange(of: home != nil, initial: true) { _, _ in
                home?.openNowPlaying = { isPlayerPresented = true }
            }
            .libraryToastFeedback(toasts)
            .playlistDeletionConfirmation(playlistLibrary)
            .addToPlaylistSheet(playlistLibrary, toasts: toasts, colorScheme: resolvedPageSheetColorScheme)
            .moveToFolderSheet(playlistLibrary, colorScheme: resolvedSheetColorScheme)
            .playlistEditSheet(playlistLibrary, songs: playlistEditorSongs, colorScheme: resolvedSheetColorScheme)
            .playlistCoverCustomization(playlistLibrary, colorScheme: presentationColorScheme)
            .modifier(SidebarPlaylistDialogs(
                playlistLibrary: playlistLibrary,
                selection: $selection,
                showsNewPlaylist: $showsSidebarNewPlaylist,
                renamingFolder: $renamingSidebarFolder,
                deletingFolder: $deletingSidebarFolder,
                colorScheme: resolvedPageSheetColorScheme
            ))
            .downloadRemovalConfirmation(colorScheme: presentationColorScheme)
            .modifier(ClearQueueConfirmation(player: nowPlaying, colorScheme: presentationColorScheme))
            .modifier(PlayerPopup(isPresented: $isPlayerPresented, isSuppressed: !isInitialContentReady,
                                  onClose: popupClosed,
                                  barColorScheme: tabBarScheme,
                                  toasts: toasts, openToastRoute: { openFromPlayer($0, nil) },
                                  onPresentationColorSchemeChange: { playerPresentationColorScheme = $0 }))
            .environment(referencePlayer)
            .environment(referenceLibrary)
            .environment(playlistLibrary)
            .environment(\.libraryToastCenter, toasts)
            .environment(\.immersiveCollectionDetailEnabled, immersiveModeEnabled)
            .environment(
                \.lyricsControlsAutoHidePolicy,
                LyricsControlsAutoHidePolicy(
                    isEnabled: lyricsControlsAutoHideEnabled,
                    duration: LyricsControlsAutoHideSettings.clampedDuration(lyricsControlsAutoHideDuration)
                )
            )
            .onChange(of: immersiveModeEnabled) { _, _ in
                nowPlaying?.updateNowPlaying()
            }
            .environment(\.playlistSignInPage, { AnyView(AccountPage(account: account, initialRoute: .login).presentationSizing(.page)) })
            .environment(playerActionsCache.resolve(
                hasAudioQuality: account.music != nil,
                openFromPlayer: openFromPlayer,
                openAudioQuality: { showsAudioQualitySettings = true },
                make: makePlayerActions
            ))
            .onChange(of: playlistLibrary.pendingAddition != nil) { _, pending in
                if pending { isPlayerPresented = false }
            }
            .onChange(of: nowPlaying?.errorMessage != nil, initial: true) { _, showsPlaybackError in
                if showsPlaybackError { LibraryHaptics.error() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .neoMusicSelectTab)) { note in
                if let tab = note.object as? AppTab {
                    isPlayerPresented = false
                    selection = tab
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .neoMusicFocusSearch)) { _ in
                isPlayerPresented = false
                if let search {
                    if search.model.submitted { search.model.resumeEditing() }
                    search.model.isSearching = true
                }
                let searchNav = tabNavigations.navigation(for: .search)
                if let nav = searchNav.navigationController {
                    if nav.viewControllers.count > 1 {
                        nav.popToRootViewController(animated: false)
                    }
                    (nav.viewControllers.first as? LibraryDetailHostingController)?.chrome.focusSearch()
                }
                selection = .search
            }
            .onReceive(NotificationCenter.default.publisher(for: .neoMusicToggleNowPlaying)) { _ in
                guard nowPlaying?.hasCurrent == true else { return }
                isPlayerPresented.toggle()
            }
            .nativeAlert("无法播放", message: nowPlaying?.errorMessage, isPresented: Binding(
                get: { nowPlaying?.errorMessage != nil },
                set: { if !$0 { nowPlaying?.errorMessage = nil } }
            ), colorScheme: presentationColorScheme, actions: [
                NativeAlertAction("重试", style: .default) {
                    nowPlaying?.retryCurrentPlayback()
                },
                NativeAlertAction("好", style: .cancel),
            ])
        }
    }

    private var loginPresentation: Binding<Bool> {
        Binding(get: {
            home?.showsLogin == true || artists?.showsLogin == true || search?.showsLogin == true
        }, set: { presented in
            guard !presented else { return }
            if home?.showsLogin == true { home?.loginDismissed() }
            artists?.showsLogin = false
            search?.showsLogin = false
        })
    }

    private func finishSuccessfulLogin() {
        if home?.showsLogin == true { home?.loginSucceeded() }
        artists?.showsLogin = false
        search?.showsLogin = false
    }

    private var effectiveSearchContent: AnyView? {
        if let searchContent { return searchContent }
        guard let search else { return nil }
        return AnyView(SearchPageView(model: search.model).environment(\.songMenuActions, search.songActions).libraryToasts(toasts))
    }
    private func searchDetail(_ route: LibraryRoute) -> AnyView {
        if case .searchCategory(let category) = route, let search {
            return AnyView(
                SearchCategoryPage(model: search.model, category: category)
                    .environment(\.songMenuActions, search.songActions)
                    .libraryToasts(toasts)
            )
        }
        if case .playlistFolder(let key) = route, key.hasPrefix("search-category:"), let search {
            return AnyView(
                SearchCategoryPage(model: search.model, category: String(key.dropFirst("search-category:".count)))
                    .environment(\.songMenuActions, search.songActions)
                    .libraryToasts(toasts)
            )
        }
        return AnyView((artists?.destination(route) ?? home?.destination(for: route) ?? detailDestination(route)).libraryToasts(toasts))
    }
    private var currentNavigation: LibraryDetailNavigation {
        if selection == .search, effectiveSearchContent == nil { return detailNavigation }
        return tabNavigations.navigation(for: selection)
    }
    private func sidebarContextMenu(for tab: AppTab) -> UIMenu? {
        switch tab {
        case .favorites:
            guard let item = playlistLibrary.playlist("favorites") else { return nil }
            let sections = collectionMenuActions.sections(for: item.shelfItem, route: .playlist("favorites"))
            return sections.isEmpty ? nil : sections.nativeMenu(firstSectionIsRow: true)
        case .playlist(let id):
            guard let item = playlistLibrary.playlist(id) else { return nil }
            let sections = collectionMenuActions.sections(for: item.shelfItem, route: .playlist(id))
            return sections.isEmpty ? nil : sections.nativeMenu(firstSectionIsRow: true)
        case .playlistFolder(let id):
            guard let folder = playlistLibrary.folder(id) else { return nil }
            let sections: LibraryMenuSections = [
                [
                    LibraryMenuItem(title: "重新命名", systemImage: "pencil") {
                        renamingSidebarFolder = folder
                    }
                ],
                [
                    LibraryMenuItem(title: "删除文件夹", systemImage: "trash", isDestructive: true) {
                        deletingSidebarFolder = folder
                    }
                ]
            ]
            return sections.nativeMenu(firstSectionIsRow: false)
        default:
            return nil
        }
    }

    private func openInCurrentTab(_ route: LibraryRoute, preview: LibraryNavigationPreview?) {
        if selection == .search, effectiveSearchContent == nil {
            selection = .library
            detailNavigation.open(route, preview: preview)
            return
        }
        tabNavigations.navigation(for: selection).open(route, preview: preview)
    }
}

struct LibraryStartupContent<Content: View>: View {
    let runtime: LocalLibraryRuntime?
    @ViewBuilder let content: () -> Content

    var body: some View {
        if runtime?.isInitialPresentationReady != false { content() }
    }
}

private struct SidebarPlaylistDialogs: ViewModifier {
    let playlistLibrary: PlaylistLibrary
    @Binding var selection: AppTab
    @Binding var showsNewPlaylist: Bool
    @Binding var renamingFolder: PlaylistFolder?
    @Binding var deletingFolder: PlaylistFolder?
    let colorScheme: ColorScheme?

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $showsNewPlaylist) {
                NewPlaylistView(library: playlistLibrary) { createdID, _ in
                    selection = .playlist(createdID)
                }
                .preferredColorScheme(colorScheme)
            }
            .nativeTextInputAlert(
                "重新命名",
                isPresented: Binding(
                    get: { renamingFolder != nil },
                    set: { if !$0 { renamingFolder = nil } }
                ),
                colorScheme: colorScheme,
                text: renamingFolder?.name ?? "",
                placeholder: "文件夹名称",
                cancelTitle: "取消",
                submitTitle: "存储"
            ) { name in
                if let folder = renamingFolder {
                    playlistLibrary.renameFolder(folder.id, to: name)
                }
            }
            .nativeAlert(
                "删除文件夹",
                message: "确定要删除“\(deletingFolder?.name ?? "")”吗？这会删除其中的本地播放列表，云端歌单将移回最外层。",
                isPresented: Binding(
                    get: { deletingFolder != nil },
                    set: { if !$0 { deletingFolder = nil } }
                ),
                colorScheme: colorScheme,
                actions: [
                    NativeAlertAction("删除文件夹和播放列表", style: .destructive) {
                        if let folder = deletingFolder {
                            if selection == .playlistFolder(folder.id) { selection = .playlists }
                            playlistLibrary.deleteFolder(folder.id)
                        }
                    },
                    NativeAlertAction("取消", style: .cancel),
                ]
            )
    }
}

private struct ClearQueueConfirmation: ViewModifier {
    let player: NowPlayingModel?
    let colorScheme: ColorScheme?

    func body(content: Content) -> some View {
        let pendingID = player?.pendingPlay?.id
        return content.nativeAlert(message: "播放此项目将清除队列。", isPresented: Binding(
            get: { player?.pendingPlay != nil },
            set: { if !$0, player?.pendingPlay?.id == pendingID { player?.pendingPlay = nil } }
        ), colorScheme: colorScheme, actions: [
            NativeAlertAction("清除队列", style: .destructive) {
                guard player?.pendingPlay?.id == pendingID else { return }
                player?.confirmPendingPlay()
            },
            NativeAlertAction("取消", style: .cancel),
        ])
    }
}

@MainActor
private final class PlayerActionsCache {
    private var cached: PlayerActions?
    private var cachedHasAudioQuality: Bool?
    private var openFromPlayerHandler: (LibraryRoute, LibraryNavigationPreview?) -> Void = { _, _ in }
    private var openAudioQualityHandler: () -> Void = {}

    func resolve(
        hasAudioQuality: Bool,
        openFromPlayer: @escaping (LibraryRoute, LibraryNavigationPreview?) -> Void,
        openAudioQuality: @escaping () -> Void,
        make: (@escaping (LibraryRoute, LibraryNavigationPreview?) -> Void, (() -> Void)?) -> PlayerActions
    ) -> PlayerActions {
        openFromPlayerHandler = openFromPlayer
        openAudioQualityHandler = openAudioQuality
        if let cached, cachedHasAudioQuality == hasAudioQuality {
            return cached
        }
        let actions = make(
            { [weak self] route, preview in self?.openFromPlayerHandler(route, preview) },
            hasAudioQuality ? { [weak self] in self?.openAudioQualityHandler() } : nil
        )
        cached = actions
        cachedHasAudioQuality = hasAudioQuality
        return actions
    }
}
