import FrontAMCore
import FrontAMPages
import SwiftUI

extension HomeMusicIntegration {
    struct FeedRoamingStation: Equatable {
        enum Kind: Equatable {
            case similarSong
            case similarArtist
        }

        let cardID: String
        let kind: Kind
        let seedIDs: [Int64]
        let title: String
    }

    static func feedRoamingCardID(sectionID: String, itemID: String) -> String {
        "feed:\(sectionID):\(itemID)"
    }

    struct ExpandedFeedBlock {
        let block: NeteaseHomeFeed.Block
        let shelfKind: NeteaseHomeShelfKind
        let sectionID: String
    }

    /// Single source of truth for expanding home feed blocks and assigning deterministic unique
    /// section IDs across `publishFeed`, `feedSections`, and `feedPlayback` so section IDs never drift.
    static func expandedSectionBlocks(_ blocks: [NeteaseHomeFeed.Block]) -> [ExpandedFeedBlock] {
        var usedSectionIDs = Set<String>()
        return blocks.flatMap(\.expandedMusicBlocks).compactMap { block in
            guard let shelfKind = block.shelfKind, !block.title.isEmpty else { return nil }
            let sectionID = uniqueSectionID(base: block.id, used: &usedSectionIDs)
            return ExpandedFeedBlock(block: block, shelfKind: shelfKind, sectionID: sectionID)
        }
    }

    private static func uniqueSectionID(base: String, used: inout Set<String>) -> String {
        if used.insert(base).inserted { return base }
        var suffix = 2
        while !used.insert("\(base)#\(suffix)").inserted { suffix += 1 }
        return "\(base)#\(suffix)"
    }

    func feedPlaylistArtwork(id: Int64, fallback: URL?, home: NeteaseHomeStore?) -> Artwork {
        if let home {
            if let remote = home.resolvedPlaylistArtworkURL(id: id, fallback: fallback) {
                return artwork(remote)
            }
            if home.isChartPlaylist(id: id) {
                return .playlist
            }
        } else if let fallback {
            return artwork(fallback)
        }
        return Self.playlistArtwork(id: id, home: home)
    }

