import FrontAMNavigation
import FrontAMPages
import FrontAMPlayer
import SwiftUI
import UIKit

@MainActor
private struct PlayerSingAlongPresenter: PlaybackSingAlongPresenting {
    weak var singAlong: PlayerSingAlong?
    weak var toasts: LibraryToastCenter?

    func syncSingAlongState(isEnabled: Bool, vocalLevel: Double) {
        singAlong?.syncState(isEnabled: isEnabled, vocalLevel: vocalLevel)
    }

    func notifySingAlongAvailabilityChanged() {
        singAlong?.notifyAvailabilityChanged()
    }

    func showSingAlongFailureMessage(_ message: String) {
        toasts?.show(.error(message))
    }
}

@MainActor
extension AppContainer {
    func playerActions(navigate: @escaping (LibraryRoute, LibraryNavigationPreview?) -> Void,
                       openAudioQualitySettings: (() -> Void)?) -> PlayerActions {
        let openRoute: (LibraryRoute) -> Void = { navigate($0, nil) }
        let actions = PlayerActions(
            isFavorite: { id in self.playerNavigationSong(id: id).map(self.resolvingFavorite)?.isFavorite == true },
            toggleFavorite: { id in
                guard let song = self.playerNavigationSong(id: id) else {
                    if OnlineSongIdentity.hasReservedPrefix(id), LibraryNetworkAccess.allowOnlineAction() {
                        self.toasts.show(.error("请登录原网易云账号后重试"))
                    }
                    return
                }
                self.songLibrary.setFavorite(id, !self.resolvingFavorite(song).isFavorite)
            },
            addToPlaylist: { id in
                guard let song = self.playerNavigationSong(id: id) else { return }
                self.playlistLibrary.pendingAddition = .init(songs: [song])
            },
            openAlbum: { id in
                guard let song = self.playerNavigationSong(id: id) else { return }
                self.songActions.openAlbum(song) { route in navigate(route, self.songAlbumPreview(song, route: route)) }
            },
            openArtist: { id in
                guard let song = self.playerNavigationSong(id: id) else { return }
                if let ref = song.artistReferences.first(where: { (CatalogRouteIdentity.parseArtistID($0.id) ?? 0) > 0 }) { openRoute(.artist(ref.id)) }
                else if song.isOnline || song.displaySource.isCatalogGuest {
                    guard NeteaseSongPayload.realText(song.artist) != nil else { return }
                    self.catalog.openSongArtist?(song, nil, openRoute)
                }
                else if let route = self.localArtistRoutes(for: song).first?.route { openRoute(route) }
            }, artistNames: { id in
                guard let song = self.playerNavigationSong(id: id) else { return [] }
                let refs = song.artistReferences
                    .filter { (CatalogRouteIdentity.parseArtistID($0.id) ?? 0) > 0 }
                    .map(\.name)
                if !refs.isEmpty { return refs }
                if song.isOnline || song.displaySource.isCatalogGuest {
                    return NeteaseSongPayload.realText(song.artist).map { [$0] } ?? []
                }
                return self.localArtistRoutes(for: song).map(\.name)
            }, openNamedArtist: { id, name in
                guard let song = self.playerNavigationSong(id: id) else { return }
                guard NeteaseSongPayload.realText(name) != nil else { return }
                if let ref = song.artistReferences.first(where: {
                    (CatalogRouteIdentity.parseArtistID($0.id) ?? 0) > 0 && LibraryArtistPreferences.matchesCredit($0.name, name)
                }) { openRoute(.artist(ref.id)) }
                else if song.isOnline || song.displaySource.isCatalogGuest { self.catalog.openSongArtist?(song, name, openRoute) }
                else if let route = self.localArtistRoutes(for: song).first(where: { LibraryArtistPreferences.matchesCredit($0.name, name) })?.route { openRoute(route) }
            }, prepareFavoriteFeedback: { LibraryHaptics.prepareSuccess() }, feedback: { LibraryHaptics.success() }, notify: { self.toasts.show(LibraryToast($0)) }, completesFavoriteSynchronously: { id in
                guard let song = self.visibleLibrarySong(id: id) else { return false }
                return !self.favoriteRequiresAccount(song)
            }, audioQuality: { id in
                guard self.player.hasCurrent else { return nil }
                if self.player.current.id != id {
                    guard let destination = self.player.activeAutoMixDestination,
                          self.player.occurrences[destination.index].song.id == id else { return nil }
                    let song = self.player.occurrences[destination.index].song
                    let prepared = self.player.preparedResourceMetadata
                    let downloadedPath = self.offlineBacking.relativePath(for: id)
                    let isDownloaded = prepared?.isDownloaded == true || downloadedPath != nil
                    if isDownloaded || !song.isOnline {
                        let quality = prepared?.quality.flatMap(NeteaseMusicQuality.init(rawValue:))
                        if let quality, !quality.isLosslessOrHigher {
                            return nil
                        }
                        let fileURL: URL? = if let preparedURL = prepared?.url, preparedURL.isFileURL {
                            preparedURL
                        } else if let downloadedPath {
                            self.runtime.root.appending(path: downloadedPath)
                        } else if !song.isOnline {
                            self.runtime.root.appending(path: id)
                        } else {
                            nil
                        }
                        let spec = fileURL.flatMap(AudioFileQualitySpec.inspect(url:))
                        let fallbackFormat: String? = spec == nil ? fileURL.flatMap(AudioFileQualitySpec.losslessFormatName(for:)) : nil
                        if isDownloaded {
                            let kind: PlayerAudioQuality.Kind
                            if let spec {
                                kind = spec.qualityKind
                            } else if let quality {
                                kind = quality == .hiRes ? .hiRes : .lossless
                            } else if fallbackFormat != nil {
                                kind = .lossless
                            } else {
                                return nil
                            }
                            return PlayerAudioQuality.losslessBadge(
                                kind: kind,
                                spec: spec,
                                fallbackFormat: fallbackFormat,
                                allowsSettings: true
                            )
                        }
                        guard spec != nil || fallbackFormat != nil else { return nil }
                        return PlayerAudioQuality.losslessBadge(
                            kind: spec?.qualityKind ?? .lossless,
                            spec: spec,
                            fallbackFormat: fallbackFormat,
                            allowsSettings: false
                        )
                    }
                    guard let value = prepared?.quality,
                          let quality = NeteaseMusicQuality(rawValue: value),
                          quality.isLosslessOrHigher else { return nil }
                    let spec = prepared.flatMap { $0.url.isFileURL ? AudioFileQualitySpec.inspect(url: $0.url) : nil }
                    let fallbackFormat: String? = prepared.flatMap {
                        AudioFileQualitySpec.losslessFormatName(for: $0.url)
                    }
                    return PlayerAudioQuality.losslessBadge(
                        kind: spec?.qualityKind ?? (quality == .hiRes ? .hiRes : .lossless),
                        spec: spec,
                        fallbackFormat: fallbackFormat,
                        allowsSettings: true
                    )
                }
                let downloadedPath = self.offlineBacking.relativePath(for: id)
                let isDownloaded = self.player.displaysDownloadedQuality(fileExists: downloadedPath != nil)
                if isDownloaded || !self.player.current.isOnline {
                    let quality = self.player.actualQuality.flatMap(NeteaseMusicQuality.init(rawValue:))
                    if let quality, !quality.isLosslessOrHigher {
                        return nil
                    }
                    let fileURL: URL? = if self.player.isPlayingDownloadedResource, let loadedURL = self.player.loadedAudioFileURL {
                        loadedURL
                    } else if let downloadedPath {
                        self.runtime.root.appending(path: downloadedPath)
                    } else if !self.player.current.isOnline {
                        self.player.loadedAudioFileURL ?? self.runtime.root.appending(path: id)
                    } else {
                        nil
                    }
                    let isLoadedFile = fileURL != nil && fileURL == self.player.loadedAudioFileURL
                    let spec = isLoadedFile ? self.player.loadedAudioFileSpec : nil
                    let fallbackFormat: String? = isLoadedFile
                        ? nil
                        : fileURL.flatMap(AudioFileQualitySpec.losslessFormatName(for:))
                    if isDownloaded {
                        if isLoadedFile, spec == nil {
                            return nil
                        }
                        let kind: PlayerAudioQuality.Kind
                        if let spec {
                            kind = spec.qualityKind
                        } else if let quality {
                            kind = quality == .hiRes ? .hiRes : .lossless
                        } else if fallbackFormat != nil {
                            kind = .lossless
                        } else {
                            return nil
                        }
                        return PlayerAudioQuality.losslessBadge(
                            kind: kind,
                            spec: spec,
                            fallbackFormat: fallbackFormat,
                            allowsSettings: true
                        )
                    }
                    guard spec != nil || fallbackFormat != nil else { return nil }
                    return PlayerAudioQuality.losslessBadge(
                        kind: spec?.qualityKind ?? .lossless,
                        spec: spec,
                        fallbackFormat: fallbackFormat,
                        allowsSettings: false
                    )
                }
                guard let value = self.player.actualQuality,
                      let quality = NeteaseMusicQuality(rawValue: value),
                      quality.isLosslessOrHigher else { return nil }
                if self.player.loadedAudioFileURL != nil, self.player.loadedAudioFileSpec == nil {
                    return nil
                }
                let spec = self.player.loadedAudioFileSpec
                return PlayerAudioQuality.losslessBadge(
                    kind: spec?.qualityKind ?? (quality == .hiRes ? .hiRes : .lossless),
                    spec: spec,
                    fallbackFormat: self.player.loadedResourceFormatName,
                    allowsSettings: true
                )
            }, openAudioQualitySettings: openAudioQualitySettings, playSimilar: { track in
                guard let song = self.playerSimilarSong(id: track.id) else { return }
                self.playSimilarSongs(for: song)
            }, canPlaySimilar: { track in
                guard let song = self.playerSimilarSong(id: track.id) else { return false }
                return self.supportsSimilarSongs(for: song)
            })
        actions.singAlong.isAvailable = { track in
            self.player.isSingAlongAvailable(for: track.id)
        }
        actions.singAlong.onChange = { track, state in
            self.player.applySingAlongInteraction(
                trackID: track.id,
                isEnabled: state.isEnabled,
                vocalLevel: state.vocalLevel
            )
        }
        self.player.configureSingAlongPresentation(
            PlayerSingAlongPresenter(singAlong: actions.singAlong, toasts: self.toasts)
        )
        actions.singAlong.syncState(
            isEnabled: self.player.isSingAlongEnabled,
            vocalLevel: self.player.singAlongVocalLevel
        )
        self.player.probeCurrentTrackSingAlongAvailabilityIfNeeded()
        return actions
    }

