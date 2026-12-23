import FrontAMCore
import FrontAMPages
import SwiftUI

extension HomeMusicIntegration {
    func radarTheme(for id: Int64, title: String? = nil, creator: String? = nil, category: NeteaseHomeCategory? = nil, home: NeteaseHomeStore? = nil) -> RadarPlaylistTheme? {
        let resolvedHome = home ?? account.home
        let resolvedCategory = category ?? resolvedHome?.officialPlaylistCategory(id: id)
        var genericFallback: RadarPlaylistTheme?

        if let detail = resolvedHome?.cachedDetail(id: id),
           let matched = RadarPlaylistTheme.match(title: detail.playlist.title, creator: detail.playlist.creator, category: resolvedCategory) {
            if matched != .genericRadar { return matched }
            genericFallback = matched
        }
        if let title, let matched = RadarPlaylistTheme.match(title: title, creator: creator ?? "", category: resolvedCategory) {
            if matched != .genericRadar { return matched }
            genericFallback = genericFallback ?? matched
        }
        if let blocks = resolvedHome?.displayFeedBlocks {
            for block in blocks {
                if let res = block.resources.first(where: { $0.numericID == id }) {
                    let sub = res.uiElement?.subTitle?.title ?? ""
                    if let matched = RadarPlaylistTheme.match(title: res.title, creator: sub, category: block.category ?? resolvedCategory) {
                        if matched != .genericRadar { return matched }
                        genericFallback = genericFallback ?? matched
                    }
                }
            }
        }
        if let heroCards = resolvedHome?.heroCards {
            for card in heroCards where card.kind == .playlist && Int64(card.resourceID) == id {
                if let matched = RadarPlaylistTheme.heroTheme(
                    playlistID: id,
                    cardTitle: card.title,
                    cardEyebrow: card.eyebrow,
                    detailTitle: resolvedHome?.cachedDetail(id: id)?.playlist.title,
                    detailCreator: resolvedHome?.cachedDetail(id: id)?.playlist.creator,
                    category: resolvedCategory
                ) {
                    if matched != .genericRadar { return matched }
                    genericFallback = genericFallback ?? matched
                }
            }
        }
        if id == RadarPlaylistTheme.primaryPrivateRadarID {
            return .privateRadar
        }
        return genericFallback
    }

    func feedRadarDisplayTitle(for id: Int64, home: NeteaseHomeStore? = nil) -> String? {
        let resolvedHome = home ?? account.home
        guard let blocks = resolvedHome?.displayFeedBlocks else { return nil }
        for block in blocks where block.category == .radarPlaylists {
            if let res = block.resources.first(where: { $0.numericID == id }) {
                let clean = NeteasePlaylistTitle.display(res.title, creator: res.uiElement?.subTitle?.title ?? "", category: .radarPlaylists)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if clean.contains("雷达") { return clean }
            }
        }
        return nil
    }

    private func heroStationKey(for action: HomeQuickAction, home: NeteaseHomeStore?) -> String? {
        switch action {
        case .heartMode:
            let playlistID = home?.heroHeartPlaylistID ?? 0
            let seedID = home?.heroHeartSeedSongID ?? 0
            return "heartMode:\(playlistID):\(seedID)"
        case .privateRoaming:
            let seedID = home?.heroRoamingSeedSongID ?? 0
            return "roaming:\(seedID)"
        default:
            return nil
        }
    }

    private func similarArtistStationKey(cardID: String) -> String {
        "similarArtist:\(cardID)"
    }

    static func fallbackSimilarCardID(seedSongID: Int64) -> String {
        "fallback:similar:\(seedSongID)"
    }

    private func similarSongStationKey(cardID: String) -> String {
        "similarSong:\(cardID)"
    }

    private func isRoamingContinuation(_ continuation: PlaybackQueueContinuation?) -> Bool {
        guard let continuation else { return false }
        switch continuation.kind {
        case nil, .similarArtistRoaming, .similarSongRoaming:
            return true
        case .recommendations:
            return false
        }
    }