    func publishFeed() {
        let home = account.home
        let matches = home?.userID == effectiveOwnerID
        let loading = matches && (home?.refreshingSources.contains(.feed) == true)
        if model.isLoading != loading { model.isLoading = loading }
        let displayBlocks = matches ? (home?.displayFeedBlocks ?? []) : []
        let displayFeed = (matches && home != nil) ? NeteaseHomeFeed(blocks: displayBlocks, hasMore: nil, cursor: nil) : nil
        let issues = matches ? Self.feedIssues(home) : []
        let sections = Self.feedSections(
            matches ? displayFeed : nil,
            issues: issues,
            ownerID: owner,
            playlistCreator: { home?.cachedDetail(id: $0)?.playlist.creator },
            playlistDetail: { home?.cachedDetail(id: $0) },
            artwork: { self.artwork($0) },
            playlistArtwork: { self.feedPlaylistArtwork(id: $0, fallback: $1, home: home) }
        )
        let session = matches ? home?.sessionRevision : nil
        let sessionChanged = feedPlaylistCovers.session != session
        if sessionChanged || model.sections != sections { model.sections = sections }
        feedPlaylistCovers = HomeFeedPlaylistCovers(session: session)
        feedArtwork = [:]
        #if DEBUG
        var nextPlaceholders: [String: HomePlaceholderSection] = [:]
        #else
        let nextPlaceholders: [String: HomePlaceholderSection] = [:]
        #endif
        var nextMemories: [String: HomeMemorySection] = [:]
        var memoryRemotes: [Int64: URL] = [:]
        var nextFeedSongs: [String: LibrarySongItem] = [:]
        let expandedEntries = Self.expandedSectionBlocks(displayBlocks)
        for entry in expandedEntries {
            for resource in entry.block.resources where resource.resourceType?.lowercased() == "song" {
                guard let song = resource.song, !song.title.isEmpty else { continue }
                let mapped = container.resolvingFavorite(makeSong(song))
                nextFeedSongs[mapped.id] = mapped
            }
        }
        if matches, let home {
            for entry in expandedEntries {
                let block = entry.block
                let uniqueID = entry.sectionID
                if block.blockCode == NeteaseMemoryPlaylist.blockCode {
                    var seenIDs = Set<Int64>()
                    let memoryItems: [HomeMemoryCardItem] = block.resources.compactMap { res in
                        guard ["list", "playlist"].contains(res.resourceType?.lowercased() ?? ""),
                              let id = res.numericID, id > 0, seenIDs.insert(id).inserted else { return nil }
                        let cached = home.cachedDetail(id: id)
                        let descriptor = NeteaseMemoryPlaylist.parseDescriptor(
                            rawTitle: cached?.playlist.title ?? res.title,
                            creator: cached?.playlist.creator ?? "",
                            blockCode: block.blockCode,
                            meta: res.memoryMeta,
                            description: cached?.playlist.description,
                            updateFrequency: cached?.playlist.updateFrequency,
                            artistsFallback: home.memoryArtistNames(playlistID: id)
                        ) ?? NeteaseMemoryPlaylist.Descriptor(
                            period: .footprint,
                            title: res.title,
                            eyebrow: NeteaseMemoryPlaylist.defaultEyebrow,
                            artistsText: res.uiElement?.subTitle?.title ?? "",
                            byline: NeteaseMemoryPlaylist.creatorName,
                            updateCaption: nil
                        )
                        let remote = cached?.playlist.artworkURL ?? res.artworkURL
                        if let remote { memoryRemotes[id] = remote }
                        return HomeMemoryCardItem(
                            id: res.id,
                            playlistID: id,
                            descriptor: descriptor,
                            artwork: feedPlaylistArtwork(id: id, fallback: remote, home: home),
                            route: .playlist("home:playlist:\(id)")
                        )
                    }
                    if !memoryItems.isEmpty {
                        nextMemories[uniqueID] = HomeMemorySection(
                            id: uniqueID,
                            title: block.title,
                            items: memoryItems
                        )
                    }
                } else if entry.shelfKind == .placeholder {
                    #if DEBUG
                    let placeholderItems = block.resources.filter(\.isDisplayable).map { res in
                        HomePlaceholderItem(
                            id: res.id,
                            title: NeteaseBrandText.display(res.title),
                            subtitle: NeteaseBrandText.display(res.uiElement?.subTitle?.title ?? "")
                        )
                    }
                    if !placeholderItems.isEmpty {
                        nextPlaceholders[uniqueID] = HomePlaceholderSection(
                            id: uniqueID,
                            title: NeteaseBrandText.display(block.title),
                            items: placeholderItems
                        )
                    }
                    #endif
                }
            }
            if sessionChanged || heroDeckModel.memorySections != nextMemories {
                heroDeckModel.memorySections = nextMemories
            }
            for section in heroDeckModel.memorySections.values {
                for item in section.items {
                    let remote = memoryRemotes[item.playlistID]
                        ?? home.cachedDetail(id: item.playlistID)?.playlist.artworkURL
                    feedPlaylistCovers.register(item.$artwork, playlist: item.playlistID, remote: remote)
                }
            }
            let sectionsByID = Dictionary(model.sections.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for entry in expandedEntries {
                let block = entry.block
                guard block.blockCode != NeteaseMemoryPlaylist.blockCode,
                      let section = sectionsByID[entry.sectionID] else { continue }
                let itemsByID = Dictionary(section.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                for resource in block.resources {
                    guard let item = itemsByID[resource.id] else { continue }
                    if case .navigate(.playlist) = item.action, let id = resource.numericID {
                        let cached = home.cachedDetail(id: id)
                        let creator = cached?.playlist.creator ?? resource.uiElement?.subTitle?.title ?? ""
                        let radarTheme = RadarPlaylistTheme.match(title: resource.title, creator: creator, category: block.category)
                            ?? (block.category == .radarPlaylists
                                ? cached.flatMap { RadarPlaylistTheme.match(title: $0.playlist.title, creator: creator, category: block.category) }
                                : nil)
                        if radarTheme == nil {
                            let remote = home.resolvedPlaylistArtworkURL(
                                id: id,
                                fallback: resource.artworkURL,
                                isRecommendRankFallback: block.blockCode == "PAGE_RECOMMEND_RANK"
                            )
                            feedPlaylistCovers.register(item.$artwork, playlist: id, remote: remote)
                        }
                    } else if let remote = resource.artworkURL {
                        feedArtwork[remote, default: []].append(item.$artwork)
                    }
                }
            }
        } else if !heroDeckModel.memorySections.isEmpty {
            heroDeckModel.memorySections = [:]
        }
        if heroDeckModel.placeholderSections != nextPlaceholders {
            heroDeckModel.placeholderSections = nextPlaceholders
        }
        if heroDeckModel.feedSongsByID != nextFeedSongs {
            heroDeckModel.feedSongsByID = nextFeedSongs
        }
        if model.feedIssues != issues { model.feedIssues = issues }
        publishQuickActions()
    }

    static func feedIssues(_ home: NeteaseHomeStore?) -> [HomeFeedIssue] {
        guard let home, let message = home.feedError else { return [] }
        return [
            HomeFeedIssue(
                id: NeteaseHomeStore.RetrySource.feed.rawValue,
                title: "推荐内容",
                message: message,
                sectionID: nil,
                isRetrying: home.refreshingSources.contains(.feed)
            )
        ]
    }

    static func feedSections(_ feed: NeteaseHomeFeed?, issues: [HomeFeedIssue] = [], ownerID: String? = nil,
                             playlistCreator: (Int64) -> String? = { _ in nil },
                             playlistDetail: (Int64) -> NeteasePlaylistDetail? = { _ in nil },
                             artwork: (URL?) -> Artwork, playlistArtwork: ((Int64, URL?) -> Artwork)? = nil) -> [HomeContentSection] {
        let expandedEntries = expandedSectionBlocks(feed?.blocks ?? [])
        return expandedEntries.compactMap { entry in
            let block = entry.block
            let shelfKind = entry.shelfKind
            let sectionID = entry.sectionID
            let category = block.category
            var seen = Set<String>()

            if shelfKind == .placeholder {
                #if DEBUG
                guard block.resources.contains(where: \.isDisplayable) else { return nil }
                return .init(id: sectionID, title: NeteaseBrandText.display(block.title), kind: .covers, items: [])
                #else
                return nil
                #endif
            }

            if shelfKind == .songs {
                let creatives = block.creatives ?? []
                let hasMultiSongCreatives = creatives.contains { creative in
                    (creative.resources ?? []).filter { $0.isSupportedMusicResource && $0.resourceType?.lowercased() == "song" && $0.song != nil }.count > 1
                }
                let items: [HomeContentItem] = creatives.flatMap { creative in
                    let resources = creative.resources ?? []
                    let group = hasMultiSongCreatives
                        ? (creative.creativeId ?? resources.first?.id)
                        : sectionID
                    return resources.compactMap { resource -> HomeContentItem? in
                        guard resource.isSupportedMusicResource, !seen.contains(resource.id),
                              resource.resourceType?.lowercased() == "song",
                              let song = resource.song, !song.title.isEmpty else { return nil }
                        seen.insert(resource.id)
                        return .init(
                            id: resource.id,
                            title: song.title,
                            subtitle: song.artist,
                            artwork: artwork(resource.artworkURL),
                            groupID: group,
                            playbackSongID: Self.playbackSongID(song.id, ownerID: ownerID),
                            action: .playSong
                        )
                    }
                }
                guard !items.isEmpty else { return nil }
                return .init(id: sectionID, title: NeteaseBrandText.display(block.title), kind: .songs, items: items)
            }

            let items: [HomeContentItem] = (block.creatives ?? []).flatMap { creative in
                let resources = creative.resources ?? []
                let group = creative.creativeId ?? resources.first?.id
                return resources.compactMap { resource -> HomeContentItem? in
                    guard resource.isSupportedMusicResource, !seen.contains(resource.id),
                          !resource.title.isEmpty else { return nil }
                    switch resource.resourceType?.lowercased() {
                    case "similarsong":
                        guard !resource.resolvedSeedSongIDs.isEmpty else { return nil }
                        seen.insert(resource.id)
                        let subtitle = NeteaseBrandText.display(resource.uiElement?.subTitle?.title ?? resource.song?.artist ?? "")
                        return .init(
                            id: resource.id,
                            title: NeteaseBrandText.display(resource.title),
                            subtitle: subtitle,
                            artwork: artwork(resource.artworkURL),
                            action: .playSong
                        )
                    case "similarartist":
                        guard !resource.resolvedSeedSongIDs.isEmpty else { return nil }
                        seen.insert(resource.id)
                        let subtitle = NeteaseBrandText.display(resource.uiElement?.subTitle?.title ?? "")
                        return .init(
                            id: resource.id,
                            title: NeteaseBrandText.display(resource.title),
                            subtitle: subtitle,
                            artwork: artwork(resource.artworkURL),
                            action: .playSong
                        )
                    case "album":
                        guard let id = resource.numericID else { return nil }
                        seen.insert(resource.id)
                        return .init(
                            id: resource.id,
                            title: resource.title,
                            subtitle: NeteaseBrandText.display(resource.uiElement?.subTitle?.title ?? ""),
                            artwork: artwork(resource.artworkURL),
                            action: .navigate(.album("catalog:album:\(id)"))
                        )
                    case "artist":
                        guard let id = resource.numericID else { return nil }
                        seen.insert(resource.id)
                        return .init(
                            id: resource.id,
                            title: resource.title,
                            subtitle: NeteaseBrandText.display(resource.uiElement?.subTitle?.title ?? ""),
                            artwork: artwork(resource.artworkURL),
                            action: .navigate(.artist("catalog:artist:\(id)"))
                        )
                    case "list", "playlist":
                        guard let id = resource.numericID else { return nil }
                        let cached = playlistDetail(id)
                        let creator = cached?.playlist.creator ?? playlistCreator(id) ?? resource.uiElement?.subTitle?.title ?? ""
                        seen.insert(resource.id)
                        if block.blockCode == NeteaseMemoryPlaylist.blockCode {
                            let artistsFallback = cached.map { NeteaseHomeStore.uniqueArtistNames(from: $0.songs, maxSongs: 20, maxNames: 6) } ?? []
                            let descriptor = NeteaseMemoryPlaylist.parseDescriptor(
                                rawTitle: cached?.playlist.title ?? resource.title,
                                creator: cached?.playlist.creator ?? creator,
                                blockCode: block.blockCode,
                                meta: resource.memoryMeta,
                                description: cached?.playlist.description,
                                updateFrequency: cached?.playlist.updateFrequency,
                                artistsFallback: artistsFallback
                            )
                            let cover = playlistArtwork?(id, cached?.playlist.artworkURL ?? resource.artworkURL)
                                ?? artwork(cached?.playlist.artworkURL ?? resource.artworkURL)
                            return .init(
                                id: resource.id,
                                title: descriptor?.title ?? resource.title,
                                subtitle: descriptor?.artistsText ?? "",
                                artwork: cover,
                                action: .navigate(.playlist("home:playlist:\(id)"))
                            )
                        }
                        let title = NeteasePlaylistTitle.display(resource.title, creator: creator, category: category)
                        let radarTheme = RadarPlaylistTheme.match(title: resource.title, creator: creator, category: category)
                            ?? (category == .radarPlaylists
                                ? cached.flatMap { RadarPlaylistTheme.match(title: $0.playlist.title, creator: creator, category: category) }
                                : nil)
                        let cover = radarTheme.map(RadarPlaylistArtworkStore.cardArtwork(for:))
                            ?? playlistArtwork?(id, resource.artworkURL)
                            ?? artwork(resource.artworkURL)
                        return .init(
                            id: resource.id,
                            title: title,
                            subtitle: "",
                            artwork: cover,
                            action: .navigate(.playlist("home:playlist:\(id)"))
                        )
                    case "song":
                        guard let song = resource.song else { return nil }
                        seen.insert(resource.id)
                        return .init(
                            id: resource.id,
                            title: song.title,
                            subtitle: song.artist,
                            artwork: artwork(resource.artworkURL),
                            groupID: group,
                            playbackSongID: Self.playbackSongID(song.id, ownerID: ownerID),
                            action: .playSong
                        )
                    default:
                        return nil
                    }
                }
            }
            guard !items.isEmpty else { return nil }
            return .init(id: sectionID, title: NeteaseBrandText.display(block.title), kind: .covers, items: items)
        }
    }

    static func feedPlayback(_ feed: NeteaseHomeFeed?, section: String, item: String) -> FeedPlaybackSelection? {
        let expandedEntries = expandedSectionBlocks(feed?.blocks ?? [])
        let matchedEntry = expandedEntries.first { $0.sectionID == section }
            ?? expandedEntries.first {
                $0.block.id == section && ($0.block.creatives ?? []).contains { ($0.resources ?? []).contains { $0.id == item } }
            }
        guard let block = matchedEntry?.block,
              let group = block.creatives?.first(where: { ($0.resources ?? []).contains { $0.id == item } }),
              let target = group.resources?.first(where: { $0.id == item })?.song else { return nil }

        let creatives = block.creatives ?? []
        let hasMultiSongCreatives = creatives.contains { creative in
            (creative.resources ?? []).filter { $0.isSupportedMusicResource && $0.resourceType?.lowercased() == "song" && $0.song != nil }.count > 1
        }
        let candidateResources = hasMultiSongCreatives
            ? (group.resources ?? [])
            : creatives.flatMap { $0.resources ?? [] }

        var seen = Set<Int64>()
        let songs = candidateResources
            .filter(\.isSupportedMusicResource)
            .compactMap(\.song)
            .filter { seen.insert($0.id).inserted }
        guard let index = songs.firstIndex(where: { $0.id == target.id }) else { return nil }
        return FeedPlaybackSelection(
            songs: songs,
            index: index,
            title: NeteaseBrandText.display(block.title),
            givesFeedback: block.category == .newSongs
        )
    }

    static func feedRoamingStation(_ feed: NeteaseHomeFeed?, section: String, item: String) -> FeedRoamingStation? {
        let expandedEntries = expandedSectionBlocks(feed?.blocks ?? [])
        let matchedEntry = expandedEntries.first { $0.sectionID == section }
            ?? expandedEntries.first {
                $0.block.id == section && ($0.block.creatives ?? []).contains { ($0.resources ?? []).contains { $0.id == item } }
            }
        guard let entry = matchedEntry,
              let resource = entry.block.resources.first(where: { $0.id == item }) else {
            return nil
        }
        let type = resource.resourceType?.lowercased() ?? ""
        let seedIDs = resource.resolvedSeedSongIDs
        guard !seedIDs.isEmpty else { return nil }
        let cardID = feedRoamingCardID(sectionID: entry.sectionID, itemID: resource.id)
        let rawTitle = NeteaseBrandText.display(resource.title).trimmingCharacters(in: .whitespacesAndNewlines)
        switch type {
        case "similarsong":
            let stationTitle = rawTitle.isEmpty ? "相似歌曲" : (rawTitle.contains("漫游") ? rawTitle : "从「\(rawTitle)」漫游")
            return FeedRoamingStation(cardID: cardID, kind: .similarSong, seedIDs: seedIDs, title: stationTitle)
        case "similarartist":
            let stationTitle = rawTitle.isEmpty ? "相似艺人" : rawTitle
            return FeedRoamingStation(cardID: cardID, kind: .similarArtist, seedIDs: seedIDs, title: stationTitle)
        default:
            return nil
        }
    }

    func playFeed(section: String, item: String) {
        guard let home = account.home, home.userID == effectiveOwnerID else { return }
        let feed = NeteaseHomeFeed(blocks: home.displayFeedBlocks, hasMore: nil, cursor: nil)
        if let station = Self.feedRoamingStation(feed, section: section, item: item) {
            switch station.kind {
            case .similarSong:
                requestSimilarSongsPlayback(cardID: station.cardID, songIDs: station.seedIDs, stationTitle: station.title)
            case .similarArtist:
                requestSimilarArtistsPlayback(cardID: station.cardID, artistIDs: station.seedIDs, stationTitle: station.title)
            }
            return
        }
        guard let selection = Self.feedPlayback(feed, section: section, item: item) else { return }
        cancelPendingPlayback()
        if LibraryNetworkAccess.isOffline, owner == nil {
            let localSongs = selection.songs.compactMap { value in
                container.downloadedSong(for: mapSong(value)).map { (value.id, $0) }
            }
            let target = selection.songs[selection.index].id
            guard let index = localSongs.firstIndex(where: { $0.0 == target }) else {
                _ = LibraryNetworkAccess.allowOnlineAction()
                return
            }
            player.requestPlay(localSongs.map(\.1), startingAt: index, from: selection.title,
                               sourceOwnerID: NowPlayingModel.guestSourceOwnerID, givesFeedback: selection.givesFeedback)
            return
        }
        if LibraryNetworkAccess.isOffline {
            player.requestPlay(selection.songs.map(mapSong), startingAt: selection.index, from: selection.title, sourceOwnerID: owner, givesFeedback: selection.givesFeedback)
            return
        }
        guard authenticatedOwnerID != nil else {
            pendingAction = .feedPlayback(selection)
            if effectiveOwnerID == nil { showsLogin = true }
            else { triggerRevalidationForPendingActionIfNeeded() }
            return
        }
        player.requestPlay(selection.songs.map(mapSong), startingAt: selection.index, from: selection.title, sourceOwnerID: owner, givesFeedback: selection.givesFeedback)
    }

    private struct ResolvedSimilarSeed {
        let id: Int64
        let title: String
        let artist: String
        let artwork: Artwork
        let remoteURL: URL?
    }

    private func resolveSimilarHeroSeed(home: NeteaseHomeStore?) -> ResolvedSimilarSeed? {
        guard let home, let owner, home.userID == effectiveOwnerID, effectiveOwnerID != nil else { return nil }
        if player.hasCurrent,
           let currentID = resolvedOnlineSongID(player.current, owner: owner),
           !player.current.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let remote = player.current.artwork.loadID.flatMap {
                DeferredArtworkRoute.remote($0, session: home.sessionRevision, domain: .home)
            } ?? home.cachedSongs.first(where: { $0.id == currentID })?.artworkURL
            let resolvedCover = remote.map { artwork($0) } ?? player.current.artwork
            return ResolvedSimilarSeed(
                id: currentID,
                title: player.current.title,
                artist: player.current.artist,
                artwork: resolvedCover,
                remoteURL: remote
            )
        }
        if let fallback = home.fallbackSimilarSeedSong,
           !fallback.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ResolvedSimilarSeed(
                id: fallback.id,
                title: fallback.title,
                artist: fallback.artist,
                artwork: artwork(fallback.artworkURL),
                remoteURL: fallback.artworkURL
            )
        }
        return nil
    }

