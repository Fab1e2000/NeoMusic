import FrontAMNavigation
import SwiftUI
import UIKit

typealias LibraryDetailNavigation = FrontAMNavigationStack<LibraryRoute, LibraryNavigationPreview>
typealias LibraryDetailHostingController = FrontAMNavigationPage<LibraryRoute>
typealias LibraryNavigationChrome = FrontAMNavigationChrome
typealias LibraryNavigationContainer<Root: View> = FrontAMNavigationContainer<LibraryRoute, LibraryNavigationPreview, Root>

extension FrontAMNavigationStack where Route == LibraryRoute, Preview == LibraryNavigationPreview {
    convenience init() {
        self.init(rootTitle: "资料库", previewRoute: \.route,
            initialChrome: { route in
                let initial = route.initialCategoryTitle
                return (initial?.title ?? "", initial?.mode == .large ? .always : .never, route.isArtist ? .dark : nil)
            },
            preparePage: { page, preview, environment in
                if page.route?.isArtist == true {
                    page.view.backgroundColor = .black
                } else if let preview, preview.route == page.route,
                          preview.matches(owner: environment[NeteaseAccount.self]?.profile.map { String($0.userID) }) {
                    if let backdrop = preview.albumBackdrop
                        ?? environment.artworkLoadAction.provider.cachedBackdrop(for: preview.artwork) {
                        page.chrome.setAlbumBackdrop(backdrop)
                    } else if case .playlist = preview.route,
                              RadarPlaylistArtworkStore.isRadarArtwork(preview),
                              let radar = RadarPlaylistTheme.match(title: preview.title, creator: preview.subtitle ?? "") {
                        page.chrome.setAlbumBackdrop(radar.detailBackdrop)
                    } else if case .downloadedPlaylist = preview.route,
                              RadarPlaylistArtworkStore.isRadarArtwork(preview),
                              let radar = RadarPlaylistTheme.match(title: preview.title, creator: preview.subtitle ?? "") {
                        page.chrome.setAlbumBackdrop(radar.detailBackdrop)
                    }
                }
            },
            decoratePage: { content, environment, navigation, page, preview in
                AnyView(LibraryNavigationPreviewScope(content: content, preview: preview, account: environment[NeteaseAccount.self])
                    .modifier(LibraryHostedPageEnvironment(
                        sourceEnvironment: environment,
                        destination: navigation.destination,
                        openAction: OpenLibraryRouteAction(
                            handler: { [weak navigation] in navigation?.open($0) },
                            previewHandler: { [weak navigation] in navigation?.open($0, preview: $1) },
                            sourceHandler: { [weak navigation] in navigation?.open($0, source: $1) },
                            sourceProviderHandler: { [weak navigation] in navigation?.open($0, sourceProvider: $1) },
                            previewSourceHandler: { [weak navigation] in navigation?.open($0, sourceProvider: $2, preview: $1) }
                        ),
                        closeAction: CloseLibraryDetailAction { [weak page] in
                            guard let page, let nav = page.navigationController, nav.topViewController === page else { return }
                            nav.popViewController(animated: true)
                        }
                    )))
            },
            zoomAlignment: { route in
                switch route {
                case .album, .playlist, .downloadedAlbum, .downloadedPlaylist, .libraryArtistAlbum:
                    return { $0.libraryArtworkAlignmentRect() }
                default: return nil
                }
            },
            onNavigationCreated: { navigation in
                #if DEBUG
                if NavigationDiagnostics.isEnabled { NavigationDiagnostics.recorder.attach(navigation) }
                #endif
            },
            onRouteEvent: { event, route in
                if event == "push" {
                    AppLogger.navigation.notice("nav.push page=\(route.diagnosticLabel, privacy: .public)")
                }
                #if DEBUG
                NavigationDiagnostics.event("UIKitLibrary.\(event)", page: route.diagnosticPage)
                #endif
            },
            onPageAppeared: { PerformanceDiagnostics.event("PageAppeared") })
    }
}

extension FrontAMNavigationChrome {
    convenience init(isRoot: Bool, route: LibraryRoute? = nil) {
        let initial = isRoot ? nil : route?.initialCategoryTitle
        self.init(isRoot: isRoot, title: initial?.title ?? (isRoot ? "资料库" : ""),
                  mode: isRoot ? .inline : initial?.mode == .large ? .always : .never)
    }

    func setAlbumBackdrop(_ backdrop: AlbumArtworkBackdrop?) {
        setBackdrop(color: backdrop?.uiColor, colorScheme: backdrop?.colorScheme)
    }

    func setSearchPage(_ model: SearchPageModel) {
        setSearchPage(model.navigationPresentation)
    }
}

extension View {
    func libraryHomeNavigation() -> some View { libraryHomeNavigation(title: "资料库") }

    func libraryRootAccountButton() -> some View {
        modifier(LibraryRootAccountToolbar())
    }
}

private struct LibraryRootAccountToolbar: ViewModifier {
    @Environment(\.libraryNavigationChrome) private var chrome

    func body(content: Content) -> some View {
        content.toolbar {
            if chrome?.isRoot == true {
                AccountToolbar()
            }
        }
    }
}

private struct LibraryNavigationPreviewScope: View {
    let content: AnyView
    let preview: LibraryNavigationPreview?
    let account: NeteaseAccount?
    var body: some View {
        content.environment(\.libraryNavigationPreview,
            preview?.matches(owner: account?.profile.map { String($0.userID) }) == true ? preview?.retainingResolvedArtwork : nil)
    }
}

