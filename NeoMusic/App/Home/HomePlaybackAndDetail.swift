import FrontAMCore
import FrontAMPages
import SwiftUI

extension HomeMusicIntegration {
    private func syncedPlaylistMetadata(for id: String, item: LibraryPlaylistItem) -> LibraryPlaylistItem {
        guard case .homePlaylist(let number) = PlaylistRouteIdentity(id) else { return item }
        var item = item
        if let owner {
            let retained = container.playlistLibrary.playlist(PlaylistRouteIdentity.accountID(owner: owner, playlistID: number))
            item.isFavorite = retained?.isFavorite ?? false
            item.isPinned = retained?.isPinned ?? false
        }
        item.isSubscribed = isPlaylistSubscribed(number)
        return item
    }

    func syncOpenCollectionStates() {
        for (id, value) in loaded {
            let updated = syncedPlaylistMetadata(for: id, item: value.item)
            guard updated != value.item else { continue }
            loaded[id]?.item = updated
            detailLibrary.setExternalCollection(item: updated, songs: detailLibrary.songs(in: id), error: detailLibrary.onlineErrors[id])
        }
    }

    func updateDetail(_ id: String, item: LibraryPlaylistItem, songs: [NeteaseMusicSong], clearError: Bool = false) {
        let item = syncedPlaylistMetadata(for: id, item: item)
        detailLibrary.setExternalCollection(item: item, songs: songs.map(mapSong), error: clearError ? nil : detailLibrary.onlineErrors[id])
    }

    func applyDetail(_ detail: NeteasePlaylistDetail, id: String, clearError: Bool) {
        let category = account.home?.officialPlaylistCategory(id: detail.playlist.id)
        let isChart = account.home?.isChartPlaylist(id: detail.playlist.id, playlist: detail.playlist) == true
            || detail.playlist.isOfficialChart
        let resolvedCoverURL = detail.displayArtworkURL(ownerID: account.home?.userID, isChart: isChart)
            ?? (isChart ? account.home?.chartFirstSongArtworkURL(id: detail.playlist.id, detail: detail) : nil)
        let preservesOriginalArtwork = preservesOriginalArtworkRouteIDs.contains(id)
        let matchedRadar = preservesOriginalArtwork
            ? nil
            : radarTheme(for: detail.playlist.id, title: detail.playlist.title, creator: detail.playlist.creator, category: category)
        let preservedCover: Artwork? = {
            guard !isChart, let preserved = preservedEntryArtwork[id] else { return nil }
            if let remote = preserved.remoteURL {
                return artwork(remote)
            }
            return preserved.artwork
        }()
        let cover = matchedRadar.map(RadarPlaylistArtworkStore.cardArtwork(for:))
            ?? preservedCover
            ?? artwork(resolvedCoverURL)
        let rawDisplayTitle = NeteasePlaylistTitle.display(detail.playlist.title, creator: detail.playlist.creator, category: category)
        let title: String
        if let matchedRadar, !rawDisplayTitle.contains("雷达") {
            if let feedTitle = feedRadarDisplayTitle(for: detail.playlist.id) {
                title = feedTitle
            } else if [.nostalgiaRadar, .privateRadar, .newSongRadar, .timeRadar, .treasureRadar,
                       .fanRadar, .mysteryRadar, .hotRadar, .vipRadar, .mandopopRadar,
                       .westernRadar, .jpopRadar, .kpopRadar].contains(matchedRadar) {
                title = matchedRadar.defaultHeroTitle
            } else {
                title = rawDisplayTitle
            }
        } else {
            title = rawDisplayTitle
        }
        var item = LibraryPlaylistItem(id: id, title: title, artwork: cover, sourceOwnerID: owner, subtitle: NeteaseBrandText.display(detail.playlist.creator))
        item.description = NeteaseBrandText.display(detail.playlist.description ?? "")
        item.updatedAt = detail.playlist.updateTime
        item.isReadOnlyContent = true
        loaded[id] = LoadedCollection(item: item, songs: detail.songs)
        detailLibrary.setPlaylistDetailReceived(detail.hasInitialPage, for: id)
        detailLibrary.setOnlineHasMore(id, !detail.isComplete, totalCount: detail.orderedTrackIDs.count)
        updateDetail(id, item: item, songs: detail.songs, clearError: clearError)
    }