    private func makeReleaseHeroCard(_ candidate: NeteaseHomeStore.HeroReleaseCandidate) -> (card: HomeFeaturedCoverCardItem, remote: URL?)? {
        guard let albumID = candidate.resource.numericID, albumID > 0,
              !candidate.resource.title.isEmpty else { return nil }
        let artist = candidate.resource.uiElement?.subTitle?.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let remote = candidate.resource.artworkURL
        let card = HomeFeaturedCoverCardItem(
            id: "album:\(albumID)",
            eyebrow: candidate.isFollowedArtist ? "最新发行" : "新碟上架",
            title: candidate.resource.title,
            subtitle: artist,
            artwork: artwork(remote),
            action: .navigate(.album("catalog:album:\(albumID)"))
        )
        return (card, remote)
    }

    private func makePlaylistHeroCard(_ resource: NeteaseHomeFeed.Resource, home: NeteaseHomeStore) -> (card: HomeFeaturedCoverCardItem, playlistID: Int64, remote: URL?, isRadar: Bool)? {
        guard let playlistID = resource.numericID, playlistID > 0, !resource.title.isEmpty else { return nil }
        let category = home.officialPlaylistCategory(id: playlistID)
        let creator = home.cachedDetail(id: playlistID)?.playlist.creator
            ?? resource.uiElement?.subTitle?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? ""
        let cleanTitle = NeteasePlaylistTitle.display(resource.title, creator: creator, category: category)
        let radar = RadarPlaylistTheme.match(title: resource.title, creator: creator, category: category)
        let remote = resource.artworkURL ?? home.cachedDetail(id: playlistID)?.playlist.artworkURL
        let cover = radar.map(RadarPlaylistArtworkStore.cardArtwork(for:))
            ?? feedPlaylistArtwork(id: playlistID, fallback: resource.artworkURL, home: home)
        let cleanCreator = NeteaseBrandText.display(creator)
        let subtitle: String
        if let radar {
            let caption = RadarPlaylistArtworkStore.updateCaption(
                for: radar, frequency: home.cachedDetail(id: playlistID)?.playlist.updateFrequency
            )
            subtitle = caption + (radar == .weeklyPicks ? " · 为你精选的好歌" : " · 发现与你合拍的旋律")
        } else if !cleanCreator.isEmpty && cleanCreator != "NeoMusic 官方歌单" {
            subtitle = cleanCreator
        } else {
            subtitle = "为你精选的歌单"
        }
        let eyebrow: String
        if let radar {
            eyebrow = radar.isDerivativePlaylist ? "个性歌单" : "你的音乐雷达"
        } else {
            eyebrow = "精选歌单"
        }
        let card = HomeFeaturedCoverCardItem(
            id: "playlist:\(playlistID)",
            eyebrow: eyebrow,
            title: cleanTitle,
            subtitle: subtitle,
            artwork: cover,
            albumBackdrop: radar?.detailBackdrop,
            action: .navigate(.playlist("home:playlist:\(playlistID)"))
        )
        return (card, playlistID, remote, radar != nil)
    }