    func syncActiveHeroStationProgress() {
        guard let active = activeHeroStation, active.queueGeneration == player.queueGeneration else { return }
        let songs = player.occurrences.map(\.song)
        guard !songs.isEmpty else { return }
        let index = min(max(player.currentIndex, 0), songs.count - 1)
        if var existing = heroStationSessions[active.key] {
            existing.songs = songs
            existing.currentIndex = index
            heroStationSessions[active.key] = existing
        }
    }

    private func recordHeroStationStarted(
        key: String,
        sourceTitle: String,
        continuation: PlaybackQueueContinuation?
    ) {
        let songs = player.occurrences.map(\.song)
        guard !songs.isEmpty else { return }
        let index = min(max(player.currentIndex, 0), songs.count - 1)
        activeHeroStation = (key: key, queueGeneration: player.queueGeneration)
        heroStationSessions[key] = HeroStationSession(
            key: key,
            sourceTitle: sourceTitle,
            continuation: continuation,
            songs: songs,
            currentIndex: index
        )
    }

    func pruneHeroStationSessions(for deck: [HomeHeroDeckItem], home: NeteaseHomeStore?) {
        var validKeys = Set<String>()
        for entry in deck {
            switch entry {
            case .similarArtists(let card):
                validKeys.insert(similarArtistStationKey(cardID: card.id))
            case .similarSongs(let card):
                validKeys.insert(similarSongStationKey(cardID: card.id))
            case .quickAction(let item):
                if let key = heroStationKey(for: item.action, home: home) {
                    validKeys.insert(key)
                }
            case .coverCard(let card):
                if case .playSimilar(let seedSongID, _) = card.action, seedSongID > 0 {
                    validKeys.insert(similarSongStationKey(cardID: Self.fallbackSimilarCardID(seedSongID: seedSongID)))
                }
            case .radarPlaylist, .placeholder:
                break
            }
        }
        if let home {
            for entry in Self.expandedSectionBlocks(home.displayFeedBlocks) {
                for resource in entry.block.resources {
                    let type = resource.resourceType?.lowercased() ?? ""
                    let cardID = Self.feedRoamingCardID(sectionID: entry.sectionID, itemID: resource.id)
                    if type == "similarsong" {
                        validKeys.insert(similarSongStationKey(cardID: cardID))
                    } else if type == "similarartist" {
                        validKeys.insert(similarArtistStationKey(cardID: cardID))
                    }
                }
            }
        }
        if let active = activeHeroStation, active.queueGeneration == player.queueGeneration {
            validKeys.insert(active.key)
        }
        heroStationSessions = heroStationSessions.filter { validKeys.contains($0.key) }
    }

    private func tryHandleExistingHeroStation(key: String) -> Bool {
        if let active = activeHeroStation,
           active.key == key,
           active.queueGeneration == player.queueGeneration,
           player.hasCurrent {
            cancelPendingPlayback()
            model.quickActionRoute = nil
            model.quickActionPreview = nil
            syncActiveHeroStationProgress()
            if !player.isPlaying {
                player.togglePlayback()
            }
            openNowPlaying()
            return true
        }
        guard var saved = heroStationSessions[key], !saved.songs.isEmpty else {
            return false
        }
        saved.songs = refreshedHeroStationSongs(saved.songs, home: account.home)
        heroStationSessions[key] = saved
        let resumeIndex = min(max(saved.currentIndex, 0), saved.songs.count - 1)
        let continuation = saved.continuation
        let shouldStartRoaming = isRoamingContinuation(continuation)
        cancelPendingPlayback()
        model.quickActionRoute = nil
        model.quickActionPreview = nil
        player.requestPlay(
            saved.songs,
            startingAt: resumeIndex,
            from: saved.sourceTitle,
            continuation: continuation,
            givesFeedback: false,
            onStarted: { [weak self] in
                guard let self else { return }
                self.recordHeroStationStarted(
                    key: key,
                    sourceTitle: saved.sourceTitle,
                    continuation: continuation
                )
                if shouldStartRoaming, let continuation {
                    self.beginRoamingContinuation(continuation)
                }
            }
        )
        return true
    }

