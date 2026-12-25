import Foundation

/// Homepage resources follow the existing NeoDizzy/MeloX GPL-3.0 resource mapping.
struct NeteaseHomeFeed: Codable, Sendable, Equatable {
    struct HeroCard: Codable, Sendable, Equatable, Identifiable {
        struct ArtistBadge: Codable, Sendable, Equatable, Identifiable {
            let id: Int64
            let name: String
            let artworkURL: URL?
        }

        enum Kind: String, Codable, Sendable, Equatable {
            case dailySongs
            case styleDailySongs
            case heartMode
            case privateRoaming
            case playlist
            case similarArtist
            case similarSong
            case placeholder
        }

        let id: String
        let kind: Kind
        let eyebrow: String
        let title: String
        let subtitle: String
        let resourceID: String
        let artworkURL: URL?
        var artists: [ArtistBadge]? = nil
        var seedSongID: Int64? = nil
        var seedSong: NeteaseMusicSong? = nil

        var parsedResourceIDs: [Int64] {
            NeteaseHomeFeed.parseNumericIDList(from: resourceID)
        }
    }

    nonisolated static func parseNumericIDList(from raw: String?) -> [Int64] {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return [] }
        if let data = trimmed.data(using: .utf8),
           let array = try? JSONSerialization.jsonObject(with: data) as? [Any] {
            var seen = Set<Int64>()
            return array.compactMap { value -> Int64? in
                if let n = value as? Int64 { return n }
                if let n = value as? Int { return Int64(n) }
                if let s = value as? String { return Int64(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
                return nil
            }.filter { $0 > 0 && seen.insert($0).inserted }
        }
        var seen = Set<Int64>()
        return trimmed
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .split(separator: ",")
            .compactMap { Int64($0.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: "\"'")))) }
            .filter { $0 > 0 && seen.insert($0).inserted }
    }

    var blocks: [Block]
    let hasMore: Bool?
    let cursor: String?
    var heroCards: [HeroCard]? = nil

    enum BlockKind: String, Codable, Sendable {
        case charts = "NEOMUSIC_CHARTS"
        case followedArtists = "NEOMUSIC_FOLLOWED_RELEASES"
        case recommendedPlaylists = "HOMEPAGE_BLOCK_PLAYLIST_RCMD"
        case recommendedSongs = "HOMEPAGE_BLOCK_STYLE_RCMD"
        case radarPlaylists = "HOMEPAGE_BLOCK_MGC_PLAYLIST"
        case vipSongs = "HOMPAGE_BLOCK_VIP_RCMD"
        case newReleases = "HOMEPAGE_BLOCK_NEW_ALBUM_NEW_SONG"
        case officialPlaylists = "HOMEPAGE_BLOCK_OFFICIAL_PLAYLIST"
    }

    struct Block: Codable, Sendable, Equatable, Identifiable {
        private static let excludedBlockCodes: Set<String> = [
            "HOMEPAGE_BANNER",
            "HOMEPAGE_BLOCK_OLD_DRAGON_BALL",
            "HOMEPAGE_BLOCK_HOT_TOPIC",
            "HOMEPAGE_MUSIC_CALENDAR",
            "HOMEPAGE_VOICELIST_RCMD",
            "HOMEPAGE_PODCAST24",
            "HOMEPAGE_BLOCK_YUNCUN_PRODUCED",
            "HOMEPAGE_BLOCK_VIDEO_PLAYLIST",
            "HOMEPAGE_BLOCK_NEW_HOT_COMMENT",
            "HOMEPAGE_VOICEBOOK_RCMD",
            "PAGE_RECOMMEND_SHORTCUT",
            "PAGE_RECOMMEND_INSPIRATION_PLAYLIST",
            "PAGE_RECOMMEND_SURVEY",
            "PAGE_RECOMMEND_FANS_GROUP_LEADER",
            "PAGE_RECOMMEND_VIP_SMALL_CARD",
            "PAGE_RECOMMEND_VIP_MODULE"
        ]

        private static let excludedCodeTokens: [String] = [
            "BANNER", "DRAGON_BALL", "CALENDAR", "TOPIC",
            "PODCAST", "AUDIOBOOK", "AUDIO_BOOK", "VOICE", "VIDEO", "YUNCUN",
            "COMMENT", "LIVE", "KSONG", "AD_", "GAME", "SURVEY", "FANS_GROUP"
        ]

        private static let placeholderBlockCodes: Set<String> = []

        var kind: BlockKind? {
            switch blockCode {
            case "HOMEPAGE_BLOCK_TOPLIST", "PAGE_RECOMMEND_RANK": .charts
            case "HOMEPAGE_BLOCK_OLD_SUBSCRIBE_ARTIST_NEW", "PAGE_RECOMMEND_ARTIST_TREND": .followedArtists
            case "HOMEPAGE_BLOCK_NEW_ALBUM_NEW_SONG_ALBUM", "PAGE_RECOMMEND_NEW_SONG_AND_ALBUM": .newReleases
            case "PAGE_RECOMMEND_RADAR": .radarPlaylists
            case "PAGE_RECOMMEND_SPECIAL_CLOUD_VILLAGE_PLAYLIST": .recommendedPlaylists
            case "PAGE_RECOMMEND_SCENE_PLAYLIST_LOCATION",
                 "PAGE_RECOMMEND_FEELING_PLAYLIST_LOCATION",
                 "PAGE_RECOMMEND_COMBINATION",
                 "PAGE_RECOMMEND_MIXED_ARTIST_PLAYLIST",
                 "PAGE_RECOMMEND_FIRM_PLAYLIST",
                 "PAGE_RECOMMEND_MONTH_YEAR_PLAYLIST",
                 "PAGE_RECOMMEND_REAL_TIME_INTEREST_RCMD": .officialPlaylists
            case "PAGE_RECOMMEND_RED_SIMILAR_SONG", "PAGE_RECOMMEND_PRIVATE_RCMD_SONG": .recommendedSongs
            default: BlockKind(rawValue: blockCode)
            }
        }
        let blockCode: String
        let uiElement: Element?
        let creatives: [Creative]?

        var isNonMusicBlock: Bool {
            let upper = blockCode.uppercased()
            if Self.excludedBlockCodes.contains(upper) { return true }
            if Self.excludedCodeTokens.contains(where: { upper.contains($0) }) { return true }
            let normalizedTitle = title.filter { !$0.isWhitespace }
            if normalizedTitle == "视频合辑" || normalizedTitle == "音乐日历" || normalizedTitle == "最近常听" { return true }
            if normalizedTitle.contains("播客") || normalizedTitle.contains("有声书") { return true }
            return false
        }

        var category: NeteaseHomeCategory? {
            guard !isNonMusicBlock else { return nil }
            let normalizedTitle = title.filter { !$0.isWhitespace }
            switch blockCode {
            case "NEOMUSIC_NEW_SONGS": return .newSongs
            case "NEOMUSIC_RECOMMENDED_PLAYLISTS": return .recommendedPlaylists
            case "PAGE_RECOMMEND_RED_SIMILAR_SONG": return .likedSongs
            case "PAGE_RECOMMEND_PRIVATE_RCMD_SONG": return .songRecommendations
            default: break
            }
            switch kind {
            case .charts: return .charts
            case .followedArtists: return .followedArtists
            case .recommendedPlaylists: return .recommendedPlaylists
            case .radarPlaylists: return .radarPlaylists
            case .officialPlaylists: return .scenePlaylists
            case .newReleases: return .newSongs
            case .recommendedSongs, .vipSongs:
                if normalizedTitle.contains("根据你喜欢") || normalizedTitle.contains("根据你喜爱") { return .likedSongs }
                return .songRecommendations
            case nil:
                if normalizedTitle.contains("雷达") { return .radarPlaylists }
                return nil
            }
        }

        var shelfKind: NeteaseHomeShelfKind? {
            guard !isNonMusicBlock,
                  !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            if Self.placeholderBlockCodes.contains(blockCode) {
                return resources.contains(where: \.isDisplayable) ? .placeholder : nil
            }
            var songCount = 0
            var coverCount = 0
            var placeholderCount = 0
            for resource in resources where resource.isDisplayable {
                let type = resource.resourceType?.lowercased() ?? ""
                if type == "song" {
                    if resource.song != nil { songCount += 1 }
                } else if ["list", "playlist", "album", "artist", "similarsong", "similarartist"].contains(type) {
                    coverCount += 1
                } else if type == "placeholder" {
                    placeholderCount += 1
                }
            }
            if placeholderCount > 0 && songCount == 0 && coverCount == 0 {
                return .placeholder
            }
            guard songCount + coverCount > 0 else { return nil }
            if blockCode == "PAGE_RECOMMEND_REAL_TIME_INTEREST_RCMD" {
                return coverCount > 0 ? .covers : nil
            }
            if blockCode == "PAGE_RECOMMEND_ARTIST_TREND" {
                return .covers
            }
            if kind == .recommendedSongs || kind == .vipSongs || blockCode == "NEOMUSIC_NEW_SONGS" {
                return songCount > 0 ? .songs : nil
            }
            return songCount > 0 && songCount >= coverCount ? .songs : .covers
        }

        var expandedMusicBlocks: [Block] {
            guard !isNonMusicBlock else { return [] }
            let hasMixedCovers = blockCode != "PAGE_RECOMMEND_ARTIST_TREND"
                && (creatives?.contains { $0.creativeId?.hasSuffix("#covers") == true } == true)
            guard blockCode == "HOMEPAGE_BLOCK_NEW_ALBUM_NEW_SONG" || hasMixedCovers,
                  let creatives, !creatives.isEmpty else {
                return hasDisplayableResources ? [self] : []
            }
            let songCreatives: [Creative] = creatives.compactMap { creative in
                let songs = (creative.resources ?? []).filter {
                    $0.isSupportedMusicResource && $0.isDisplayable && $0.resourceType?.lowercased() == "song" && $0.song != nil
                }
                guard !songs.isEmpty else { return nil }
                return Creative(creativeId: creative.creativeId, creativeType: creative.creativeType,
                                uiElement: creative.uiElement, resources: songs)
            }
            let coverCreatives: [Creative] = creatives.compactMap { creative in
                let covers = (creative.resources ?? []).filter {
                    $0.isSupportedMusicResource && $0.isDisplayable && ["album", "list", "playlist", "artist"].contains($0.resourceType?.lowercased() ?? "")
                }
                guard !covers.isEmpty else { return nil }
                return Creative(creativeId: creative.creativeId, creativeType: creative.creativeType,
                                uiElement: creative.uiElement, resources: covers)
            }
            if !songCreatives.isEmpty && !coverCreatives.isEmpty {
                let baseTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
                let songTitle = (baseTitle.isEmpty || baseTitle == "新歌新碟") ? "新歌速递" : baseTitle
                let hasAlbums = coverCreatives.contains { ($0.resources ?? []).contains { $0.resourceType?.lowercased() == "album" } }
                let coverTitle = hasAlbums ? "新碟上架" : baseTitle
                let songBlock = Block(
                    blockCode: "HOMEPAGE_BLOCK_NEW_ALBUM_NEW_SONG",
                    uiElement: Element(mainTitle: nil, subTitle: .init(title: songTitle), image: nil),
                    creatives: songCreatives
                )
                let coverBlock = Block(
                    blockCode: blockCode == "HOMEPAGE_BLOCK_NEW_ALBUM_NEW_SONG"
                        ? "HOMEPAGE_BLOCK_NEW_ALBUM_NEW_SONG_ALBUM"
                        : "\(blockCode)_COVERS",
                    uiElement: Element(mainTitle: nil, subTitle: .init(title: coverTitle), image: nil),
                    creatives: coverCreatives
                )
                return [songBlock, coverBlock].filter(\.hasDisplayableResources)
            }
            return hasDisplayableResources ? [self] : []
        }

        var contentIdentity: String { blockCode + "/" + (title.isEmpty ? creatives?.first?.creativeId ?? "" : title) }
        var id: String {
            if blockCode.hasPrefix("NEOMUSIC_") { return blockCode }
            let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let anchor = creatives?.first?.creativeId ?? resources.first?.id ?? ""
            let parts = [blockCode, trimmedTitle, anchor].filter { !$0.isEmpty }
            return parts.joined(separator: "/")
        }
        var title: String { uiElement?.subTitle?.title ?? uiElement?.mainTitle?.title ?? "" }
        var hasDisplayableResources: Bool { shelfKind != nil }
        var resources: [Resource] {
            var result: [Resource] = []
            var indices: [String: Int] = [:]
            for resource in (creatives ?? []).flatMap({ $0.resources ?? [] }) where resource.isSupportedMusicResource {
                if let index = indices[resource.id] {
                    if !result[index].isDisplayable, resource.isDisplayable { result[index] = resource }
                } else { indices[resource.id] = result.count; result.append(resource) }
            }
            return result
        }
    }
    struct Creative: Codable, Sendable, Equatable {
        let creativeId: String?
        let creativeType: String?
        let uiElement: Element?
        let resources: [Resource]?
    }
    struct Element: Codable, Sendable, Equatable {
        struct Title: Codable, Sendable, Equatable { let title: String? }
        struct Image: Codable, Sendable, Equatable { let imageUrl: String? }
        let mainTitle: Title?
        let subTitle: Title?
        let image: Image?
    }
    struct Resource: Codable, Sendable, Equatable, Identifiable {
        let resourceType: String?
        let resourceID: String?
        let uiElement: Element?
        let song: NeteaseMusicSong?
        var memoryMeta: NeteaseMemoryPlaylistMeta? = nil
        var seedSongIDs: [Int64]? = nil
        var id: String {
            let type = resourceType?.lowercased() ?? ""
            return (type == "playlist" ? "list" : type) + "/" + (resourceID ?? song.map { String($0.id) } ?? "")
        }
        var isDisplayable: Bool { !title.isEmpty && (resourceType?.lowercased() != "song" || song != nil) }
        var numericID: Int64? { resourceID.flatMap(Int64.init) }
        var resolvedSeedSongIDs: [Int64] {
            if let seedSongIDs, !seedSongIDs.isEmpty {
                return seedSongIDs
            }
            return NeteaseHomeFeed.parseNumericIDList(from: resourceID)
        }
        var isSupportedMusicResource: Bool {
            let type = resourceType?.lowercased() ?? ""
            if type == "placeholder" {
                return !(resourceID ?? "").isEmpty && !title.isEmpty
            }
            if type == "similarsong" || type == "similarartist" {
                return !resolvedSeedSongIDs.isEmpty && !title.isEmpty
            }
            guard let numericID, numericID > 0 else { return false }
            return ["song", "list", "playlist", "album", "artist"].contains(type)
        }
        var title: String { uiElement?.mainTitle?.title ?? song?.title ?? "" }
        var artworkURL: URL? { NeteaseMusicClient.url(uiElement?.image?.imageUrl) ?? song?.artworkURL }
        enum CodingKeys: String, CodingKey { case resourceType, resourceId, uiElement, resourceExtInfo, song, memoryMeta, seedSongIDs }
        private typealias FeedSong = NeteaseSongPayload.Home
        private struct Extra: Decodable {
            let songData: FeedSong?
            let song: FeedSong?
        }
        init(song: NeteaseMusicSong) {
            resourceType = "song"; resourceID = String(song.id); uiElement = nil; self.song = song; self.memoryMeta = nil; self.seedSongIDs = nil
        }
        init(resourceType: String?, resourceID: String?, uiElement: Element?, song: NeteaseMusicSong?, memoryMeta: NeteaseMemoryPlaylistMeta? = nil, seedSongIDs: [Int64]? = nil) {
            self.resourceType = resourceType
            self.resourceID = resourceID
            self.uiElement = uiElement
            self.song = song
            self.memoryMeta = memoryMeta
            self.seedSongIDs = seedSongIDs
        }
        init(resourceType: String, resourceID: String, title: String, subtitle: String?, image: String?, song: NeteaseMusicSong? = nil, memoryMeta: NeteaseMemoryPlaylistMeta? = nil, seedSongIDs: [Int64]? = nil) {
            self.resourceType = resourceType
            self.resourceID = resourceID
            self.uiElement = .init(
                mainTitle: .init(title: title),
                subTitle: subtitle.map { .init(title: $0) },
                image: image.map { .init(imageUrl: $0) }
            )
            self.song = song
            self.memoryMeta = memoryMeta
            self.seedSongIDs = seedSongIDs
        }
        func replacingImage(_ imageURL: String?) -> Resource {
            let updatedElement = Element(
                mainTitle: uiElement?.mainTitle,
                subTitle: uiElement?.subTitle,
                image: imageURL.map { .init(imageUrl: $0) }
            )
            return Resource(
                resourceType: resourceType,
                resourceID: resourceID,
                uiElement: updatedElement,
                song: song,
                memoryMeta: memoryMeta,
                seedSongIDs: seedSongIDs
            )
        }
        func attachingSong(_ enrichedSong: NeteaseMusicSong) -> Resource {
            Resource(
                resourceType: resourceType,
                resourceID: resourceID,
                uiElement: uiElement,
                song: enrichedSong,
                memoryMeta: memoryMeta,
                seedSongIDs: seedSongIDs
            )
        }
        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            resourceType = try c.decodeIfPresent(String.self, forKey: .resourceType)
            resourceID = (try? c.decode(String.self, forKey: .resourceId)) ?? (try? c.decode(Int64.self, forKey: .resourceId)).map(String.init)
            uiElement = try c.decodeIfPresent(Element.self, forKey: .uiElement)
            let extra = try? c.decode(Extra.self, forKey: .resourceExtInfo)
            song = (try? c.decode(NeteaseMusicSong.self, forKey: .song)) ?? extra?.songData?.model ?? extra?.song?.model
            memoryMeta = try c.decodeIfPresent(NeteaseMemoryPlaylistMeta.self, forKey: .memoryMeta)
            seedSongIDs = try c.decodeIfPresent([Int64].self, forKey: .seedSongIDs)
        }
        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encodeIfPresent(resourceType, forKey: .resourceType)
            try c.encodeIfPresent(resourceID, forKey: .resourceId)
            try c.encodeIfPresent(uiElement, forKey: .uiElement)
            try c.encodeIfPresent(song, forKey: .song)
            try c.encodeIfPresent(memoryMeta, forKey: .memoryMeta)
            try c.encodeIfPresent(seedSongIDs, forKey: .seedSongIDs)
        }
    }
    func merging(_ page: Self) -> Self {
        var result = blocks
        for block in page.blocks {
            if let index = result.firstIndex(where: { $0.contentIdentity == block.contentIdentity }) {
                let previous = result[index]
                let creatives = (previous.creatives ?? []) + (block.creatives ?? [])
                result[index] = Block(blockCode: previous.blockCode, uiElement: previous.uiElement ?? block.uiElement, creatives: creatives)
            }
            else { result.append(block) }
        }
        return .init(blocks: result, hasMore: page.hasMore, cursor: page.cursor, heroCards: heroCards ?? page.heroCards)
    }
}