    private func playerSimilarSong(id: String) -> LibrarySongItem? {
        if let song = playerNavigationSong(id: id) { return song }
        if let queued = player.occurrences.first(where: { $0.song.id == id })?.song { return queued }
        if let historical = player.playbackHistory.first(where: { $0.song.id == id })?.song { return historical }
        return nil
    }

    private func collection(_ route: LibraryRoute) -> (title: String, songs: [LibrarySongItem])? {
        switch route {
        case .album(let id): albumDetail(id).map { ($0.title, $0.songs) }
        case .playlist(let id): playlistDetail(id).map { ($0.title, $0.songs) }
        case .artist(let id): (id, songs.filter { $0.albumArtist == id })
        case .libraryArtistAlbum(let artist, let album): libraryArtistAlbum(artist, albumID: album).map { ($0.title, $0.songs) }
        default: nil
        }
    }

    func playbackCollection(_ route: LibraryRoute) -> PlaybackCollectionReference? {
        switch route {
        case .album(let id), .downloadedAlbum(let id):
            guard let detail = albumDetail(id) ?? downloadedAlbumDetail(id) else { return nil }
            if CatalogRouteIdentity.isCatalogID(id) {
                return .init(kind: .onlineAlbum, id: id, ownerID: playbackAccountID, title: detail.title)
            }
            return .init(kind: .localAlbum, id: id, ownerID: nil, title: detail.title)
        case .libraryArtistAlbum(let artist, let album):
            guard let detail = libraryArtistAlbum(artist, albumID: album) else { return nil }
            return .init(kind: .localAlbum, id: album, ownerID: nil, title: detail.title)
        case .playlist(let id), .downloadedPlaylist(let id):
            guard let item = playlistLibrary.playlist(id) else { return nil }
            if item.isSystem { return .init(kind: .favorites, id: id, ownerID: playbackAccountID, title: item.title) }
            return .init(kind: item.sourceOwnerID == nil ? .localPlaylist : .onlinePlaylist,
                         id: id, ownerID: item.sourceOwnerID, title: item.title)
        default: return nil
        }
    }

