import FrontAMPlayer
import SwiftUI

/// Download and account actions are published together after both providers connect.
@MainActor
struct OnlineBridge {
    var collectionDownloads = CollectionDownloadHandling()
    var resolveQueueDownload: (LibrarySongItem) -> LibrarySongItem? = { $0 }
    var prepareSongForLibraryAction: ((LibrarySongItem) -> LibrarySongItem?)?
    var favoriteForAccountSong: ((LibrarySongItem) -> OnlineSongFavorite?)?
    var favoriteDownloadedSongID: ((String) -> Int64?)?
    var playSimilarSongs: ((LibrarySongItem) -> Void)?
    var supportsSimilarSongs: ((LibrarySongItem) -> Bool)?
}

@MainActor
final class AppContainer {
    #if DEBUG && targetEnvironment(simulator)
    static let shared = DebugLaunchRouter.playbackTestContainer() ?? AppContainer()
    #else
    static let shared = AppContainer()
    #endif

    let catalog = LibraryCatalog()
    let songLibrary = SongLibrary(songs: [])
    let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false, elapsed: 0)
    let playlistLibrary = PlaylistLibrary(playlists: [
        LibraryPlaylistItem(id: "favorites", title: "喜爱歌曲", artwork: .favorites,
                            isFavorite: true, isPinned: true, isSystem: true)
    ])
    let downloads = LibraryDownloads()
    let toasts = LibraryToastCenter()
    let pinnedAlbums: LibrarySelectionSet
    let pinnedOrder = PinnedOrderStore()
    let favoriteAlbums: LibrarySelectionSet
    let favoriteArtists = LibrarySelectionSet(ids: [], key: AppDefaultsKey.favoriteArtists)
    let artistPreferences = LibraryArtistPreferences()
    let deletedAlbums: LibrarySelectionSet
    private(set) var onlineBridge = OnlineBridge()

    func installOnlineBridge(_ bridge: OnlineBridge) {
        onlineBridge = bridge
    }

    var collectionDownloads: CollectionDownloadHandling { onlineBridge.collectionDownloads }
    var resolveQueueDownload: (LibrarySongItem) -> LibrarySongItem? { onlineBridge.resolveQueueDownload }
    var prepareSongForLibraryAction: ((LibrarySongItem) -> LibrarySongItem?)? { onlineBridge.prepareSongForLibraryAction }
    var favoriteForAccountSong: ((LibrarySongItem) -> OnlineSongFavorite?)? { onlineBridge.favoriteForAccountSong }
    var favoriteDownloadedSongID: ((String) -> Int64?)? { onlineBridge.favoriteDownloadedSongID }
    var playSimilarSongs: ((LibrarySongItem) -> Void)? { onlineBridge.playSimilarSongs }
    var supportsSimilarSongs: ((LibrarySongItem) -> Bool)? { onlineBridge.supportsSimilarSongs }
    var playbackAccountID: String?

    private let documentsDirectory: URL
    private let libraryStoreDirectory: URL
    private let backdropPreparer: AlbumArtworkBackdropPreparer

    init(albumDefaults: UserDefaults = .standard,
         documents: URL = .documentsDirectory,
         store: URL = AppStoragePaths.library,
         backdropPreparer: AlbumArtworkBackdropPreparer = .shared) {
        self.documentsDirectory = documents
        self.libraryStoreDirectory = store
        self.backdropPreparer = backdropPreparer
        pinnedAlbums = LibrarySelectionSet(ids: [], key: AppDefaultsKey.pinnedAlbums, defaults: albumDefaults)
        favoriteAlbums = LibrarySelectionSet(ids: [], key: AppDefaultsKey.favoriteAlbums, defaults: albumDefaults)
        deletedAlbums = LibrarySelectionSet(ids: [], key: AppDefaultsKey.deletedAlbums, defaults: albumDefaults)
        songLibrary.onFavoriteChange = { [weak player] _, _ in
            player?.refreshRemoteFavoriteState()
        }
        player.resolveFavoriteState = { [weak self] song in
            guard let self, let resolved = self.playerNavigationSong(id: song.id) else { return nil }
            return self.resolvingFavorite(resolved).isFavorite
        }
        player.toggleFavoriteAction = { [weak self] song in
            guard let self, let resolved = self.playerNavigationSong(id: song.id) else { return }
            self.songLibrary.setFavorite(resolved.id, !self.resolvingFavorite(resolved).isFavorite)
        }
    }

    private(set) lazy var runtime = LocalLibraryRuntime(
        documents: documentsDirectory, store: libraryStoreDirectory,
        songLibrary: songLibrary, playlistLibrary: playlistLibrary, player: player,
        favoriteAlbums: favoriteAlbums, pinnedAlbums: pinnedAlbums, deletedAlbums: deletedAlbums,
        backdropPreparer: backdropPreparer,
        onLocalSongsApplied: { [artistPreferences, downloads] in
            artistPreferences.registerLocalCredits(in: $0)
            downloads.setLocalSongs($0)
        })

    private(set) lazy var referencePlayer = PlayerState(model: player)
    private(set) lazy var referenceLibrary: PlayerLyricsController = {
        let root = runtime.root
        return PlayerLyricsController(reader: PlayerLyricsStoreAdapter(
            storageDirectory: AppStoragePaths.lyrics,
            root: root,
            resolveAudioURL: { id in
                let url = root.appending(path: id)
                return FileManager.default.fileExists(atPath: url.path) ? url : nil
            }))
    }()
}