    func requestSimilarArtistsPlayback(cardID: String, artistIDs: [Int64], stationTitle: String) {
        guard !artistIDs.isEmpty else { return }
        LibraryHaptics.lightImpact()
        let stationKey = similarArtistStationKey(cardID: cardID)
        if authenticatedOwnerID != nil, tryHandleExistingHeroStation(key: stationKey) { return }
        guard LibraryNetworkAccess.allowOnlineAction() else { return }
        cancelPendingPlayback()
        model.quickActionRoute = nil
        model.quickActionPreview = nil
        if authenticatedOwnerID == nil {
            pendingAction = .similarArtists(cardID: cardID, artistIDs: artistIDs, stationTitle: stationTitle)
            if effectiveOwnerID == nil { showsLogin = true }
            else { triggerRevalidationForPendingActionIfNeeded() }
            return
        }
        runSimilarArtistsPlayback(cardID: cardID, artistIDs: artistIDs, stationTitle: stationTitle)
    }

    func runSimilarArtistsPlayback(cardID: String, artistIDs: [Int64], stationTitle: String) {
        let stationKey = similarArtistStationKey(cardID: cardID)
        if tryHandleExistingHeroStation(key: stationKey) { return }
        guard let home = account.home, let userID = authenticatedOwnerID, home.userID == userID else { return }
        let revision = home.sessionRevision
        let playbackID = playbackRevision
        let token = player.playbackToken
        playbackTask = Task { [weak self] in
            defer {
                if let self, self.playbackRevision == playbackID { self.playbackTask = nil }
            }
            do {
                try Task.checkCancellation()
                let songs = try await home.performSimilarArtistStation(cardID: cardID, artistIDs: artistIDs)
                guard let self, !Task.isCancelled, self.playbackRevision == playbackID, self.player.playbackToken == token,
                      home.sessionRevision == revision, self.effectiveOwnerID == userID,
                      home.userID == userID else { return }
                if !songs.isEmpty {
                    let sourceTitle = stationTitle.isEmpty ? "相似艺人" : stationTitle
                    let continuation = PlaybackQueueContinuation(ownerID: String(userID), kind: .similarArtistRoaming, sourceIDs: artistIDs)
                    self.player.requestPlay(
                        songs.map(self.mapSong),
                        from: sourceTitle,
                        shuffled: false,
                        continuation: continuation,
                        givesFeedback: false,
                        onStarted: { [weak self, weak selectedHome = home] in
                            guard let self, let selectedHome, selectedHome.sessionRevision == revision else { return }
                            self.recordHeroStationStarted(
                                key: stationKey,
                                sourceTitle: sourceTitle,
                                continuation: continuation
                            )
                            self.beginRoamingContinuation(continuation)
                        }
                    )
                }
            } catch is CancellationError {
            } catch {
                guard let self, !Task.isCancelled, self.playbackRevision == playbackID, self.player.playbackToken == token,
                      home.sessionRevision == revision, self.effectiveOwnerID == userID else { return }
                self.container.toasts.show(.error(error.localizedDescription))
            }
        }
    }

    func requestSimilarSongsPlayback(cardID: String, songIDs: [Int64], stationTitle: String) {
        guard !songIDs.isEmpty else {
            requestQuickAction(.similarSongs)
            return
        }
        LibraryHaptics.lightImpact()
        let stationKey = similarSongStationKey(cardID: cardID)
        let isExplicitSongMenuSeed = cardID.hasPrefix("song:similar:")
        if authenticatedOwnerID != nil, !isExplicitSongMenuSeed, tryHandleExistingHeroStation(key: stationKey) { return }
        guard LibraryNetworkAccess.allowOnlineAction() else { return }
        cancelPendingPlayback()
        model.quickActionRoute = nil
        model.quickActionPreview = nil
        if authenticatedOwnerID == nil {
            pendingAction = .similarSongs(cardID: cardID, songIDs: songIDs, stationTitle: stationTitle)
            if effectiveOwnerID == nil { showsLogin = true }
            else { triggerRevalidationForPendingActionIfNeeded() }
            return
        }
        runSimilarSongsPlayback(cardID: cardID, songIDs: songIDs, stationTitle: stationTitle)
    }