    func withCollection(_ route: LibraryRoute, beforeLoading: () -> Void = {},
                        perform: @escaping @MainActor ((title: String, songs: [LibrarySongItem])) -> Void) {
        guard let current = collection(route) else { return }
        guard case .playlist(let id) = route, let item = playlistLibrary.playlist(id),
              !item.isDownloadedSnapshot,
              item.sourceOwnerID != nil || playlistLibrary.onlineHasMore.contains(id) || (item.isSystem && playbackAccountID != nil),
              !playlistLibrary.loadedOnlinePlaylistIDs.contains(id) || playlistLibrary.onlineHasMore.contains(id) else {
            perform(current)
            return
        }
        if LibraryNetworkAccess.isOffline {
            let available = current.songs.filter { player.canPlayOffline($0) }
            guard !available.isEmpty else {
                _ = LibraryNetworkAccess.allowOnlineAction()
                return
            }
            perform((current.title, available))
            return
        }
        let owner = item.sourceOwnerID
        let accountID = playbackAccountID
        guard playlistLibrary.hasOnlinePlaylistLoader else {
            toasts.show(.error("请登录网易云账号后重试"))
            return
        }
        beforeLoading()
        Task {
            let completed = await playlistLibrary.completeOnlinePlaylist(id: id)
            guard !Task.isCancelled, playlistLibrary.playlist(id)?.sourceOwnerID == owner,
                  playbackAccountID == accountID else { return }
            if let error = playlistLibrary.onlineErrors[id] {
                toasts.show(.error(error))
                return
            }
            guard completed, !playlistLibrary.onlineHasMore.contains(id),
                  !playlistLibrary.loadingPlaylistIDs.contains(id), let value = collection(route) else {
                toasts.show(.error("播放列表尚未完整加载，请重试"))
                return
            }
            perform(value)
        }
    }

