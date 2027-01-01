import FrontAMPlayer
import SwiftUI

@MainActor
protocol CollectionDownloadCoordinating {
    func downloadCollection(_ route: LibraryRoute) -> Bool
    func removeDownloadedCollection(_ route: LibraryRoute) -> Bool
    func downloadedState(for route: LibraryRoute) -> Bool?
    func canDownloadCollection(_ route: LibraryRoute) -> Bool
    func canRemoveDownloadedCollection(_ route: LibraryRoute) -> Bool
    func stopDownloadingCollection(_ route: LibraryRoute)
}

@MainActor
protocol DownloadSongPreparing {
    func resolveQueueDownload(for song: LibrarySongItem) -> LibrarySongItem?
    func prepareSongForLibraryAction(_ song: LibrarySongItem) -> LibrarySongItem?
}

@MainActor
protocol AccountSongServices {
    func favoriteForAccountSong(_ song: LibrarySongItem) -> OnlineSongFavorite?
    func shouldRetainSavedFavorite(for song: LibrarySongItem) -> Bool
}

@MainActor
protocol SimilarSongPlaying {
    func playSimilarSongs(for song: LibrarySongItem)
    func supportsSimilarSongs(for song: LibrarySongItem) -> Bool
}

/// Immutable online/download capability bridge installed atomically once providers are assembled.
@MainActor
struct OnlineBridge {
    let downloads: (any ManagedDownloadQuerying)?
    let collectionDownloads: (any CollectionDownloadCoordinating)?
    let songPreparation: (any DownloadSongPreparing)?
    let accountSongs: (any AccountSongServices)?
    let similarSongs: (any SimilarSongPlaying)?

    static let disconnected = OnlineBridge()

    init(
        downloads: (any ManagedDownloadQuerying)? = nil,
        collectionDownloads: (any CollectionDownloadCoordinating)? = nil,
        songPreparation: (any DownloadSongPreparing)? = nil,
        accountSongs: (any AccountSongServices)? = nil,
        similarSongs: (any SimilarSongPlaying)? = nil
    ) {
        self.downloads = downloads
        self.collectionDownloads = collectionDownloads
        self.songPreparation = songPreparation
        self.accountSongs = accountSongs
        self.similarSongs = similarSongs
    }
}

/// Complete immutable service bundle installed atomically into `AppContainer` and its Core/Feature stores.
@MainActor
struct OnlineServiceAssembly {
    let bridge: OnlineBridge
    let songFavorites: (any SongFavoriteHandling)?
    let remotePlaybackResources: (any RemotePlaybackResourceProviding)?
    let playlistOnline: (any PlaylistOnlineServing)?
    let playlistDownloads: (any PlaylistDownloadHandling)?
    let playbackContinuation: (any PlaybackContinuationProviding)?
    let playbackReporting: (any PlaybackReportingObserving)?
    let downloadCommands: (any LibraryDownloadCommandHandling)?

    init(
        bridge: OnlineBridge = .disconnected,
        songFavorites: (any SongFavoriteHandling)? = nil,
        remotePlaybackResources: (any RemotePlaybackResourceProviding)? = nil,
        playlistOnline: (any PlaylistOnlineServing)? = nil,
        playlistDownloads: (any PlaylistDownloadHandling)? = nil,
        playbackContinuation: (any PlaybackContinuationProviding)? = nil,
        playbackReporting: (any PlaybackReportingObserving)? = nil,
        downloadCommands: (any LibraryDownloadCommandHandling)? = nil
    ) {
        self.bridge = bridge
        self.songFavorites = songFavorites
        self.remotePlaybackResources = remotePlaybackResources
        self.playlistOnline = playlistOnline
        self.playlistDownloads = playlistDownloads
        self.playbackContinuation = playbackContinuation
        self.playbackReporting = playbackReporting
        self.downloadCommands = downloadCommands
    }
}

@MainActor
private struct AppContainerPlaybackFavoriteService: PlaybackFavoriteServing {
    weak var container: AppContainer?

    var supportsFavoriteToggle: Bool { true }

    func resolveFavoriteState(for song: LibrarySongItem) -> Bool? {
        guard let container, let resolved = container.playerNavigationSong(id: song.id) else { return nil }
        return container.resolvingFavorite(resolved).isFavorite
    }

    func toggleFavorite(for song: LibrarySongItem) {
        guard let container, let resolved = container.playerNavigationSong(id: song.id) else { return }
        container.songLibrary.setFavorite(resolved.id, !container.resolvingFavorite(resolved).isFavorite)
    }

    func shouldRetainSavedFavorite(for song: LibrarySongItem) -> Bool {
        container?.onlineBridge.accountSongs?.shouldRetainSavedFavorite(for: song) ?? false
    }
}

@MainActor
final class AppContainer: SongLibraryObserving {
    #if DEBUG && targetEnvironment(simulator)
    static let shared = DebugLaunchRouter.playbackTestContainer() ?? AppContainer()
    #else
    static let shared = AppContainer()
    #endif