    func runSimilarSongsPlayback(cardID: String, songIDs: [Int64], stationTitle: String) {
        let stationKey = similarSongStationKey(cardID: cardID)
        if !cardID.hasPrefix("song:similar:"), tryHandleExistingHeroStation(key: stationKey) { return }
        guard let home = account.home, let userID = authenticatedOwnerID, home.userID == userID else { return }
        let revision = home.sessionRevision
        let playbackID = playbackRevision
        let token = player.playbackToken
        playbackTask = Task { [weak self] in
            defer {
                if let self, self.playbackRevision == playbackID { self.playbackTask = nil }
            }
            do {
                try Task.checkCancellation()
                let songs = try await home.performSimilarSongStation(cardID: cardID, songIDs: songIDs)
                guard let self, !Task.isCancelled, self.playbackRevision == playbackID, self.player.playbackToken == token,
                      home.sessionRevision == revision, self.effectiveOwnerID == userID,
                      home.userID == userID else { return }
                self.applySimilarStation(songs, songIDs: songIDs, stationKey: stationKey,
                                         stationTitle: stationTitle, requestedAt: token)
            } catch is CancellationError {
            } catch {
                guard let self, !Task.isCancelled, self.playbackRevision == playbackID, self.player.playbackToken == token,
                      home.sessionRevision == revision, self.effectiveOwnerID == userID else { return }
                self.container.toasts.show(.error(error.localizedDescription))
            }
        }
    }

    func applySimilarStation(_ songs: [NeteaseMusicSong], songIDs: [Int64], stationKey: String,
                             stationTitle: String, requestedAt token: NowPlayingModel.PlaybackToken) {
        guard let home = account.home, let userID = effectiveOwnerID, home.userID == userID,
              let seed = songIDs.first, !songs.isEmpty else { return }
        let revision = home.sessionRevision
        let source = stationTitle.isEmpty ? "相似歌曲" : stationTitle
        let continuation = PlaybackQueueContinuation(ownerID: String(userID), kind: .similarSongRoaming, sourceIDs: songIDs)
        player.requestSimilarStation(songs.map(mapSong), seedID: seed, currentSongID: onlineSongIDForSimilar(player.current),
                                     from: source, continuation: continuation, requestedAt: token) { [weak self, weak home] in
            guard let self, let home, home.sessionRevision == revision else { return }
            self.recordHeroStationStarted(key: stationKey, sourceTitle: source, continuation: continuation)
            self.beginRoamingContinuation(continuation)
        }
    }

    func playSimilarSongs(for song: LibrarySongItem) {
        guard let id = onlineSongIDForSimilar(song) else { return }
        let trimmedTitle = song.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let stationTitle = trimmedTitle.isEmpty ? "相似歌曲" : "从「\(trimmedTitle)」漫游"
        requestSimilarSongsPlayback(cardID: "song:similar:\(id)", songIDs: [id], stationTitle: stationTitle)
    }

    func requestSimilarHeroPlayback(seedSongID: Int64, seedTitle: String) {
        guard seedSongID > 0 else {
            requestQuickAction(.similarSongs)
            return
        }
        let trimmedTitle = seedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let stationTitle = trimmedTitle.isEmpty ? "相似歌曲推荐" : "从「\(trimmedTitle)」听起"
        requestSimilarSongsPlayback(
            cardID: Self.fallbackSimilarCardID(seedSongID: seedSongID),
            songIDs: [seedSongID],
            stationTitle: stationTitle
        )
    }

    func runSimilarHeroPlayback(seedSongID: Int64, seedTitle: String) {
        let trimmedTitle = seedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let stationTitle = trimmedTitle.isEmpty ? "相似歌曲推荐" : "从「\(trimmedTitle)」听起"
        runSimilarSongsPlayback(
            cardID: Self.fallbackSimilarCardID(seedSongID: seedSongID),
            songIDs: [seedSongID],
            stationTitle: stationTitle
        )
    }