    var menuActions: CollectionMenuActions {
        CollectionMenuActions(
            play: { route, shuffled in
                if self.catalog.handles(route) { self.catalog.actions.play(route, shuffled); return }
                var acknowledged = false
                self.withCollection(route, beforeLoading: {
                    LibraryHaptics.impact()
                    acknowledged = true
                }) { collection in
                    self.player.requestPlay(collection.songs, from: collection.title, shuffled: shuffled,
                                            collection: self.playbackCollection(route), givesFeedback: !acknowledged)
                }
            },
            playNext: { route in
                if self.catalog.handles(route) { self.catalog.actions.playNext(route); return }
                self.withCollection(route) { collection in
                    guard !collection.songs.isEmpty else { return }
                    self.player.insertNext(collection.songs)
                    self.toasts.show(.playingNext)
                }
            },
            playLater: { route in
                if self.catalog.handles(route) { self.catalog.actions.playLater(route); return }
                self.withCollection(route) { collection in
                    guard !collection.songs.isEmpty else { return }
                    self.player.appendLater(collection.songs)
                    self.toasts.show(.addedToQueue)
                }
            },
            toggleFavorite: { route in
                if self.catalog.handles(route) { self.catalog.actions.toggleFavorite(route); return }
                switch route {
                case .artist(let id): self.favoriteArtists.toggle(id)
                case .libraryArtist(let id): self.toggleLibraryArtistFavorite(id)
                default: break
                }
            },
            addToLibrary: { route in
                if self.catalog.handles(route) { self.catalog.actions.addToLibrary(route) }
            },
            canAddToLibrary: { route in
                self.catalog.handles(route) ? self.catalog.actions.canAddToLibrary(route) : false
            },
            usesHostDeletionConfirmation: { route in
                guard case .playlist(let id) = route else { return false }
                return self.playlistLibrary.playlist(id)?.isAccountEditable == true
            },
            usesManagedCollectionActions: CatalogRouteIdentity.isCatalogID,
            togglePin: { route in
                switch route {
                case .playlist(let id):
                    self.playlistLibrary.togglePin(id)
                case .album(let id): self.pinnedAlbums.toggle(id)
                case .libraryArtist(let id):
                    guard let artist = self.libraryArtist(id) else { return }
                    self.artistPreferences.togglePin(id, name: artist.name, owner: self.libraryArtistOwner)
                default: break
                }
            },
            addToPlaylist: { route in
                if self.catalog.handles(route) { self.catalog.actions.addToPlaylist(route); return }
                self.withCollection(route) { collection in
                    self.playlistLibrary.pendingAddition = .init(songs: collection.songs)
                }
            },
            playbackSource: { self.player.isPlaying ? self.player.sourceTitle : nil },
            requestMove: { self.playlistLibrary.pendingMove = self.playlistLibrary.playlist($0) },
            showsPlaylistEditingActions: { id in
                if self.playlistLibrary.canDeleteDownloaded(id) { return false }
                if case .account = PlaylistRouteIdentity(id) { return self.playlistLibrary.playlist(id)?.isAccountEditable == true }
                return true
            },
            canDelete: { route in
                if self.catalog.handles(route) { return self.catalog.actions.canDelete(route) }
                return switch route {
                case .playlist(let id): self.playlistLibrary.playlist(id)?.isAccountEditable == true || self.playlistLibrary.canDelete(id) || self.playlistLibrary.canUnsubscribe(id) || self.playlistLibrary.canDeleteDownloaded(id)
                case .album: true
                default: false
                }
            },
            canCustomizeCover: { route in
                guard case .playlist(let id) = route else { return false }
                return self.playlistLibrary.canCustomizeCover(id)
            },
            hasCustomCover: { route in
                guard case .playlist(let id) = route else { return false }
                return self.playlistLibrary.hasCustomCover(id)
            },
            customizeCover: { route, source in
                guard case .playlist(let id) = route, self.playlistLibrary.canCustomizeCover(id) else { return }
                self.playlistLibrary.pendingCoverEdit = .init(playlistID: id, source: source)
            },
            requestResetCover: { route in
                guard case .playlist(let id) = route, self.playlistLibrary.canCustomizeCover(id) else { return }
                self.playlistLibrary.pendingCoverReset = self.playlistLibrary.playlist(id)
            },
            isDownloaded: { route in
                if let value = self.collectionDownloads?.downloadedState(for: route) { return value }
                if case .album(let id) = route { return self.isAlbumDownloaded(id) }
                return false
            },
            edit: { route in
                guard case .playlist(let id) = route else { return }
                self.playlistLibrary.pendingEdit = self.playlistLibrary.playlist(id)
            },
            requestDelete: { route in
                guard case .playlist(let id) = route else { return }
                self.playlistLibrary.pendingDeletion = self.playlistLibrary.playlists.first { $0.id == id }
            },
            delete: { route in
                if self.catalog.handles(route) { self.catalog.actions.delete(route); return }
                switch route {
                case .playlist(let id):
                    let deletedReference = self.playbackCollection(route)
                    if !self.playlistLibrary.canUnsubscribe(id) { LibraryHaptics.mediumImpact() }
                    if self.playlistLibrary.playlist(id)?.isAccountEditable == true {
                        self.playlistLibrary.pendingDeletion = self.playlistLibrary.playlist(id)
                    } else {
                        self.playlistLibrary.deletePlaylist(id)
                        if let ref = deletedReference, let containerID = MediaSuggestionContainerID(reference: ref) {
                            MediaSuggestionsCoordinator.shared.handleContainerDeleted(containerID)
                        }
                    }
                case .album(let id):
                    let deletedReference = self.playbackCollection(route)
                    LibraryHaptics.mediumImpact()
                    let removed = self.albumSongs(id)
                    self.deletedAlbums.insert(id)
                    self.removeDeletedSongReferences(removed)
                    self.pinnedAlbums.remove(id)
                    if let ref = deletedReference, let containerID = MediaSuggestionContainerID(reference: ref) {
                        MediaSuggestionsCoordinator.shared.handleContainerDeleted(containerID)
                    }
                default: break
                }
            },
            notify: { self.toasts.show($0) },
            defersQueueNotice: true,
            removeDownload: { route in
                if self.collectionDownloads?.removeDownloadedCollection(route) == true { return }
                if case .album(let id) = route { self.downloads.requestRemoval(self.albumSongs(id)) }
            },
            download: { route in
                if self.collectionDownloads?.downloadCollection(route) == true { return }
                if case .album(let id) = route { self.downloads.download(self.albumSongs(id)) }
            },
            canDownload: { self.collectionDownloads?.canDownloadCollection($0) ?? false },
            canRemoveDownload: { self.collectionDownloads?.canRemoveDownloadedCollection($0) ?? false },
            stopDownload: { route in
                if case .album(let id) = route, !CatalogRouteIdentity.isCatalogID(id) {
                    self.downloads.stop(self.albumSongs(id))
                } else {
                    self.collectionDownloads?.stopDownloadingCollection(route)
                }
            },
            downloads: downloads
        )
    }