extension LibraryNavigationPreview {
    @MainActor var retainingResolvedArtwork: Self {
        guard case .deferred = artwork, let backdropFile else { return self }
        var handoff = Self(route: route, ownerID: ownerID, title: title, subtitle: subtitle,
                           artwork: .file(backdropFile), albumBackdrop: albumBackdrop)
        handoff.requiresMatchingAccount = requiresMatchingAccount
        return handoff
    }
}

private struct LibraryHostedPageEnvironment: ViewModifier {
    let sourceEnvironment: EnvironmentValues
    let destination: ((LibraryRoute) -> AnyView)?
    let openAction: OpenLibraryRouteAction
    let closeAction: CloseLibraryDetailAction

    func body(content: Content) -> some View {
        content
            .environment(sourceEnvironment[NeteaseAccount.self])
            .environment(sourceEnvironment[PlaylistLibrary.self])
            .environment(\.collectionMenuActions, sourceEnvironment.collectionMenuActions)
            .environment(\.songMenuActions, sourceEnvironment.songMenuActions)
            .environment(\.songRowPlayback, sourceEnvironment.songRowPlayback)
            .environment(\.songPlaybackIndicatorsActive, sourceEnvironment.songPlaybackIndicatorsActive)
            .environment(\.libraryToastCenter, sourceEnvironment.libraryToastCenter)
            .environment(\.playlistSignInPage, sourceEnvironment.playlistSignInPage)
            .environment(\.musicPickerSource, sourceEnvironment.musicPickerSource)
            .environment(\.libraryDownloads, sourceEnvironment.libraryDownloads)
            .environment(\.artworkLoadAction, sourceEnvironment.artworkLoadAction)
            .environment(\.openAccountPage, sourceEnvironment.openAccountPage)
            .environment(\.frontAMPageToolbarAccessory, .init { AccountButton() })
            .environment(\.frontAMSidebarVisible, sourceEnvironment.frontAMSidebarVisible)
            .environment(\.frontAMLinkedPlaylistProvider, "网易云")
            .environment(\.frontAMPlaylistEditorInitialText, sourceEnvironment.frontAMPlaylistEditorInitialText)
            .environment(\.frontAMViewEvent, .init { event, page in
                #if DEBUG
                NavigationDiagnostics.event(event, page: page)
                #endif
            })
            .environment(\.colorScheme, sourceEnvironment.colorScheme)
            .environment(\.locale, sourceEnvironment.locale)
            .environment(\.dynamicTypeSize, sourceEnvironment.dynamicTypeSize)
            .environment(\.libraryRouteDestination, LibraryRouteDestination(makePage: destination))
            .environment(\.nativeArtworkSurfaceEnabled, true)
            .environment(\.openLibraryRoute, openAction)
            .environment(\.closeLibraryDetail, closeAction)
    }
}

extension LibraryRoute {
    var diagnosticLabel: String {
        switch self {
        case .category(let category): "category.\(category)"
        case .downloadedCategory(let category): "downloaded.\(category)"
        case .downloadedAlbum(let id):
            CatalogRouteIdentity.parseAlbumID(id).map { "downloaded.album album_id=\($0)" } ?? "downloaded.album"
        case .downloadedPlaylist(let id):
            PlaylistRouteIdentity(id).onlinePlaylistNumber.map { "downloaded.playlist playlist_id=\($0)" } ?? "downloaded.playlist"
        case .downloadedArtist: "downloaded.artist"
        case .album(let id):
            CatalogRouteIdentity.parseAlbumID(id).map { "album album_id=\($0)" } ?? "album"
        case .artist(let id):
            CatalogRouteIdentity.parseArtistID(id).map { "artist artist_id=\($0)" } ?? "artist"
        case .libraryArtist: "libraryArtist"
        case .libraryArtistAlbum: "libraryArtist.album"
        case .artistSection(let id, let section):
            CatalogRouteIdentity.parseArtistID(id).map { "artist.\(section.rawValue) artist_id=\($0)" } ?? "artist.\(section.rawValue)"
        case .playlist(let id):
            switch PlaylistRouteIdentity(id) {
            case .favorites: "playlist.favorites"
            case .account(_, let playlistID): "playlist playlist_id=\(playlistID)"
            case .homePlaylist(let playlistID): "playlist.home playlist_id=\(playlistID)"
            case .daily: "playlist.daily"
            case .styleDaily: "playlist.style_daily"
            case .downloaded(let playlistID): "downloaded.playlist playlist_id=\(playlistID)"
            case .local: "playlist.local"
            }
        case .playlistFolder: "playlistFolder"
        case .searchCategory: "searchCategory"
        }
    }

    fileprivate var isArtist: Bool {
        if case .artist = self { return true }
        return false
    }

    var initialCategoryTitle: (title: String, mode: NavigationBarItem.TitleDisplayMode)? {
        let category: LibraryCategory
        switch self {
        case .category(let value): category = value
        case .downloadedCategory(.downloaded): return nil
        case .downloadedCategory(let value): category = value
        case .album, .artist, .libraryArtist, .libraryArtistAlbum, .artistSection, .playlist, .playlistFolder, .searchCategory, .downloadedAlbum, .downloadedPlaylist, .downloadedArtist:
            return nil
        }
        switch category {
        case .playlists: return ("播放列表", .large)
        case .artists: return ("艺人", .large)
        case .albums: return ("专辑", .large)
        case .songs: return ("歌曲", .large)
        case .downloaded: return ("已下载", .inline)
        }
    }
}