    func resolveRibbonPalette(for action: HomeQuickAction, home: NeteaseHomeStore?) -> HomeRibbonPalette {
        guard action == .dailySongs || action == .styleDailySongs else {
            return HomeRibbonPalette.defaultPalette(for: action)
        }
        guard let home, let remoteURL = home.quickActionArtwork(action.neteaseAction) else {
            ribbonPaletteTasks[action]?.task.cancel()
            ribbonPaletteTasks.removeValue(forKey: action)
            return .graphiteSilver
        }
        if let cached = HomeRibbonPaletteCache.cached(for: remoteURL) {
            ribbonPaletteTasks[action]?.task.cancel()
            ribbonPaletteTasks.removeValue(forKey: action)
            return cached
        }
        let session = home.sessionRevision
        if let pending = ribbonPaletteTasks[action] {
            if pending.session == session, pending.remote == remoteURL { return .graphiteSilver }
            pending.task.cancel()
        }
        let task = Task { @MainActor [weak self] in
            defer {
                if !Task.isCancelled { self?.ribbonPaletteTasks[action] = nil }
            }
            guard !Task.isCancelled, home.sessionRevision == session,
                  let file = await home.ribbonArtworkFile(remoteURL),
                  !Task.isCancelled, home.sessionRevision == session else { return }
            let palette = await HomeRibbonPaletteCache.resolve(remoteURL: remoteURL, fileURL: file)
            guard palette != nil, !Task.isCancelled, let self, self.account.home === home,
                  home.sessionRevision == session, home.userID == self.effectiveOwnerID,
                  home.quickActionArtwork(action.neteaseAction) == remoteURL else { return }
            self.publishQuickActions()
        }
        ribbonPaletteTasks[action] = (session, remoteURL, task)
        return .graphiteSilver
    }