    func favoriteRequiresAccount(_ song: LibrarySongItem) -> Bool {
        song.isOnline || song.displaySource.isCatalogGuest
    }

    private var songActions: SongMenuActions {
        SongMenuActions(
            downloads: downloads,
            play: { songs, index, source in self.player.requestPlay(songs, startingAt: index, from: source, givesFeedback: false) },
            playNext: { self.player.insertNext([$0]) },
            toggleFavorite: { self.songLibrary.setFavorite($0.id, !self.resolvingFavorite($0).isFavorite) },
            removeFromFavorites: { self.songLibrary.setFavorite($0.id, false) },
            togglePin: { self.songLibrary.togglePin($0.id) },
            addToPlaylist: { song in
                self.playlistLibrary.pendingAddition = .init(songs: [song])
            },
            playLater: { self.player.appendLater([$0]) },
            delete: { song in
                self.songLibrary.delete(song.id)
                self.removeDeletedSongReferences([song])
            },
            playbackSource: { self.player.isPlaying ? self.player.sourceTitle : nil },
            albumPreview: songAlbumPreview,
            openAlbum: { song, open in
                if let albumID = song.onlineAlbumID, albumID > 0 { open(.album(song.albumID)) }
                else if self.songLibrary.albumIndex.itemsByID[song.albumID] != nil { open(.album(song.albumID)) }
                else if song.isOnline || song.displaySource.isCatalogGuest { self.catalog.openSongAlbum?(song, open) }
                else if !LibraryMetadataPlaceholder.isMissing(song.album) { open(.album(song.albumID)) }
            },
            openArtist: { song, open in
                if let ref = song.artistReferences.first(where: { (CatalogRouteIdentity.parseArtistID($0.id) ?? 0) > 0 }) { open(.artist(ref.id)) }
                else if song.isOnline || song.displaySource.isCatalogGuest {
                    guard NeteaseSongPayload.realText(song.artist) != nil else { return }
                    self.catalog.openSongArtist?(song, nil, open)
                }
                else if let route = self.localArtistRoutes(for: song).first?.route { open(route) }
            },
            notify: { self.toasts.show($0) },
            isAsynchronousFavorite: favoriteRequiresAccount,
            playSimilar: { self.playSimilarSongs(for: $0) },
            supportsSimilarSongs: { self.supportsSimilarSongs(for: $0) }
        )
    }

    private func removeDeletedSongReferences(_ songs: [LibrarySongItem]) {
        let local = Set(songs.filter { !favoriteRequiresAccount($0) }.map(\.id))
        playlistLibrary.removeSongsEverywhere(Set(songs.map(\.id)), removingLocalAnchors: local)
    }

    func songActions(for route: LibraryRoute) -> SongMenuActions {
        var actions = songActions
        actions.play = { songs, index, source in
            self.player.requestPlay(songs, startingAt: index, from: source, collection: self.playbackCollection(route), givesFeedback: false)
        }
        actions.playAfterPreparation = actions.play
        switch route {
        case .downloadedAlbum, .downloadedPlaylist, .downloadedCategory(.songs), .downloadedArtist:
            actions.openAlbum = { song, open in
                guard self.downloadedAlbumDetail(song.albumID) != nil else { return }
                open(.downloadedAlbum(song.albumID))
            }
            actions.openArtist = { song, open in
                if let artist = self.downloadedArtists.first(where: { entry in entry.songs.contains { $0.id == song.id } }) {
                    open(.downloadedArtist(artist.id))
                }
            }
            actions.albumPreview = { _, route in
                guard case .downloadedAlbum(let id) = route, let detail = self.downloadedAlbumDetail(id) else { return nil }
                return LibraryNavigationPreview(route: route, ownerID: nil, title: detail.title, subtitle: detail.subtitle,
                                                artwork: detail.artwork, albumBackdrop: detail.albumBackdrop)
            }
        default: break
        }
        return actions
    }