@MainActor
enum LocalLibrary {
    private static var shared: AppContainer { .shared }

    static var runtime: LocalLibraryRuntime { shared.runtime }
    static var catalog: LibraryCatalog { shared.catalog }
    static var songLibrary: SongLibrary { shared.songLibrary }
    static var player: NowPlayingModel { shared.player }
    static var playlistLibrary: PlaylistLibrary { shared.playlistLibrary }
    static var downloads: LibraryDownloads { shared.downloads }
    static var toasts: LibraryToastCenter { shared.toasts }
    static var pinnedAlbums: LibrarySelectionSet { shared.pinnedAlbums }
    static var favoriteAlbums: LibrarySelectionSet { shared.favoriteAlbums }
    static var favoriteArtists: LibrarySelectionSet { shared.favoriteArtists }
    static var deletedAlbums: LibrarySelectionSet { shared.deletedAlbums }
    static var referenceLibrary: PlayerLyricsController { shared.referenceLibrary }
    static var referencePlayer: PlayerState { shared.referencePlayer }
    static var playbackAccountID: String? {
        get { shared.playbackAccountID }
        set { shared.playbackAccountID = newValue }
    }

    static var songs: [LibrarySongItem] { shared.songs }
    static var allSongs: [LibrarySongItem] { shared.allSongs }
    static var favorites: [LibrarySongItem] { shared.favorites }
    static var albums: [LibraryShelfItem] { shared.albums }
    static var artists: [LibraryArtistItem] { shared.artists }
    static var playlists: [LibraryPlaylistItem] { shared.playlists }
    static var pinned: [LibraryShelfItem] { shared.pinned }
    static var recentlyAdded: [LibraryShelfItem] { shared.recentlyAdded }
    static var menuActions: CollectionMenuActions { shared.menuActions }
    static var app: some View { shared.app }

    static func favoriteRows(online: [LibrarySongItem], favorites: [LibrarySongItem],
                             downloadedSongID: (String) -> Int64?) -> [LibrarySongItem] {
        AppContainer.favoriteRows(online: online, favorites: favorites, downloadedSongID: downloadedSongID)
    }

    static func albumDetail(_ id: String) -> CollectionDetail? { shared.albumDetail(id) }
    static func playlistDetail(_ id: String) -> CollectionDetail? { shared.playlistDetail(id) }
    static func songActions(for route: LibraryRoute) -> SongMenuActions { shared.songActions(for: route) }
    static func songAlbumPreview(_ song: LibrarySongItem, route: LibraryRoute) -> LibraryNavigationPreview? {
        shared.songAlbumPreview(song, route: route)
    }
}