    func publishQuickActions() {
        let home = account.home
        let matches = home?.userID == effectiveOwnerID
        let activeHome = matches ? home : nil
        let dailyPalette = resolveRibbonPalette(for: .dailySongs, home: activeHome)
        let stylePalette = resolveRibbonPalette(for: .styleDailySongs, home: activeHome)
        ribbonPaletteState.set(dailyPalette, for: .dailySongs)
        ribbonPaletteState.set(stylePalette, for: .styleDailySongs)

        var quickItemsByAction: [HomeQuickAction: HomeQuickActionItem] = Dictionary(uniqueKeysWithValues:
            Self.featuredCards.map { card -> (HomeQuickAction, HomeQuickActionItem) in
                let action = card.action.neteaseAction
                let cover = matches ? home?.quickActionArtwork(action).map { artwork($0) } : nil
                let expiration = cover != nil && action == .dailySongs ? home?.dailyArtworkExpiresAt : nil
                let subtitle: String
                switch card.action {
                case .dailySongs:
                    subtitle = matches ? HeroArtistCreditsFormatter.fitForCurrentTrait(home?.dailyArtistNames ?? []) : ""
                case .hotSongs:
                    subtitle = matches ? HeroArtistCreditsFormatter.fitForCurrentTrait(
                        home?.hotChartArtistNames ?? [],
                        maxLines: 2,
                        maxWidth: HomeMetrics.heroWidth - DesignTokens.Spacing.heroCardInset * 2 - 6
                    ) : ""
                default:
                    subtitle = card.subtitle
                }
                let palette: HomeRibbonPalette? = card.action == .dailySongs ? dailyPalette : nil
                return (card.action, .init(
                    action: card.action,
                    artwork: cover,
                    subtitle: subtitle,
                    artworkExpiresAt: expiration,
                    ribbonPalette: palette
                ))
            }
        )
        if matches, let home {
            let styleCover = home.quickActionArtwork(.styleDailySongs).map { artwork($0) }
            let tag = home.styleDailyTagLabel
            let artists = home.styleDailyArtistNames
            let styleSubtitle: String
            if !tag.isEmpty && !artists.isEmpty {
                let prefix = "\(tag) · "
                let credits = HeroArtistCreditsFormatter.fitForCurrentTrait(artists, prefix: prefix)
                styleSubtitle = credits.isEmpty ? "当前曲风 · \(tag)" : "\(prefix)\(credits)"
            } else if !tag.isEmpty {
                styleSubtitle = "当前曲风 · \(tag)"
            } else if !artists.isEmpty {
                styleSubtitle = HeroArtistCreditsFormatter.fitForCurrentTrait(artists)
            } else {
                styleSubtitle = ""
            }
            quickItemsByAction[.styleDailySongs] = .init(
                action: .styleDailySongs,
                artwork: styleCover,
                subtitle: styleSubtitle,
                artworkExpiresAt: styleCover != nil ? home.dailyArtworkExpiresAt : nil,
                ribbonPalette: stylePalette
            )
        }
        let items = Self.featuredCards.compactMap { quickItemsByAction[$0.action] }
        if model.quickActions != items { model.quickActions = items }

        let session = matches ? home?.sessionRevision : nil
        var nextHeroPlaylistCovers = HomeFeedPlaylistCovers(session: session)
        var nextHeroArtwork: [URL: [ArtworkResourceState<Artwork>]] = [:]
        var mixedDeck: [HomeHeroDeckItem] = []
        var usedPlaylistIDs = Set<Int64>()

        if matches, let home, !home.heroCards.isEmpty {
            for card in home.heroCards {
                switch card.kind {
                case .dailySongs:
                    if let dailyCard = quickItemsByAction[.dailySongs] {
                        mixedDeck.append(.quickAction(dailyCard))
                    }
                case .styleDailySongs:
                    if let styleCard = quickItemsByAction[.styleDailySongs] {
                        mixedDeck.append(.quickAction(styleCard))
                    }
                case .heartMode:
                    if let heartCard = quickItemsByAction[.heartMode] {
                        mixedDeck.append(.quickAction(heartCard))
                    }
                case .privateRoaming:
                    if let roamingCard = quickItemsByAction[.privateRoaming] {
                        mixedDeck.append(.quickAction(roamingCard))
                    }
                case .playlist:
                    if let playlistID = Int64(card.resourceID), playlistID > 0 {
                        let category = home.officialPlaylistCategory(id: playlistID)
                        let cachedDetail = home.cachedDetail(id: playlistID)
                        if let radar = RadarPlaylistTheme.heroTheme(
                            playlistID: playlistID,
                            cardTitle: card.title,
                            cardEyebrow: card.eyebrow,
                            detailTitle: cachedDetail?.playlist.title,
                            detailCreator: cachedDetail?.playlist.creator,
                            category: category
                        ) {
                            let resolvedTitle: String
                            if let detailTitle = cachedDetail?.playlist.title {
                                let clean = NeteasePlaylistTitle.display(
                                    detailTitle,
                                    creator: cachedDetail?.playlist.creator ?? "云音乐私人雷达",
                                    category: category ?? .radarPlaylists
                                ).trimmingCharacters(in: .whitespacesAndNewlines)
                                resolvedTitle = clean.isEmpty ? radar.defaultHeroTitle : clean
                            } else {
                                resolvedTitle = radar.defaultHeroTitle
                            }
                            mixedDeck.append(.radarPlaylist(HomeRadarPlaylistCardItem(
                                id: "playlist:\(playlistID)",
                                playlistID: playlistID,
                                theme: radar,
                                title: resolvedTitle,
                                artistNames: home.radarArtistNames(playlistID: playlistID),
                                route: .playlist("home:playlist:\(playlistID)")
                            )))
                        } else {
                            let remote = card.artworkURL ?? cachedDetail?.playlist.artworkURL
                            let cover = feedPlaylistArtwork(id: playlistID, fallback: card.artworkURL, home: home)
                            let cleanCardTitle = NeteasePlaylistTitle.display(
                                card.title,
                                creator: cachedDetail?.playlist.creator ?? "",
                                category: category ?? .scenePlaylists
                            ).trimmingCharacters(in: .whitespacesAndNewlines)
                            let coverCard = HomeFeaturedCoverCardItem(
                                id: "playlist:\(playlistID)",
                                eyebrow: NeteaseBrandText.display(card.eyebrow),
                                title: cleanCardTitle.isEmpty ? NeteaseBrandText.display(card.title) : cleanCardTitle,
                                subtitle: NeteaseBrandText.display(card.subtitle),
                                artwork: cover,
                                albumBackdrop: nil,
                                action: .navigate(.playlist("home:playlist:\(playlistID)"))
                            )
                            nextHeroPlaylistCovers.register(coverCard.$artwork, playlist: playlistID, remote: remote)
                            mixedDeck.append(.coverCard(coverCard))
                        }
                    } else {
                        #if DEBUG
                        mixedDeck.append(.placeholder(.init(
                            id: card.id,
                            eyebrow: NeteaseBrandText.display(card.eyebrow),
                            title: NeteaseBrandText.display(NeteasePlaylistTitle.stripListeningDotPrefix(card.title)),
                            subtitle: NeteaseBrandText.display(card.subtitle)
                        )))
                        #endif
                    }
                case .similarArtist:
                    let artists = card.artists ?? []
                    let artistIDs = artists.map(\.id)
                    let primaryName = artists.first?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let stationTitle = primaryName.isEmpty ? card.title : "\(primaryName) 与类似艺人"
                    var portraits: [HomeSimilarArtistPortrait] = []
                    for badge in artists.prefix(3) {
                        let portrait = HomeSimilarArtistPortrait(
                            id: badge.id,
                            name: badge.name,
                            artwork: artwork(badge.artworkURL)
                        )
                        if let remote = badge.artworkURL {
                            nextHeroArtwork[remote, default: []].append(portrait.$artwork)
                        }
                        portraits.append(portrait)
                    }
                    if portraits.isEmpty, let fallbackCover = card.artworkURL {
                        let portrait = HomeSimilarArtistPortrait(id: 0, name: primaryName, artwork: artwork(fallbackCover))
                        nextHeroArtwork[fallbackCover, default: []].append(portrait.$artwork)
                        portraits.append(portrait)
                    }
                    if !artistIDs.isEmpty {
                        if case .file(let primaryFile) = portraits.first?.artwork {
                            SimilarArtistCardPaletteCache.preheat(fileURL: primaryFile)
                        }
                        mixedDeck.append(.similarArtists(.init(
                            id: card.id,
                            eyebrow: "相似艺人",
                            title: stationTitle,
                            artistIDs: artistIDs,
                            portraits: portraits
                        )))
                    } else {
                        #if DEBUG
                        mixedDeck.append(.placeholder(.init(
                            id: card.id,
                            eyebrow: NeteaseBrandText.display(card.eyebrow),
                            title: NeteaseBrandText.display(NeteasePlaylistTitle.stripListeningDotPrefix(card.title)),
                            subtitle: NeteaseBrandText.display(card.subtitle)
                        )))
                        #endif
                    }
                case .similarSong:
                    let songIDs = card.parsedResourceIDs
                    let rawEyebrow = card.subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    let rawTitle = card.eyebrow.trimmingCharacters(in: .whitespacesAndNewlines)
                    let similarCard = HomeSimilarSongsCardItem(
                        id: card.id,
                        eyebrow: rawEyebrow.isEmpty ? "从你喜欢的歌听起" : rawEyebrow,
                        title: rawTitle.isEmpty ? "相似歌曲" : rawTitle,
                        songIDs: songIDs,
                        artwork: artwork(card.artworkURL)
                    )
                    if let remote = card.artworkURL {
                        nextHeroArtwork[remote, default: []].append(similarCard.$artwork)
                    }
                    mixedDeck.append(.similarSongs(similarCard))
                case .placeholder:
                    #if DEBUG
                    mixedDeck.append(.placeholder(.init(
                        id: card.id,
                        eyebrow: NeteaseBrandText.display(card.eyebrow),
                        title: NeteaseBrandText.display(NeteasePlaylistTitle.stripListeningDotPrefix(card.title)),
                        subtitle: NeteaseBrandText.display(card.subtitle)
                    )))
                    #endif
                }
            }
        } else {
            if let dailyCard = quickItemsByAction[.dailySongs] {
                mixedDeck.append(.quickAction(dailyCard))
            }

            if matches, let home {
                let releases = home.heroReleaseCandidates
                let playlists = home.heroFeaturedPlaylists

                if let firstRelease = releases.first, let built = makeReleaseHeroCard(firstRelease) {
                    if let remote = built.remote { nextHeroArtwork[remote, default: []].append(built.card.$artwork) }
                    mixedDeck.append(.coverCard(built.card))
                } else if let firstPlaylist = playlists.first, let built = makePlaylistHeroCard(firstPlaylist, home: home) {
                    usedPlaylistIDs.insert(built.playlistID)
                    if !built.isRadar {
                        nextHeroPlaylistCovers.register(built.card.$artwork, playlist: built.playlistID, remote: built.remote)
                    }
                    mixedDeck.append(.coverCard(built.card))
                }

                if let heartCard = quickItemsByAction[.heartMode] {
                    mixedDeck.append(.quickAction(heartCard))
                }

                if let seed = resolveSimilarHeroSeed(home: home) {
                    let trimmedArtist = seed.artist.trimmingCharacters(in: .whitespacesAndNewlines)
                    let similarCard = HomeFeaturedCoverCardItem(
                        id: "similar:\(seed.id)",
                        eyebrow: "从「\(seed.title)」听起",
                        title: "相似歌曲推荐",
                        subtitle: trimmedArtist.isEmpty ? "为你连续播放相似曲风" : "\(trimmedArtist) 与相似曲风",
                        artwork: seed.artwork,
                        action: .playSimilar(seedSongID: seed.id, seedTitle: seed.title)
                    )
                    if let remote = seed.remoteURL {
                        nextHeroArtwork[remote, default: []].append(similarCard.$artwork)
                    }
                    mixedDeck.append(.coverCard(similarCard))
                }

                if let roamingCard = quickItemsByAction[.privateRoaming] {
                    mixedDeck.append(.quickAction(roamingCard))
                }

                if releases.count >= 2, let built = makeReleaseHeroCard(releases[1]) {
                    if let remote = built.remote { nextHeroArtwork[remote, default: []].append(built.card.$artwork) }
                    mixedDeck.append(.coverCard(built.card))
                } else if let candidatePlaylist = playlists.first(where: {
                    guard let id = $0.numericID, id > 0 else { return false }
                    return !usedPlaylistIDs.contains(id)
                }), let built = makePlaylistHeroCard(candidatePlaylist, home: home) {
                    usedPlaylistIDs.insert(built.playlistID)
                    if !built.isRadar {
                        nextHeroPlaylistCovers.register(built.card.$artwork, playlist: built.playlistID, remote: built.remote)
                    }
                    mixedDeck.append(.coverCard(built.card))
                }

                if let hotCard = quickItemsByAction[.hotSongs] {
                    mixedDeck.append(.quickAction(hotCard))
                }
            } else {
                if let heartCard = quickItemsByAction[.heartMode] { mixedDeck.append(.quickAction(heartCard)) }
                if let roamingCard = quickItemsByAction[.privateRoaming] { mixedDeck.append(.quickAction(roamingCard)) }
                if let hotCard = quickItemsByAction[.hotSongs] { mixedDeck.append(.quickAction(hotCard)) }
            }
        }

        if heroPlaylistCovers.session != session || heroDeckModel.items != mixedDeck {
            heroPlaylistCovers = nextHeroPlaylistCovers
            heroArtwork = nextHeroArtwork
            heroDeckModel.items = mixedDeck
        }
        pruneHeroStationSessions(for: mixedDeck, home: matches ? home : nil)

        let states: [HomeQuickAction: HomeQuickActionState] = Dictionary(uniqueKeysWithValues:
            (matches ? home?.quickActionStates ?? [:] : [:]).map { key, value in
                let state: HomeQuickActionState = switch value {
                case .loading: .loading
                case .failed(let message): .failed(message)
                }
                return (key.homeAction, state)
            })
        if model.quickActionStates != states { model.quickActionStates = states }

        let similarArtistStates: [String: HomeQuickActionState] = Dictionary(uniqueKeysWithValues:
            (matches ? home?.similarArtistStates ?? [:] : [:]).map { key, value in
                let state: HomeQuickActionState = switch value {
                case .loading: .loading
                case .failed(let message): .failed(message)
                }
                return (key, state)
            })
        if heroDeckModel.similarArtistStates != similarArtistStates {
            heroDeckModel.similarArtistStates = similarArtistStates
        }
    }
}