    func allowsQuickAction(_ action: HomeQuickAction) -> Bool {
        if action == .heartMode { return LibraryNetworkAccess.allowOnlineAction() }
        if account.home?.userID == effectiveOwnerID,
           account.home?.canOpenCachedQuickAction(action.neteaseAction) == true { return true }
        return LibraryNetworkAccess.allowOnlineAction()
    }

    func requestQuickAction(_ action: HomeQuickAction) {
        let givesLightFeedback = action == .heartMode || action == .privateRoaming
        if givesLightFeedback { LibraryHaptics.lightImpact() }
        if let home = account.home, home.userID == effectiveOwnerID,
           let stationKey = heroStationKey(for: action, home: home),
           tryHandleExistingHeroStation(key: stationKey) {
            return
        }
        guard allowsQuickAction(action) else { return }
        cancelPendingPlayback()
        model.quickActionRoute = nil
        model.quickActionPreview = nil
        let canOpenCachedSignedIn = effectiveOwnerID != nil
            && account.home?.userID == effectiveOwnerID
            && account.home?.canOpenCachedQuickAction(action.neteaseAction) == true
        if action != .hotSongs && authenticatedOwnerID == nil && !canOpenCachedSignedIn {
            pendingAction = .quickAction(action)
            if effectiveOwnerID == nil { showsLogin = true }
            else { triggerRevalidationForPendingActionIfNeeded() }
            return
        }
        if !action.opensDetail && !givesLightFeedback { LibraryHaptics.impact() }
        runQuickAction(action)
    }