    var app: some View {
        let playableOffline = player.hasOfflineCurrentSong || (player.hasCurrent && !player.current.isOnline)
        let showRestoredTrack = runtime.isInitialPresentationReady && (runtime.isInitialPlaybackReady || playableOffline)
        return AppShell(library: { [self] in
            LocalLibraryHome(container: self)
        }, detailDestination: { AnyView(LocalDestination(container: self, route: $0)) }, nowPlaying: player, playlistLibrary: playlistLibrary, toasts: toasts,
           referencePlayer: referencePlayer, referenceLibrary: referenceLibrary, makePlayerActions: playerActions,
           isInitialContentReady: showRestoredTrack, libraryRuntime: runtime, libraryPath: launchPath,
           isPlayerPresented: ["nowplaying", "paused", "queue"].contains(launchPage),
           playlistEditorSongs: { self.allSongs },
           artistsSplit: { bridge in
               let state = ArtistsSplitSelectionModel()
               return (
                   primary: AnyView(LocalArtistsSplitPrimary(container: self, state: state, navigation: bridge)),
                   secondary: AnyView(LocalArtistsSplitSecondary(container: self, state: state))
               )
           })
        .environment(\.frontAMPlaylistEditorInitialText, playlistEditorInitialText)
        .environment(\.libraryDownloads, downloads)
        .environment(\.collectionMenuActions, menuActions)
        .environment(\.songMenuActions, songActions)
        .environment(\.songRowPlayback, player)
        .environment(\.musicPickerSource, musicPickerSource)
    }

    private var playlistEditorInitialText: (title: String, description: String)? {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "-mockDescription"), index + 1 < arguments.count {
            return ("2", arguments[index + 1])
        }
        #endif
        return nil
    }

    func playSongs(_ songs: [LibrarySongItem], shuffled: Bool) {
        player.requestPlay(songs, from: "歌曲", shuffled: shuffled)
    }

    func playAlbums(_ ids: [String], shuffled: Bool) {
        let singleCollection = ids.count == 1 ? playbackCollection(.album(ids[0])) : nil
        if LibraryNetworkAccess.isOffline, ids.contains(where: CatalogRouteIdentity.isCatalogID) {
            let albums = Set(ids)
            let tracks = songs.filter { albums.contains($0.albumID) }.sorted(by: LibrarySongItem.albumOrder)
            guard !tracks.isEmpty else { _ = LibraryNetworkAccess.allowOnlineAction(); return }
            player.requestPlay(tracks, from: singleCollection?.title ?? "专辑", shuffled: shuffled, collection: singleCollection)
            return
        }
        if ids.contains(where: CatalogRouteIdentity.isCatalogID) {
            LibraryHaptics.impact()
            Task {
                do {
                    var songs: [LibrarySongItem] = []
                    for id in ids {
                        if CatalogRouteIdentity.isCatalogID(id), let load = catalog.loadAlbumSongs { songs += try await load(id) }
                        else { songs += albumDetail(id)?.songs ?? [] }
                    }
                    player.requestPlay(songs, from: singleCollection?.title ?? "专辑", shuffled: shuffled, collection: singleCollection, givesFeedback: false)
                } catch is CancellationError { } catch { toasts.show(.error(error.localizedDescription)) }
            }
            return
        }
        let tracks = ids.flatMap { albumDetail($0)?.songs ?? [] }
        player.requestPlay(tracks, from: singleCollection?.title ?? "专辑", shuffled: shuffled, collection: singleCollection)
    }

    @ViewBuilder fileprivate func destination(_ route: LibraryRoute) -> some View {
        switch route {
        case .category(.downloaded):
            DownloadedLibraryView(albums: downloadedAlbumRows, storageError: downloads.storageRestoreError,
                                  retryStorage: downloads.canRetryStorageRestore ? { Task { await self.downloads.retryStorageRestore() } } : nil)
                .libraryRootAccountButton()
                .libraryRootLargeTitle()
                .environment(\.collectionMenuActions, downloadedMenuActions)
        case .downloadedCategory(.songs):
            SongsListView(songs: downloadedSongs, downloadedOnly: true, playAll: playSongs)
                .environment(\.songMenuActions, songActions(for: route))
        case .downloadedCategory(.albums):
            AlbumsGridView(albums: downloadedAlbumRows, downloadedOnly: true, playAll: { ids, shuffled in
                let tracks = self.downloadedAlbumSongs(ids)
                self.player.requestPlay(tracks, from: "专辑", shuffled: shuffled)
            })
            .environment(\.collectionMenuActions, downloadedMenuActions)
        case .downloadedCategory(.artists):
            ArtistsListView(artists: downloadedArtists, downloadedOnly: true)
        case .downloadedCategory(.playlists):
            PlaylistsListView(library: playlistLibrary, downloadedItems: downloadedPlaylists)
                .environment(\.collectionMenuActions, downloadedMenuActions)
        case .downloadedAlbum(let id):
            if let detail = downloadedAlbumDetail(id) {
                CollectionDetailView(detail: detail)
                    .environment(\.collectionMenuActions, downloadedMenuActions)
            } else { ContentUnavailableView("专辑已不可用", systemImage: "square.stack") }
        case .downloadedPlaylist(let id):
            let tracks = downloadedPlaylistSongs(id)
            RadarPlaylistDetailScope(
                playlistID: id,
                library: playlistLibrary,
                fallbackTheme: nil,
                disabled: false
            ) {
                PlaylistDetailView(playlistID: id, library: self.playlistLibrary, songs: [],
                                   loadsOnlineDetailOnAppearance: false, downloadedTracks: tracks)
                    .environment(\.collectionMenuActions, self.downloadedMenuActions)
            }
        case .downloadedArtist(let id):
            if let artist = downloadedArtists.first(where: { $0.id == id }) {
                LibraryArtistDetailView(artist: artist, beginPlay: { shuffled in
                    self.player.requestPlay(artist.songs, from: artist.name, shuffled: shuffled)
                    return nil
                }, downloadedOnly: true)
                    .environment(\.collectionMenuActions, downloadedMenuActions)
            } else { ContentUnavailableView("艺人已不可用", systemImage: "music.microphone") }
        case .downloadedCategory(.downloaded): EmptyView()
        case .category(.songs): SongsListView(songs: librarySongs, playAll: playSongs)
        case .category(.albums): AlbumsGridView(albums: albums.map(withPinState), playAll: playAlbums)
        case .category(.artists): ArtistsListView(artists: libraryArtists)
        case .category(.playlists): PlaylistsListView(library: playlistLibrary)
        case .playlistFolder(let id): PlaylistsListView(library: playlistLibrary, folderID: id)
        case .album(let id): albumDetail(id).map { CollectionDetailView(detail: $0) }
        case .libraryArtist(let id):
            if let artist = libraryArtist(id) {
                LibraryArtistDetailView(artist: artist, beginPlay: { self.playLibraryArtist(id, shuffled: $0) },
                    isCatalogAlbum: { CatalogRouteIdentity.parseAlbumID($0) != nil })
            } else {
                ContentUnavailableView("艺人已不可用", systemImage: "music.microphone")
            }
        case .libraryArtistAlbum(let artist, let id):
            if let detail = libraryArtistAlbum(artist, albumID: id) {
                CollectionDetailView(detail: detail)
            } else {
                ContentUnavailableView("专辑已不可用", systemImage: "square.stack")
            }
        case .playlist(let id):
            if id == "favorites" { LocalFavoritesDetail(container: self) }
            else {
                RadarPlaylistDetailScope(
                    playlistID: id,
                    library: playlistLibrary,
                    fallbackTheme: nil,
                    disabled: false
                ) {
                    PlaylistDetailView(playlistID: id, library: self.playlistLibrary, songs: [], availableSongs: { self.allSongs },
                                       prepareAddition: { present in
                        self.withCollection(.playlist(id)) { present($0.songs) }
                    })
                }
            }
        case .artist, .artistSection, .searchCategory: EmptyView()
        }
    }

    var launchPage: String? {
        #if DEBUG
        return Self.parseMockPageArgument(ProcessInfo.processInfo.arguments)
        #else
        return nil
        #endif
    }

    static func parseMockPageArgument(_ arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: "-mockPage"), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    private var launchPath: [LibraryRoute] {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let index = args.firstIndex(of: "-catalogArtist"), args.indices.contains(index + 1), Int64(args[index + 1]) != nil {
            return [.artist(CatalogRouteIdentity.artistID(args[index + 1]))]
        }
        guard let page = launchPage else { return [] }
        let pages: [String: [LibraryRoute]] = [
            "downloaded": [.category(.downloaded)],
            "songs": [.category(.songs)], "albums": [.category(.albums)], "artists": [.category(.artists)],
            "playlists": [.category(.playlists)], "album": [.category(.albums), .album("-斩断-")],
            "album-light": [.category(.albums), .album("月光入侵计划")],
            "album-night": [.category(.albums), .album("夜语花")],
            "playlist": [.category(.playlists), .playlist("test")],
            "favorites": [.category(.playlists), .playlist("favorites")],
            "folder": [.category(.playlists), .playlistFolder("111")],
        ]
        return pages[page] ?? []
        #else
        return []
        #endif
    }
}