    private func applyStyleDailySnapshot(_ snapshot: NeteaseStyleDailySnapshot, id: String) {
        let cover = snapshot.songs.first?.artworkURL.map { artwork($0) }
            ?? detailLibrary.playlist(id)?.artwork ?? .playlist
        let subtitle = snapshot.activeTagLabel.isEmpty ? snapshot.date : snapshot.activeTagLabel
        var item = LibraryPlaylistItem(id: id, title: "风格推荐", artwork: cover, sourceOwnerID: owner, subtitle: subtitle)
        item.isReadOnlyContent = true
        detailLibrary.setPlaylistDetailReceived(true, for: id)
        loaded[id] = LoadedCollection(item: item, songs: snapshot.songs)
        updateDetail(id, item: item, songs: snapshot.songs, clearError: true)
    }

    func switchStyleDailyTag(_ tag: NeteaseStyleTag, routeID: String) {
        guard let home = account.home, home.userID == effectiveOwnerID else { return }
        guard LibraryNetworkAccess.allowOnlineAction() else { return }
        LibraryHaptics.lightImpact()
        let revision = home.sessionRevision
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let snapshot = try await home.selectStyleDailyTag(tag)
                guard home.sessionRevision == revision, self.owner == self.effectiveOwnerID.map(String.init) else { return }
                self.applyStyleDailySnapshot(snapshot, id: routeID)
                self.publishQuickActions()
                self.syncCachedSongs(home.cachedSongs, home: home, preferAsync: false)
            } catch is CancellationError {
            } catch {
                guard home.sessionRevision == revision else { return }
                self.container.toasts.show(.error(error.localizedDescription))
            }
        }
    }

    private func restoreCachedDetail(_ id: String) {
        guard let home = account.home, home.userID == effectiveOwnerID,
              owner == effectiveOwnerID.map(String.init) else { return }
        switch PlaylistRouteIdentity(id) {
        case .homePlaylist(let number):
            guard let detail = home.cachedDetail(id: number) else { return }
            applyDetail(detail, id: id, clearError: false)
        case .styleDaily(let styleOwner) where styleOwner == owner:
            guard let snapshot = home.currentStyleDailySnapshot, !snapshot.songs.isEmpty else { return }
            applyStyleDailySnapshot(snapshot, id: id)
        default:
            return
        }
    }

    func load(_ id: String, complete: Bool = false, loadMore: Bool = false, force: Bool = false) async throws {
        guard let home = account.home, let session = detailLoadSession else { throw CancellationError() }
        restoreCachedDetail(id)
        do {
            switch PlaylistRouteIdentity(id) {
            case .homePlaylist(let number):
                let detail: NeteasePlaylistDetail
                if complete { detail = try await home.completeDetail(id: number) }
                else if loadMore { detail = try await home.loadMoreDetail(id: number) }
                else { detail = try await home.detail(id: number, force: force) }
                guard !Task.isCancelled, detailLoadSession == session else { throw CancellationError() }
                applyDetail(detail, id: id, clearError: true)
            case .daily(let dailyOwner, let date) where dailyOwner == owner:
                guard let snapshot = try await home.loadDailySnapshot(id: date) else {
                    throw NeteaseAccountError.invalidResponse
                }
                guard !Task.isCancelled, detailLoadSession == session else { throw CancellationError() }
                let cover = snapshot.songs.first?.artworkURL.map { artwork($0) }
                    ?? detailLibrary.playlist(id)?.artwork ?? .playlist
                var item = LibraryPlaylistItem(id: id, title: "每日推荐", artwork: cover, sourceOwnerID: owner, subtitle: snapshot.date)
                item.isReadOnlyContent = true
                detailLibrary.setPlaylistDetailReceived(true, for: id)
                loaded[id] = LoadedCollection(item: item, songs: snapshot.songs)
                updateDetail(id, item: item, songs: snapshot.songs, clearError: true)
            case .styleDaily(let styleOwner) where styleOwner == owner:
                let snapshot = try await home.loadStyleDailySnapshot(force: force)
                guard !Task.isCancelled, detailLoadSession == session else { throw CancellationError() }
                applyStyleDailySnapshot(snapshot, id: id)
            default:
                throw NeteaseAccountError.invalidResponse
            }
            syncCachedSongs(home.cachedSongs, home: home, preferAsync: false)
        } catch {
            guard !Task.isCancelled, detailLoadSession == session else { throw CancellationError() }
            if !(error is CancellationError), let item = detailLibrary.playlist(id) {
                detailLibrary.setExternalCollection(item: item, songs: detailLibrary.songs(in: id), error: error.localizedDescription)
            }
            throw error
        }
    }

    fileprivate var detailLoadSession: UUID? {
        guard !account.isLoggingOut, let home = account.home, home.isReady,
              home.userID == effectiveOwnerID, owner == effectiveOwnerID.map(String.init) else { return nil }
        return home.sessionRevision
    }

    fileprivate func canOpenDetail(_ id: String) -> Bool {
        switch PlaylistRouteIdentity(id) {
        case .daily(let snapshotOwner, _), .styleDaily(let snapshotOwner):
            return snapshotOwner == effectiveOwnerID.map(String.init)
        default:
            return true
        }
    }

    private var profileByline: String {
        guard let name = account.profile?.nickname.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else { return "NeoMusic" }
        return "\(name) 的 NeoMusic"
    }

    func destination(for route: LibraryRoute) -> AnyView? {
        guard case .playlist(let id) = route else { return nil }
        let routeIdentity = PlaylistRouteIdentity(id)
        guard routeIdentity.isHomeRoute else { return nil }
        var placeholder = LibraryPlaylistItem(id: id, title: {
            if case .daily = routeIdentity { return "每日推荐" }
            if case .styleDaily = routeIdentity { return "风格推荐" }
            return "播放列表"
        }(), artwork: .playlist)
        placeholder.isReadOnlyContent = true
        if case .homePlaylist(let number) = routeIdentity {
            placeholder.isSubscribed = isPlaylistSubscribed(number)
        }
        if detailLibrary.playlist(id) == nil { detailLibrary.setExternalCollection(item: placeholder, songs: []) }
        restoreCachedDetail(id)
        detailLibrary.unsubscribeOnlinePlaylist = { [weak self] targetID in
            self?.changeCollection(targetID, subscribed: false)
        }
        let container = container
        var actions = ExternalPlaylistActions(addSongs: { [weak self] in
            guard let self else { return }
            self.withCollectionSongs(id) { songs in
                container.playlistLibrary.pendingAddition = .init(songs: songs)
            }
        })
        if case .homePlaylist = routeIdentity {
            actions.toggleFavorite = { [weak self] in self?.retain(id, action: .favorite) }
            actions.togglePin = { [weak self] in self?.retain(id, action: .pin) }
            actions.moveToFolder = { [weak self] in self?.retain(id, action: .folder) }
            actions.collect = { [weak self] in self?.changeCollection(id, subscribed: true) }
        }
        var collection = container.menuActions
        collection.defersQueueNotice = true
        collection.play = { [weak self] _, shuffled in self?.requestPlayback(id, selection: .collection(shuffled: shuffled)) }
        collection.playNext = { [weak self] _ in self?.withCollectionSongs(id) { [weak self] in self?.player.insertNext($0); container.toasts.show(.playingNext) } }
        collection.playLater = { [weak self] _ in self?.withCollectionSongs(id) { [weak self] in self?.player.appendLater($0); container.toasts.show(.addedToQueue) } }
        let featuredByline: String? = if case .daily = routeIdentity { profileByline } else { nil }
        let fallbackRadarTheme: RadarPlaylistTheme?
        let fallbackRadarCreator: String?
        let fallbackRadarUpdateFrequency: String?
        let fallbackMemoryDescriptor: NeteaseMemoryPlaylist.Descriptor?
        let preservesOriginalArtwork = preservesOriginalArtworkRouteIDs.contains(id)
        if case .homePlaylist(let number) = routeIdentity {
            let cached = account.home?.cachedDetail(id: number)
            fallbackRadarTheme = preservesOriginalArtwork ? nil : radarTheme(for: number)
            fallbackRadarCreator = cached?.playlist.creator
            fallbackRadarUpdateFrequency = cached?.playlist.updateFrequency
            if fallbackRadarTheme == nil, let home = account.home {
                let memoryResource = home.memoryResource(id: number)
                fallbackMemoryDescriptor = NeteaseMemoryPlaylist.parseDescriptor(
                    rawTitle: cached?.playlist.title ?? memoryResource?.title ?? "",
                    creator: cached?.playlist.creator ?? "",
                    blockCode: memoryResource != nil ? NeteaseMemoryPlaylist.blockCode : nil,
                    meta: memoryResource?.memoryMeta,
                    description: cached?.playlist.description,
                    updateFrequency: cached?.playlist.updateFrequency,
                    artistsFallback: home.memoryArtistNames(playlistID: number)
                )
            } else {
                fallbackMemoryDescriptor = nil
            }
        } else {
            fallbackRadarTheme = nil
            fallbackRadarCreator = nil
            fallbackRadarUpdateFrequency = nil
            fallbackMemoryDescriptor = nil
        }
        let isDaily = if case .daily = routeIdentity { true } else { false }
        let isStyleDaily = if case .styleDaily = routeIdentity { true } else { false }
        let resolvedSongActions = songActions(forPlaylist: id)
        if isStyleDaily {
            return AnyView(StyleDailyDetailScope(
                routeID: id,
                byline: profileByline,
                account: account,
                paletteState: ribbonPaletteState,
                onSelectTag: { [weak self] tag in self?.switchStyleDailyTag(tag, routeID: id) }
            ) {
                HomeCollectionDetailView(playlistID: id, library: self.detailLibrary, actions: actions, loadsOnlineDetailOnAppearance: false)
                    .modifier(HomeCollectionLifecycle(id: id, integration: self))
                    .environment(\.collectionMenuActions, collection)
                    .environment(\.songMenuActions, resolvedSongActions)
            })
        }
        return AnyView(RadarPlaylistDetailScope(
            playlistID: id,
            library: detailLibrary,
            fallbackTheme: fallbackRadarTheme,
            fallbackMemory: fallbackMemoryDescriptor,
            nickname: account.profile?.nickname,
            fallbackCreator: fallbackRadarCreator,
            fallbackUpdateFrequency: fallbackRadarUpdateFrequency,
            disabled: isDaily,
            preservesOriginalArtwork: preservesOriginalArtwork
        ) {
            DailyDetailPaletteScope(isDaily: isDaily, paletteState: self.ribbonPaletteState) {
                HomeCollectionDetailView(playlistID: id, library: self.detailLibrary, actions: actions, loadsOnlineDetailOnAppearance: false)
                    .environment(\.isHotChartDetail, false)
                    .environment(\.dailyRecommendationByline, featuredByline)
                    .modifier(HomeCollectionLifecycle(id: id, integration: self))
                    .environment(\.collectionMenuActions, collection).environment(\.songMenuActions, resolvedSongActions)
            }
        })
    }

    func homeFeedSongActions() -> SongMenuActions {
        let container = container
        var songs = container.onlineSongActions(for: .category(.songs), account: account, player: player) { [weak self] in
            self?.showsLogin = true
        }
        songs.addToPlaylist = { [weak self] song in
            guard self?.owner != nil else { self?.showsLogin = true; return }
            container.playlistLibrary.pendingAddition = .init(songs: [song])
        }
        songs.isAsynchronousFavorite = { _ in true }
        songs.toggleFavorite = { [weak self] song in
            guard let self else { return }
            setOnlineLiked(song, liked: !container.resolvingFavorite(song).isFavorite)
        }
        songs.removeFromFavorites = { [weak self] song in
            self?.setOnlineLiked(song, liked: false)
        }
        songs.playSimilar = { [weak self] song in
            self?.playSimilarSongs(for: song)
        }
        songs.supportsSimilarSongs = { [weak self] song in
            self?.onlineSongIDForSimilar(song) != nil
        }
        return songs
    }

    func songActions(forPlaylist id: String) -> SongMenuActions {
        let container = container
        var songs = container.onlineSongActions(for: .playlist(id), account: account, player: player) { [weak self] in
            self?.showsLogin = true
        }
        songs.play = { [weak self] list, index, title in self?.requestRowPlayback(id, list: list, index: index, title: title) }
        songs.playAfterPreparation = songs.play
        songs.addToPlaylist = { [weak self] song in guard self?.owner != nil else { self?.showsLogin = true; return }; container.playlistLibrary.pendingAddition = .init(songs: [song]) }
        songs.isAsynchronousFavorite = { _ in true }
        songs.toggleFavorite = { [weak self] song in
            guard let self else { return }
            setOnlineLiked(song, liked: !container.resolvingFavorite(song).isFavorite)
        }
        songs.removeFromFavorites = { [weak self] song in self?.setOnlineLiked(song, liked: false) }
        songs.playSimilar = { [weak self] song in
            self?.playSimilarSongs(for: song)
        }
        songs.supportsSimilarSongs = { [weak self] song in
            self?.onlineSongIDForSimilar(song) != nil
        }
        return songs
    }

    private func setOnlineLiked(_ song: LibrarySongItem, liked: Bool) {
        guard let owner,
              let number = song.onlineSongID ?? container.catalog.downloadedOnlineSongID?(song.id) else {
            if LibraryNetworkAccess.allowOnlineAction() { showsLogin = true }
            return
        }
        guard song.onlineOwnerID == nil || song.onlineOwnerID == owner else {
            if LibraryNetworkAccess.allowOnlineAction() { container.toasts.show(.error("请登录原网易云账号后重试")) }
            return
        }
        guard let music = account.music, account.restoredPlaybackIdentity == .signedIn(owner) else {
            if LibraryNetworkAccess.allowOnlineAction() { container.toasts.show(.error("账户资料正在恢复，请稍后重试。")) }
            return
        }
        OnlineFavoriteAction.perform(music: music, revision: music.sessionRevision, songID: number,
            liked: liked, toasts: container.toasts, isCurrent: { [self] in
                self.owner == owner && account.restoredPlaybackIdentity == .signedIn(owner)
            })
    }

    func withCollectionSongs(_ id: String, action: @escaping @MainActor ([LibrarySongItem]) -> Void) {
        guard let home = account.home, home.userID == effectiveOwnerID,
              owner == home.userID.map(String.init), !account.isLoggingOut else {
            if LibraryNetworkAccess.allowOnlineAction() { showsLogin = true }
            return
        }
        let songs = detailLibrary.songs(in: id)
        if owner != nil, detailLibrary.hasReceivedPlaylistDetail(for: id), !detailLibrary.onlineHasMore.contains(id) {
            if !songs.isEmpty { action(songs) }
            return
        }
        if LibraryNetworkAccess.isOffline {
            let available = songs.compactMap { song -> LibrarySongItem? in
                if let local = container.downloadedSong(for: song) { return local }
                return owner != nil && player.canPlayOffline(song) ? song : nil
            }
            if available.isEmpty { _ = LibraryNetworkAccess.allowOnlineAction() }
            else { action(available) }
            return
        }
        guard let owner else { showsLogin = true; return }
        let revision = home.sessionRevision
        Task { [weak self] in
            guard let self, home.sessionRevision == revision, self.owner == owner else { return }
            do {
                try await self.load(id, complete: true)
                guard !Task.isCancelled, home.sessionRevision == revision, self.owner == owner,
                      self.effectiveOwnerID.map(String.init) == owner else { return }
                let songs = self.detailLibrary.songs(in: id)
                if !songs.isEmpty { action(songs) }
            } catch is CancellationError {} catch {
                guard !Task.isCancelled, home.sessionRevision == revision, self.owner == owner else { return }
                container.toasts.show(.error(error.localizedDescription))
            }
        }
    }

    private func isPlaylistSubscribed(_ id: Int64) -> Bool {
        guard let owner, account.music?.userID.map(String.init) == owner else { return false }
        return account.music?.playlists.contains { $0.id == id && $0.isSubscribed == true } == true
    }

    func syncCollectedPlaylists() {
        syncOpenCollectionStates()
    }

    func changeCollection(_ id: String, subscribed: Bool) {
        guard owner != nil,
              OnlineLibraryIntegration.changePlaylistSubscription(
                  id,
                  subscribed: subscribed,
                  account: account,
                  container: container,
                  onSubscribedChanged: { [weak self] in self?.syncCollectedPlaylists() }
              ) else {
            if LibraryNetworkAccess.allowOnlineAction() { showsLogin = true }
            return
        }
    }

    private enum RetainAction { case favorite, pin, folder }
    private func retain(_ id: String, action: RetainAction) {
        guard let owner, case .homePlaylist(let number) = PlaylistRouteIdentity(id) else {
            if action == .folder || LibraryNetworkAccess.allowOnlineAction() { showsLogin = true }
            return
        }
        guard let home = account.home, home.userID.map(String.init) == owner,
              effectiveOwnerID.map(String.init) == owner, account.music?.userID.map(String.init) == owner else {
            if LibraryNetworkAccess.allowOnlineAction() { container.toasts.show(.error("账户资料正在恢复，请稍后重试。")) }
            return
        }
        let cached = home.cachedDetail(id: number)
        let checkDisk = action != .folder && cached == nil && LibraryNetworkAccess.isOffline
        if action != .folder, !checkDisk {
            guard cached?.isComplete == true || LibraryNetworkAccess.allowOnlineAction() else { return }
            LibraryHaptics.success()
        }
        Task { [weak self] in
            guard let self, self.owner == owner, self.effectiveOwnerID.map(String.init) == owner,
                  home.userID.map(String.init) == owner, self.account.music?.userID.map(String.init) == owner else { return }
            do {
                if checkDisk {
                    let detail = try await home.restoreCachedDetail(id: number)
                    guard self.owner == owner, home.userID.map(String.init) == owner else { return }
                    guard detail?.isComplete == true || LibraryNetworkAccess.allowOnlineAction() else { return }
                    LibraryHaptics.success()
                }
                try await self.load(id, complete: true)
                guard self.owner == owner, self.effectiveOwnerID.map(String.init) == owner, let detail = self.detailLibrary.playlist(id) else { return }
                let stableID = PlaylistRouteIdentity.accountID(owner: owner, playlistID: number)
                var item = container.playlistLibrary.playlist(stableID) ?? LibraryPlaylistItem(id: stableID, title: detail.title, artwork: detail.artwork, sourceOwnerID: owner, subtitle: detail.subtitle)
                item.sourceOwnerID = owner
                container.playlistLibrary.retainOnlinePlaylist(item, songs: self.detailLibrary.songs(in: id))
                withAnimation {
                    switch action {
                    case .favorite: container.playlistLibrary.toggleFavorite(stableID)
                    case .pin: container.playlistLibrary.togglePin(stableID)
                    case .folder: container.playlistLibrary.pendingMove = container.playlistLibrary.playlist(stableID)
                    }
                }
                if let retained = container.playlistLibrary.playlist(stableID) {
                    if var value = self.loaded[id] {
                        value.item.isFavorite = retained.isFavorite; value.item.isPinned = retained.isPinned
                        self.loaded[id] = value; self.updateDetail(id, item: value.item, songs: value.songs)
                    }
                    switch action {
                    case .favorite:
                        container.toasts.show(retained.isFavorite ? .favorited : .unfavorited)
                    case .pin:
                        container.toasts.show(retained.isPinned ? .pinned : .unpinned)
                    case .folder: break
                    }
                }
            } catch is CancellationError {} catch { container.toasts.show(.error(error.localizedDescription)) }
        }
    }

    func detailAppeared(_ id: String, pageID: UUID? = nil) {
        if activeRoute != nil, activeRoute != id || activePageID != pageID {
            if case .collection = pendingAction { cancelPendingPlayback() }
        }
        activeRoute = id
        activePageID = pageID
    }

    func detailDisappeared(_ id: String, pageID: UUID? = nil) {
        guard activeRoute == id, activePageID == pageID, !showsLogin else { return }
        activeRoute = nil
        activePageID = nil
        if case .collection = pendingAction { cancelPendingPlayback() }
    }

    func loginSucceeded() {
        showsLogin = false
        resumePendingActions()
    }

    func loginDismissed() {
        showsLogin = false
        cancelPendingNavigationActions()
    }

    func cancelPendingNavigationActions() {
        cancelPendingPlayback()
        model.quickActionRoute = nil
        model.quickActionPreview = nil
    }

    private func rowSongID(_ song: LibrarySongItem) -> Int64? {
        song.onlineSongID ?? DownloadMusicIntegration.guestDownloadSongID(song.id)
            ?? container.catalog.downloadedOnlineSongID?(song.id)
    }

    private func downloadedTrackForGuest(_ song: LibrarySongItem) -> LibrarySongItem? {
        guard let resolved = container.prepareSongForLibraryAction?(song), resolved.id != song.id else { return nil }
        return resolved
    }

    private func requestRowPlayback(_ id: String, list: [LibrarySongItem], index: Int, title: String) {
        guard list.indices.contains(index) else { return }
        if LibraryNetworkAccess.isOffline, owner == nil {
            cancelPendingNavigationActions()
            let available = list.enumerated().compactMap { entry in
                downloadedTrackForGuest(entry.element).map { (entry.offset, $0) }
            }
            guard let selected = available.firstIndex(where: { $0.0 == index }) else {
                _ = LibraryNetworkAccess.allowOnlineAction()
                return
            }
            player.requestPlay(available.map(\.1), startingAt: selected, from: title, givesFeedback: false)
            return
        }
        let identified = list.enumerated().compactMap { entry in
            rowSongID(entry.element).map { (entry.offset, $0) }
        }
        guard let selected = identified.firstIndex(where: { $0.0 == index }) else {
            container.toasts.show(.error("歌曲已不在当前播放列表，请重试"))
            return
        }
        requestPlayback(id, selection: .rows(songIDs: identified.map(\.1), selectedIndex: selected), givesFeedback: false)
    }

    private func requestPlayback(_ id: String, selection: Pending.Selection, givesFeedback: Bool = true) {
        cancelPendingPlayback()
        let request = Pending(route: id, pageID: activePageID, selection: selection)
        if LibraryNetworkAccess.isOffline {
            if owner == nil, case .collection(let shuffled) = selection {
                let songs = detailLibrary.songs(in: id).compactMap { downloadedTrackForGuest($0) }
                if !songs.isEmpty {
                    player.requestPlay(songs, from: detailLibrary.playlist(id)?.title ?? "播放列表", shuffled: shuffled, givesFeedback: givesFeedback)
                    return
                }
            }
            guard let owner, loaded[id] != nil else {
                _ = LibraryNetworkAccess.allowOnlineAction()
                return
            }
            playLoadedCollection(request, owner: owner, givesFeedback: givesFeedback)
            return
        }
        if givesFeedback { LibraryHaptics.impact() }
        pendingAction = .collection(request)
        if owner == nil {
            showsLogin = true
        } else if authenticatedOwnerID == nil {
            triggerRevalidationForPendingActionIfNeeded()
        } else {
            resumePendingPlayback()
        }
    }

    func cancelPendingPlayback() {
        playbackRevision = UUID()
        playbackTask?.cancel()
        playbackTask = nil
        pendingAction = nil
    }

    func resumePendingPlayback() {
        guard case .collection(let request) = pendingAction,
              let userID = authenticatedOwnerID,
              let session = detailLoadSession,
              activeRoute == request.route,
              activePageID == request.pageID else { return }
        let owner = String(userID)
        pendingAction = nil
        let revision = playbackRevision
        let token = player.playbackToken
        playbackTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.playbackRevision == revision { self.playbackTask = nil } }
            do {
                if LibraryNetworkAccess.isOffline {
                    guard self.loaded[request.route] != nil else { _ = LibraryNetworkAccess.allowOnlineAction(); return }
                } else if self.loaded[request.route] == nil || self.detailLibrary.onlineHasMore.contains(request.route) {
                    try await self.load(request.route, complete: true)
                }
                guard !Task.isCancelled, revision == self.playbackRevision, self.player.playbackToken == token, self.detailLoadSession == session,
                      self.authenticatedOwnerID == userID, self.activeRoute == request.route,
                      self.activePageID == request.pageID else { return }
                self.playLoadedCollection(request, owner: owner, givesFeedback: false)
            } catch is CancellationError {} catch {
                guard !Task.isCancelled, revision == self.playbackRevision, self.player.playbackToken == token, self.detailLoadSession == session else { return }
                container.toasts.show(.error(error.localizedDescription))
            }
        }
    }

    private func playLoadedCollection(_ request: Pending, owner: String, givesFeedback: Bool) {
        let list = detailLibrary.songs(in: request.route)
        let routeIdentity = PlaylistRouteIdentity(request.route)
        let daily: Bool
        let referenceID: String
        switch routeIdentity {
        case .daily(_, let date):
            daily = true
            referenceID = date
        case .styleDaily:
            daily = true
            referenceID = "style-\(account.home?.currentStyleDailySnapshot?.date ?? "today")"
        case .homePlaylist(let id):
            daily = false
            referenceID = String(id)
        default:
            daily = false
            referenceID = request.route.split(separator: ":").last.map(String.init) ?? request.route
        }
        let reference = PlaybackCollectionReference(kind: daily ? .daily : .onlinePlaylist, id: referenceID, ownerID: owner, title: detailLibrary.playlist(request.route)?.title ?? "播放列表")
        switch request.selection {
        case .rows(let songIDs, let selectedIndex):
            let tracksByID = Dictionary(list.compactMap { song in rowSongID(song).map { ($0, song) } },
                                        uniquingKeysWith: { first, _ in first })
            let resolved = songIDs.enumerated().compactMap { entry in
                tracksByID[entry.element].map { (entry.offset, $0) }
            }
            guard let index = resolved.firstIndex(where: { $0.0 == selectedIndex }) else {
                container.toasts.show(.error("歌曲已不在当前播放列表，请重试"))
                return
            }
            player.requestPlay(resolved.map(\.1), startingAt: index, from: reference.title, collection: reference, givesFeedback: givesFeedback)
        case .collection(let shuffled):
            player.requestPlay(list, from: reference.title, shuffled: shuffled, collection: reference, givesFeedback: givesFeedback)
        }
    }
}