    func runQuickAction(_ action: HomeQuickAction) {
        guard let home = account.home, home.userID == effectiveOwnerID else { return }
        let revision = home.sessionRevision, userID = effectiveOwnerID
        let playbackID = playbackRevision
        let token = player.playbackToken
        let currentSongID = resolvedOnlineSongID(player.current, owner: userID.map(String.init))
        let businessAction = action.neteaseAction
        let displayedDailyID = action == .dailySongs ? home.currentDailySnapshotID : nil
        let displayedDailyArtwork = displayedDailyID.flatMap { _ in
            model.quickActions.first(where: { $0.action == .dailySongs })?.artwork
        }
        playbackTask = Task { [weak self] in
            defer {
                if let self, self.playbackRevision == playbackID { self.playbackTask = nil }
            }
            do {
                try Task.checkCancellation()
                guard action != .heartMode || !LibraryNetworkAccess.isOffline else { return }
                let result = try await home.performQuickAction(businessAction, currentSongID: currentSongID)
                guard let self, !Task.isCancelled, self.playbackRevision == playbackID, (action.opensDetail || self.player.playbackToken == token), home.sessionRevision == revision,
                      self.effectiveOwnerID == userID, home.userID == userID else { return }
                switch result {
                case .daily(let snapshot):
                    guard let userID else { return }
                    let route = LibraryRoute.playlist("home:daily:\(userID):\(snapshot.id)")
                    let sameSnapshotArtwork = snapshot.id == displayedDailyID ? displayedDailyArtwork : nil
                    let cover = sameSnapshotArtwork ?? self.artwork(snapshot.songs.first?.artworkURL)
                    self.publishNavigation(.init(route: route, ownerID: String(userID), title: "每日推荐", subtitle: snapshot.date, artwork: cover, albumBackdrop: self.ribbonPaletteState.daily.detailBackdrop))
                case .styleDaily(let snapshot):
                    guard let userID else { return }
                    let route = LibraryRoute.playlist("home:style-daily:\(userID)")
                    let cover = self.artwork(snapshot.songs.first?.artworkURL)
                    let subtitle = snapshot.activeTagLabel.isEmpty ? snapshot.date : snapshot.activeTagLabel
                    self.publishNavigation(.init(route: route, ownerID: String(userID), title: "风格推荐", subtitle: subtitle, artwork: cover, albumBackdrop: self.ribbonPaletteState.styleDaily.detailBackdrop))
                case .playlist(let playlist):
                    let radarTheme: RadarPlaylistTheme? = action == .privateRadar
                        ? (RadarPlaylistTheme.match(title: playlist.title, creator: playlist.creator, category: .radarPlaylists) ?? .privateRadar)
                        : RadarPlaylistTheme.match(title: playlist.title, creator: playlist.creator, category: home.officialPlaylistCategory(id: playlist.id))
                    let previewArtwork = radarTheme.map(RadarPlaylistArtworkStore.cardArtwork(for:))
                        ?? (self.model.quickActions.first(where: { $0.action == action })?.artwork ?? self.artwork(playlist.artworkURL))
                    let previewBackdrop: AlbumArtworkBackdrop? = radarTheme?.detailBackdrop
                    let preview = LibraryNavigationPreview(route: .playlist("home:playlist:\(playlist.id)"), ownerID: userID.map(String.init),
                        title: NeteasePlaylistTitle.display(playlist.title, creator: playlist.creator, category: action == .privateRadar ? .radarPlaylists : home.officialPlaylistCategory(id: playlist.id)),
                        subtitle: NeteaseBrandText.display(playlist.creator),
                        artwork: previewArtwork,
                        albumBackdrop: previewBackdrop)
                    self.publishNavigation(preview)
                case .songs(let songs):
                    guard !songs.isEmpty, let userID else { return }
                    let continuation = action == .heartMode ? PlaybackQueueContinuation(ownerID: String(userID), kind: .recommendations) : nil
                    let stationKey = self.heroStationKey(for: action, home: home)
                    self.player.requestPlay(songs.map(self.mapSong), from: action.title, shuffled: false,
                                            continuation: continuation, givesFeedback: false, onStarted: { [weak self, weak selectedHome = home] in
                        guard let self, let selectedHome, selectedHome.sessionRevision == revision else { return }
                        if let stationKey {
                            self.recordHeroStationStarted(key: stationKey, sourceTitle: action.title, continuation: continuation)
                        }
                    })
                case .roaming(let id, let songs):
                    guard !songs.isEmpty, let userID else { return }
                    let continuation = PlaybackQueueContinuation(ownerID: String(userID))
                    let stationKey = self.heroStationKey(for: action, home: home)
                    self.player.requestPlay(songs.map(self.mapSong), from: action.title, shuffled: false, continuation: continuation, givesFeedback: false, onStarted: { [weak self, weak selectedHome = home] in
                        guard let self, let selectedHome, selectedHome.sessionRevision == revision else { return }
                        selectedHome.consumeRoamingBatch(id: id)
                        if let stationKey {
                            self.recordHeroStationStarted(key: stationKey, sourceTitle: action.title, continuation: continuation)
                        }
                        self.beginRoamingContinuation(continuation)
                    })
                }
            } catch is CancellationError {
            } catch {
                guard let self, !Task.isCancelled, self.playbackRevision == playbackID, self.player.playbackToken == token,
                      home.sessionRevision == revision, self.effectiveOwnerID == userID else { return }
                self.container.toasts.show(.error(error.localizedDescription))
            }
        }
    }

    private func publishNavigation(_ preview: LibraryNavigationPreview) {
        prepareNavigation(preview)
        model.quickActionPreview = preview
        model.quickActionRoute = preview.route
    }

    func prepareNavigation(_ preview: LibraryNavigationPreview) {
        guard preview.ownerID == owner, owner == effectiveOwnerID.map(String.init),
              case .playlist(let id) = preview.route, id.hasPrefix("home:") else { return }
        if case .homePlaylist = PlaylistRouteIdentity(id) {
            if RadarPlaylistArtworkStore.isRadarArtwork(preview.artwork) {
                preservesOriginalArtworkRouteIDs.remove(id)
                preservedEntryArtwork.removeValue(forKey: id)
            } else {
                preservesOriginalArtworkRouteIDs.insert(id)
                switch preview.artwork {
                case .file:
                    preservedEntryArtwork[id] = PreservedEntryArtwork(
                        artwork: preview.artwork,
                        remoteURL: preservedRemoteURL(for: preview.artwork)
                    )
                case .deferred:
                    if let remoteURL = preservedRemoteURL(for: preview.artwork) {
                        preservedEntryArtwork[id] = PreservedEntryArtwork(
                            artwork: preview.artwork,
                            remoteURL: remoteURL
                        )
                    } else {
                        preservedEntryArtwork.removeValue(forKey: id)
                    }
                default:
                    preservedEntryArtwork.removeValue(forKey: id)
                }
            }
        }
        var item = detailLibrary.playlist(id) ?? LibraryPlaylistItem(id: id, title: preview.title, artwork: preview.artwork)
        item.title = preview.title
        if let subtitle = preview.subtitle, !subtitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { item.subtitle = NeteaseBrandText.display(subtitle) }
        item.artwork = preview.artwork
        item.sourceOwnerID = owner
        item.isReadOnlyContent = true
        detailLibrary.setExternalCollection(item: item, songs: detailLibrary.songs(in: id), error: detailLibrary.onlineErrors[id])
        if loaded[id] != nil { loaded[id]?.item = item }
    }