struct LocalLibraryHome: View {
    var container: AppContainer = .shared
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    var body: some View {
        LibraryStartupContent(runtime: container.runtime) {
            LibraryHomeView(pinned: container.pinned, recentlyAdded: container.recentlyAdded,
                            playlistLibrary: container.playlistLibrary,
                            reorderPinned: container.reorderPinned,
                            playSong: container.playLibrarySong,
                            songForMenu: container.songForMenu)
                #if DEBUG
                .navigationDiagnostics("library")
                #endif
                .alert("资料库状态", isPresented: Binding(
                    get: { container.runtime.pendingStatus != nil },
                    set: { if !$0 { container.runtime.acknowledgeStatus() } }
                ), presenting: container.runtime.pendingStatus) { _ in
                    Button("好", role: .cancel) {}
                } message: { status in
                    Text(status)
                }
                .safeAreaInset(edge: .bottom) {
                    if let error = container.playlistLibrary.persistenceError {
                        LibraryStatusMessage(message: error, title: "保存状态", isError: true)
                            .padding(.bottom, horizontalSizeClass == .regular && UIDevice.current.userInterfaceIdiom == .pad ? 90 : 0)
                    }
                }
        }
    }
}

private struct LocalArtistsSplitPrimary: View {
    var container: AppContainer
    let state: ArtistsSplitSelectionModel
    weak var navigation: LibraryDetailNavigation?

    var body: some View {
        ArtistsPrimaryListView(artists: container.libraryArtists, state: state) { _ in
            navigation?.popSecondaryToRoot(animated: false)
        }
    }
}

private struct LocalArtistsSplitSecondary: View {
    var container: AppContainer
    let state: ArtistsSplitSelectionModel