    let catalog = LibraryCatalog()
    let songLibrary = SongLibrary(songs: [])
    let player: NowPlayingModel
    let playlistLibrary = PlaylistLibrary(playlists: [
        LibraryPlaylistItem(id: "favorites", title: "喜爱歌曲", artwork: .favorites,
                            isPinned: true, isSystem: true)
    ])
    let downloads = LibraryDownloads()
    let toasts = LibraryToastCenter()
    let pinnedAlbums: LibrarySelectionSet
    let pinnedOrder = PinnedOrderStore()
    let favoriteArtists = LibrarySelectionSet(ids: [], key: AppDefaultsKey.favoriteArtists)
    let artistPreferences = LibraryArtistPreferences()
    let deletedAlbums: LibrarySelectionSet
    private(set) var onlineBridge = OnlineBridge.disconnected

    func installOnlineBridge(_ bridge: OnlineBridge) {
        onlineBridge = bridge
        if let downloads = bridge.downloads {
            catalog.downloadedOnlineSongID = { downloads.downloadedOnlineSongID(for: $0) }
        }
    }

    /// Atomically binds all online, download, playlist, and playback services in a single
    /// deterministic step so startup ordering cannot leave half-wired subsystems behind.
    func installOnlineServices(_ assembly: OnlineServiceAssembly, runtimeOverride: LocalLibraryRuntime? = nil) {
        installOnlineBridge(assembly.bridge)
        songLibrary.configureServices(
            downloads: assembly.bridge.downloads,
            favorites: assembly.songFavorites
        )
        (runtimeOverride ?? runtime).configureServices(
            downloads: assembly.bridge.downloads,
            remoteResources: assembly.remotePlaybackResources
        )
        playlistLibrary.configureServices(
            online: assembly.playlistOnline,
            downloads: assembly.playlistDownloads
        )
        player.configureServices(
            offlineSongs: assembly.bridge.downloads,
            continuation: assembly.playbackContinuation,
            reporting: assembly.playbackReporting
        )
        downloads.configureCommands(assembly.downloadCommands)
    }

    var collectionDownloads: (any CollectionDownloadCoordinating)? { onlineBridge.collectionDownloads }

    func resolveQueueDownload(for song: LibrarySongItem) -> LibrarySongItem? {
        guard let preparer = onlineBridge.songPreparation else { return song }
        return preparer.resolveQueueDownload(for: song)
    }

    func prepareSongForLibraryAction(_ song: LibrarySongItem) -> LibrarySongItem? {
        guard let preparer = onlineBridge.songPreparation else { return song }
        return preparer.prepareSongForLibraryAction(song)
    }

    var hasSongLibraryActionPreparer: Bool { onlineBridge.songPreparation != nil }

    func favoriteForAccountSong(_ song: LibrarySongItem) -> OnlineSongFavorite? {
        onlineBridge.accountSongs?.favoriteForAccountSong(song)
    }

    func favoriteDownloadedSongID(for songID: String) -> Int64? {
        onlineBridge.downloads?.favoriteDownloadedSongID(for: songID)
    }

    func downloadedOnlineSongID(for songID: String) -> Int64? {
        onlineBridge.downloads?.downloadedOnlineSongID(for: songID) ?? catalog.downloadedOnlineSongID?(songID)
    }

    func playSimilarSongs(for song: LibrarySongItem) {
        onlineBridge.similarSongs?.playSimilarSongs(for: song)
    }

    func supportsSimilarSongs(for song: LibrarySongItem) -> Bool {
        onlineBridge.similarSongs?.supportsSimilarSongs(for: song) ?? false
    }

    var playbackAccountID: String?

    private let documentsDirectory: URL
    private let libraryStoreDirectory: URL
    private let backdropPreparer: AlbumArtworkBackdropPreparer

    init(albumDefaults: UserDefaults = .standard,
         documents: URL = .documentsDirectory,
         store: URL = AppStoragePaths.library,
         player: NowPlayingModel = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false, elapsed: 0),
         backdropPreparer: AlbumArtworkBackdropPreparer = .shared) {
        self.player = player
        self.documentsDirectory = documents
        self.libraryStoreDirectory = store
        self.backdropPreparer = backdropPreparer
        pinnedAlbums = LibrarySelectionSet(ids: [], key: AppDefaultsKey.pinnedAlbums, defaults: albumDefaults)
        deletedAlbums = LibrarySelectionSet(ids: [], key: AppDefaultsKey.deletedAlbums, defaults: albumDefaults)
        songLibrary.addObserver(self)
        player.configureFavorites(AppContainerPlaybackFavoriteService(container: self))
    }

    func songLibraryDidChangeFavorite(songID: String, isFavorite: Bool) {
        player.refreshRemoteFavoriteState()
    }

    private(set) lazy var runtime = LocalLibraryRuntime(
        documents: documentsDirectory, store: libraryStoreDirectory,
        songLibrary: songLibrary, playlistLibrary: playlistLibrary, player: player,
        pinnedAlbums: pinnedAlbums, deletedAlbums: deletedAlbums,
        backdropPreparer: backdropPreparer,
        onLocalSongsApplied: { [artistPreferences, downloads, songLibrary] songs in
            artistPreferences.registerLocalCredits(in: songs.filter { !songLibrary.isManagedDownload($0) })
            downloads.setLocalSongs(songs)
        })

    private(set) lazy var referencePlayer = PlayerState(model: player)
    private(set) lazy var referenceLibrary: PlayerLyricsController = {
        let root = runtime.root
        return PlayerLyricsController(reader: PlayerLyricsStoreAdapter(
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