    private func beginRoamingContinuation(_ continuation: PlaybackQueueContinuation) {
        guard player.continuation == continuation else { return }
        roamingGeneration = UUID()
        roamingFill?.cancel()
        roamingFill = nil
        roamingAdvance = false
        roamingPlaybackEnded = false
        replenishRoaming(continuation: continuation, shouldAdvance: false, playbackEnded: false)
    }

    func replenishRoaming(continuation: PlaybackQueueContinuation, shouldAdvance: Bool, playbackEnded: Bool) {
        guard player.continuation == continuation, continuation.ownerID == owner,
              let home = account.home, home.userID.map(String.init) == continuation.ownerID else { return }
        let remaining = max(0, player.occurrences.count - player.currentIndex - 1)
        guard remaining <= 1 else { return }
        if shouldAdvance && remaining == 0 {
            roamingAdvance = true
            roamingPlaybackEnded = roamingPlaybackEnded || playbackEnded
        }
        guard roamingFill == nil else { return }
        let generation = roamingGeneration
        roamingFill = Task { [weak self] in await self?.fillRoaming(continuation: continuation, generation: generation) }
    }

    private func similarRelaySeedIDs(for continuation: PlaybackQueueContinuation) -> [Int64] {
        let occurrences = player.occurrences
        guard !occurrences.isEmpty else { return [] }
        let maxRelaySeeds = 8
        var seen = Set(continuation.sourceIDs ?? [])
        var relayIDs: [Int64] = []

        func appendIfValid(at index: Int) {
            guard relayIDs.count < maxRelaySeeds else { return }
            guard let parsed = OnlineSongIdentity.parseOwnerAndSong(occurrences[index].song.id),
                  parsed.ownerID == continuation.ownerID,
                  parsed.songID > 0,
                  seen.insert(parsed.songID).inserted else { return }
            relayIDs.append(parsed.songID)
        }

        let pivot = min(player.currentIndex, occurrences.count - 1)
        if pivot >= 0 {
            for index in stride(from: pivot, through: 0, by: -1) {
                appendIfValid(at: index)
                if relayIDs.count == maxRelaySeeds { return relayIDs }
            }
        }
        let tailStart = max(pivot + 1, 0)
        if tailStart < occurrences.count {
            for index in tailStart..<occurrences.count {
                appendIfValid(at: index)
                if relayIDs.count == maxRelaySeeds { return relayIDs }
            }
        }
        return relayIDs
    }

    private func similarRelayArtistIDs(for continuation: PlaybackQueueContinuation) -> [Int64] {
        let occurrences = player.occurrences
        guard !occurrences.isEmpty else { return [] }
        let maxRelayArtists = 8
        var seen = Set(continuation.sourceIDs ?? [])
        var relayIDs: [Int64] = []

        func appendArtists(at index: Int) {
            guard relayIDs.count < maxRelayArtists else { return }
            let song = occurrences[index].song
            guard let parsed = OnlineSongIdentity.parseOwnerAndSong(song.id),
                  parsed.ownerID == continuation.ownerID,
                  parsed.songID > 0 else { return }
            for ref in song.artistReferences {
                guard let artistID = CatalogRouteIdentity.parseArtistID(ref.id),
                      artistID > 0,
                      seen.insert(artistID).inserted else { continue }
                relayIDs.append(artistID)
                if relayIDs.count == maxRelayArtists { return }
            }
        }

        let pivot = min(player.currentIndex, occurrences.count - 1)
        if pivot >= 0 {
            for index in stride(from: pivot, through: 0, by: -1) {
                appendArtists(at: index)
                if relayIDs.count == maxRelayArtists { return relayIDs }
            }
        }
        let tailStart = max(pivot + 1, 0)
        if tailStart < occurrences.count {
            for index in tailStart..<occurrences.count {
                appendArtists(at: index)
                if relayIDs.count == maxRelayArtists { return relayIDs }
            }
        }
        return relayIDs
    }