private struct HomeCollectionLifecycle: ViewModifier {
    private struct LoadKey: Equatable {
        let route: String
        let session: UUID?
    }

    let id: String
    let integration: HomeMusicIntegration
    @State private var pageID = UUID()

    func body(content: Content) -> some View {
        if integration.canOpenDetail(id) {
            let session = integration.detailLoadSession
            content
                .task(id: LoadKey(route: id, session: session)) {
                    guard let session, integration.detailLoadSession == session else { return }
                    await integration.detailLibrary.loadOnlinePlaylist?(id)
                }
                .onAppear { integration.detailAppeared(id, pageID: pageID) }
                .onDisappear { integration.detailDisappeared(id, pageID: pageID) }
        } else {
            ContentUnavailableView("每日推荐已不可用", systemImage: "music.note.list",
                                   description: Text("请登录生成这份推荐的网易云账号后再试。"))
        }
    }
}

private struct DailyDetailPaletteScope<Content: View>: View {
    let isDaily: Bool
    let paletteState: HomeRibbonPaletteState
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .environment(\.dailyRecommendationPalette, isDaily ? paletteState.daily : nil)
    }
}

private struct StyleDailyDetailScope<Content: View>: View {
    let routeID: String
    let byline: String
    let account: NeteaseAccount
    let paletteState: HomeRibbonPaletteState
    let onSelectTag: (NeteaseStyleTag) -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        let home = account.home
        let tagLabel = home?.styleDailyTagLabel ?? ""
        let caption = tagLabel.isEmpty ? "今天更新" : "当前曲风：\(tagLabel) · 今天更新"
        let palette = paletteState.styleDaily
        let style = FeaturedPlaylistDetailStyle(
            byline: byline,
            updateCaption: caption,
            backdrop: palette.detailBackdrop,
            artistsBackground: palette.artistsBackground,
            headerArtwork: AnyView(EmptyView()),
            usesRelativeUpdateDate: false,
            allowsCollectAndDownload: false,
            featuredRibbonAction: .styleDailySongs,
            featuredRibbonPalette: palette,
            headerAccessory: AnyView(
                StyleDailyTagSwitcherMenu(
                    account: account,
                    onSelectTag: onSelectTag
                )
            )
        )
        content()
            .environment(\.featuredPlaylistDetailStyle, style)
    }
}