    var body: some View {
        ArtistsSecondaryDetailView(
            artists: container.libraryArtists,
            state: state,
            beginPlayArtist: { artist, shuffled in
                container.playLibraryArtist(artist.id, shuffled: shuffled)
            },
            isCatalogAlbum: { CatalogRouteIdentity.parseAlbumID($0) != nil }
        )
    }
}

private struct LocalDestination: View {
    var container: AppContainer = .shared
    let route: LibraryRoute
    @Environment(\.libraryZoomNamespace) private var zoomNamespace

    @ViewBuilder var body: some View {
        switch route {
        case .album, .playlist, .downloadedAlbum, .downloadedPlaylist, .downloadedArtist, .libraryArtistAlbum:
            container.destination(route)
                .environment(\.songMenuActions, container.songActions(for: route))
                #if DEBUG
                .navigationDiagnostics(route.diagnosticPage)
                #endif
                .libraryZoomTransition(route, in: zoomNamespace)
        default:
            container.destination(route)
                #if DEBUG
                .navigationDiagnostics(route.diagnosticPage)
                #endif
        }
    }
}

struct LocalFavoritesDetail: View {
    var container: AppContainer = .shared
    @Environment(NeteaseAccount.self) private var account

    private struct LoadRequest: Equatable {
        let revision: UUID
        let playlistID: Int64
    }

    private var loadRequest: LoadRequest? {
        guard account.hasRestored, let music = account.music, music.userID != nil,
              let favorites = music.playlists.first(where: \.isFavorites) else { return nil }
        return LoadRequest(revision: music.sessionRevision, playlistID: favorites.id)
    }

    private static let updatedRelativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "zh-Hans")
        formatter.dateTimeStyle = .named
        return formatter
    }()

    /// 取本地最近一次加星与网易云喜欢歌单更新时间中较新者;两者都没有时返回 nil。
    static func updatedCaption(local: Date?, online: Date?, now: Date = .now) -> String? {
        guard let latest = [local, online].compactMap({ $0 }).max() else { return nil }
        guard now.timeIntervalSince(latest) >= 3600 else { return "刚刚更新" }
        return updatedRelativeFormatter.localizedString(for: latest, relativeTo: now) + "更新"
    }

    private func headed(_ detail: CollectionDetail) -> CollectionDetail {
        var detail = detail
        detail.subtitle = account.profile?.nickname ?? "我"
        detail.caption = Self.updatedCaption(
            local: container.songLibrary.favoriteSongs.first?.favoriteAddedAt,
            online: account.music?.playlists.first(where: \.isFavorites)?.updateTime)
        return detail
    }

    var body: some View {
        if let detail = container.playlistDetail("favorites").map(headed) {
            let library = container.playlistLibrary
            let request = loadRequest
            let awaitingOnlineDetail = request.map { request in
                !library.hasReceivedPlaylistDetail(for: "favorites")
                    && account.music?.playlistErrors[request.playlistID] == nil
                    && account.music?.error == nil
            } ?? false
            let awaitingDetail = detail.songs.isEmpty
                && (!container.runtime.isInitialLibraryReady || awaitingOnlineDetail)
            let loadError = request.flatMap { account.music?.playlistErrors[$0.playlistID] }
                ?? (detail.songs.isEmpty ? account.music?.error : nil)
            CollectionDetailView(
                detail: detail,
                awaitingDetail: awaitingDetail,
                loadError: loadError,
                retry: loadError.map { _ in
                    {
                        Task {
                            if let request, let music = account.music, music.sessionRevision == request.revision {
                                await library.loadOnlinePlaylist(id: "favorites")
                            } else { await loadFavorites(force: true) }
                        }
                    }
                },
                hasMoreSongs: library.onlineHasMore.contains("favorites"),
                totalSongCount: library.onlineTrackCounts["favorites"],
                onReachedEnd: {
                    guard let request, container.playlistLibrary.onlineHasMore.contains("favorites"),
                          account.music?.playlistErrors[request.playlistID] == nil,
                          account.music?.loadingPlaylists.contains(request.playlistID) == false else { return }
                    Task { await container.playlistLibrary.loadMoreOnlinePlaylist(id: "favorites") }
                },
                onPrepareCompleteCollection: {
                    _ = await container.playlistLibrary.prepareCompleteCollection("favorites")
                }
            )
                .task(id: request) {
                    guard request != nil else { return }
                    await loadFavorites()
                }
                .refreshable { await loadFavorites(force: true) }
        }
    }

    private func loadFavorites(force: Bool = false) async {
        guard let music = account.music else { return }
        let revision = music.sessionRevision
        await music.loadFavoritesPreview(force: force)
        guard revision == music.sessionRevision, !Task.isCancelled else { return }
        let playlistError = music.playlists.first(where: \.isFavorites).flatMap { music.playlistErrors[$0.id] }
        if let message = playlistError ?? music.error { container.toasts.show(.error(message)) }
    }
}

extension PinnedOrderID {
    init?(route: LibraryRoute) {
        switch route {
        case .playlist(let id): self.init(kind: .playlist, id: id)
        case .album(let id): self.init(kind: .album, id: id)
        case .libraryArtist(let artist):
            let owner: String? = if case .catalog(_, let owner) = artist { owner } else { nil }
            self.init(kind: .artist, id: artist.itemID, ownerID: owner)
        default: return nil
        }
    }
}