    private func fillRoaming(continuation: PlaybackQueueContinuation, generation: UUID) async {
        var scheduleNext = false
        defer {
            if roamingGeneration == generation { roamingFill = nil }
            if scheduleNext, roamingGeneration == generation {
                roamingFill = Task { [weak self] in await self?.fillRoaming(continuation: continuation, generation: generation) }
            }
        }
        guard let home = account.home, player.continuation == continuation,
              continuation.ownerID == owner else { roamingAdvance = false; return }
        let revision = home.sessionRevision
        let excludedSongIDs = Set(player.occurrences.compactMap { occurrence -> Int64? in
            resolvedOnlineSongID(occurrence.song, owner: continuation.ownerID)
        })
        do {
            let songs: [NeteaseMusicSong]
            switch continuation.kind {
            case .similarArtistRoaming:
                if let ids = continuation.sourceIDs, !ids.isEmpty {
                    let relayArtistIDs = similarRelayArtistIDs(for: continuation)
                    songs = try await home.nextSimilarRoamingSongs(
                        sourceType: .artist,
                        sourceIDs: ids,
                        relaySeedIDs: relayArtistIDs,
                        excluding: excludedSongIDs
                    )
                } else {
                    songs = try await home.nextRoamingSongs()
                }
            case .similarSongRoaming:
                if let ids = continuation.sourceIDs, !ids.isEmpty {
                    let relaySeedIDs = similarRelaySeedIDs(for: continuation)
                    songs = try await home.nextSimilarRoamingSongs(
                        sourceType: .song,
                        sourceIDs: ids,
                        relaySeedIDs: relaySeedIDs,
                        excluding: excludedSongIDs
                    )
                } else {
                    songs = try await home.nextRoamingSongs()
                }
            case .recommendations, nil:
                songs = try await home.nextRoamingSongs()
            }
            try Task.checkCancellation()
            guard roamingGeneration == generation else { return }
            guard player.continuation == continuation, account.home === home, home.sessionRevision == revision,
                  effectiveOwnerID == home.userID else {
                roamingAdvance = false
                roamingPlaybackEnded = false
                return
            }
            let known = Set(player.occurrences.map(\.song.id))
            let mapped = songs.map(mapSong).filter { !known.contains($0.id) }
            let advance = roamingAdvance && player.next == nil
            let ended = roamingPlaybackEnded
            roamingAdvance = false
            roamingPlaybackEnded = false
            guard !mapped.isEmpty else {
                if advance && ended { player.isPlaying = false }
                return
            }
            let index = player.currentIndex
            player.appendContinuing(mapped)
            syncActiveHeroStationProgress()
            retainReferencedSongs(adding: songs)
            publish()
            if advance, player.currentIndex == index, player.occurrences.indices.contains(index + 1) {
                player.select(index + 1)
            }
            let remaining = player.occurrences.count - player.currentIndex - 1
            scheduleNext = remaining <= 1 && player.continuation == continuation
        } catch {
            let advance = roamingAdvance && player.next == nil && roamingGeneration == generation
                && player.continuation == continuation
            let ended = roamingPlaybackEnded
            if roamingGeneration == generation {
                roamingAdvance = false
                roamingPlaybackEnded = false
            }
            if advance && ended { player.isPlaying = false }
            if advance, !(error is CancellationError), !Task.isCancelled {
                self.container.toasts.show(.error(error.localizedDescription))
            }
        }
    }
}