private struct StyleDailyTagSwitcherMenu: View {
    let account: NeteaseAccount
    let onSelectTag: (NeteaseStyleTag) -> Void

    private var activeTagIDs: Set<Int64> {
        Set((account.home?.currentStyleDailySnapshot?.activeTags ?? []).map(\.tagID))
    }

    var body: some View {
        let home = account.home
        let categories = home?.styleCategories ?? []
        let activeLabel = home?.styleDailyTagLabel ?? ""
        let isSwitching = home?.isSwitchingStyleTag == true
        let totalTags = categories.reduce(0) { $0 + $1.tags.count }
        let selectedIDs = activeTagIDs

        Group {
            if isSwitching {
                HStack(spacing: 7) {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                    Text(activeLabel.isEmpty ? "正在切换曲风…" : "正在切换…")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.white.opacity(0.18), in: Capsule())
                .overlay {
                    Capsule().strokeBorder(.white.opacity(0.24), lineWidth: 0.75)
                }
            } else {
                Menu {
                    if categories.isEmpty {
                        let fallbackTags = home?.currentStyleDailySnapshot?.activeTags ?? []
                        if fallbackTags.isEmpty {
                            Text("正在载入可选曲风…")
                        } else {
                            ForEach(fallbackTags) { tag in
                                Button {
                                    guard !selectedIDs.contains(tag.tagID) else { return }
                                    onSelectTag(tag)
                                } label: {
                                    Label(tag.tagName, systemImage: "checkmark")
                                }
                            }
                        }
                    } else if categories.count == 1 || totalTags <= 16 {
                        ForEach(categories) { category in
                            Section(category.categoryName) {
                                ForEach(category.tags) { tag in
                                    Button {
                                        guard !selectedIDs.contains(tag.tagID) else { return }
                                        onSelectTag(tag)
                                    } label: {
                                        if selectedIDs.contains(tag.tagID) {
                                            Label(tag.tagName, systemImage: "checkmark")
                                        } else {
                                            Text(tag.tagName)
                                        }
                                    }
                                }
                            }
                        }
                    } else {
                        ForEach(categories) { category in
                            let containsActive = category.tags.contains { selectedIDs.contains($0.tagID) }
                            Menu {
                                ForEach(category.tags) { tag in
                                    Button {
                                        guard !selectedIDs.contains(tag.tagID) else { return }
                                        onSelectTag(tag)
                                    } label: {
                                        if selectedIDs.contains(tag.tagID) {
                                            Label(tag.tagName, systemImage: "checkmark")
                                        } else {
                                            Text(tag.tagName)
                                        }
                                    }
                                }
                            } label: {
                                if containsActive {
                                    Label(category.categoryName, systemImage: "checkmark")
                                } else {
                                    Text(category.categoryName)
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.caption.weight(.semibold))
                        Text(activeLabel.isEmpty ? "切换曲风" : "切换曲风 · \(activeLabel)")
                            .font(.subheadline.weight(.semibold))
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2.weight(.bold))
                            .opacity(0.85)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.white.opacity(0.18), in: Capsule())
                    .overlay {
                        Capsule().strokeBorder(.white.opacity(0.24), lineWidth: 0.75)
                    }
                }
                .accessibilityLabel(activeLabel.isEmpty ? "切换风格推荐曲风" : "当前曲风 \(activeLabel)，轻点切换")
            }
        }
        .task {
            await account.home?.ensureStyleCategoriesLoaded()
        }
    }
}
