import Foundation

struct NeteaseDailySnapshot: Codable, Sendable, Identifiable {
    let id: String
    let date: String
    let songs: [NeteaseMusicSong]

    init(date: String, songs: [NeteaseMusicSong], id: String = UUID().uuidString) {
        self.id = id; self.date = date; self.songs = songs
    }
    private enum CodingKeys: String, CodingKey { case id, date, songs }
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        date = try values.decode(String.self, forKey: .date)
        songs = try values.decode([NeteaseMusicSong].self, forKey: .songs)
        id = try values.decodeIfPresent(String.self, forKey: .id) ?? date
    }
}

enum NeteaseHomeCategory: String, CaseIterable, Codable, Sendable {
    case likedSongs, songRecommendations, recommendedPlaylists, radarPlaylists
    case charts, followedArtists, scenePlaylists, newSongs
}

enum NeteaseHomeShelfKind: String, Codable, Sendable, Equatable {
    case songs
    case covers
}

enum NeteasePlaylistTitle {
    private static let editorialCreators: Set<String> = [
        "云音乐官方歌单", "云音乐私人雷达", "云音乐VIP", "云音乐游戏酱",
        "云音乐电音星球", "云音乐运动星球", "云音乐古典星球", "云音乐KPOP星球"
    ]

    static func display(_ title: String, creator: String, category: @autoclosure () -> NeteaseHomeCategory?) -> String {
        let isBar: (Character) -> Bool = { $0 == "|" || $0 == "｜" }
        guard let first = title.firstIndex(where: isBar) else { return title }
        let source = category()
        guard source == .radarPlaylists || source == .scenePlaylists || editorialCreators.contains(creator) else { return title }
        let left = title[..<first].trimmingCharacters(in: .whitespacesAndNewlines)
        let last = title.lastIndex(where: isBar) ?? first
        let right = title[title.index(after: last)...].trimmingCharacters(in: .whitespacesAndNewlines)
        if left.isEmpty { return right.isEmpty ? title : right }
        if right.isEmpty { return left }
        if right.hasSuffix("雷达") || right == "每日推荐" { return right }
        if source == .radarPlaylists && !left.hasSuffix("雷达") { return right }
        return left
    }
}

enum NeteaseHomeQuickAction: String, CaseIterable, Sendable {
    case dailySongs, hotSongs, heartMode, privateRadar, privateRoaming, similarSongs
}

enum NeteaseHomeQuickActionState: Equatable, Sendable {
    case loading
    case failed(String)
}

enum NeteaseHomeQuickActionResult: Sendable {
    case daily(NeteaseDailySnapshot)
    case playlist(NeteaseMusicPlaylist)
    case songs([NeteaseMusicSong])
    case roaming(id: UUID, songs: [NeteaseMusicSong])
}

enum NeteaseHomeActionError: LocalizedError {
    case loginRequired, noLikedSongs, noFavoritePlaylist, noCurrentOnlineSong, noRadar, noHotChart, emptySongs
    case requestFailed(String)
    var errorDescription: String? {
        switch self {
        case .loginRequired: "请先登录网易云音乐。"
        case .noLikedSongs: "喜欢歌曲后，就可以从你喜欢的音乐开始。"
        case .noFavoritePlaylist: "暂未读取到你的喜欢歌单，请刷新后重试。"
        case .noCurrentOnlineSong: "请先播放一首网易云歌曲，再查找相似歌曲。"
        case .noRadar: "你的首页暂时没有可用的雷达歌单。"
        case .noHotChart: "排行榜目录中暂时没有热歌榜。"
        case .emptySongs: "暂时没有可播放的歌曲，请稍后重试。"
        case .requestFailed(let message): message
        }
    }
}

/// Homepage resources follow the existing NeoDizzy/MeloX GPL-3.0 resource mapping.
struct NeteaseHomeFeed: Codable, Sendable, Equatable {
    var blocks: [Block]
    let hasMore: Bool?
    let cursor: String?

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
            "HOMEPAGE_VOICEBOOK_RCMD"
        ]

        private static let excludedCodeTokens: [String] = [
            "BANNER", "DRAGON_BALL", "CALENDAR", "TOPIC",
            "PODCAST", "VOICE", "VIDEO", "YUNCUN",
            "COMMENT", "LIVE", "KSONG", "AD_", "GAME"
        ]

        var kind: BlockKind? {
            switch blockCode {
            case "HOMEPAGE_BLOCK_TOPLIST": .charts
            case "HOMEPAGE_BLOCK_OLD_SUBSCRIBE_ARTIST_NEW": .followedArtists
            case "HOMEPAGE_BLOCK_NEW_ALBUM_NEW_SONG_ALBUM": .newReleases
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
            if normalizedTitle == "视频合辑" || normalizedTitle == "音乐日历" { return true }
            if normalizedTitle.contains("播客") || normalizedTitle.contains("有声书") { return true }
            return false
        }

        var category: NeteaseHomeCategory? {
            guard !isNonMusicBlock else { return nil }
            let normalizedTitle = title.filter { !$0.isWhitespace }
            switch blockCode {
            case "NEOMUSIC_NEW_SONGS": return .newSongs
            case "NEOMUSIC_RECOMMENDED_PLAYLISTS": return .recommendedPlaylists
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
            var songCount = 0
            var coverCount = 0
            for resource in resources where resource.isDisplayable {
                let type = resource.resourceType?.lowercased() ?? ""
                if type == "song" {
                    if resource.song != nil { songCount += 1 }
                } else if ["list", "playlist", "album", "artist"].contains(type) {
                    coverCount += 1
                }
            }
            guard songCount + coverCount > 0 else { return nil }
            if kind == .recommendedSongs || kind == .vipSongs || blockCode == "NEOMUSIC_NEW_SONGS" {
                return songCount > 0 ? .songs : nil
            }
            return songCount > 0 && songCount >= coverCount ? .songs : .covers
        }

        var expandedMusicBlocks: [Block] {
            guard !isNonMusicBlock else { return [] }
            guard blockCode == "HOMEPAGE_BLOCK_NEW_ALBUM_NEW_SONG",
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
                    blockCode: "HOMEPAGE_BLOCK_NEW_ALBUM_NEW_SONG_ALBUM",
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
        var id: String {
            let type = resourceType?.lowercased() ?? ""
            return (type == "playlist" ? "list" : type) + "/" + (resourceID ?? song.map { String($0.id) } ?? "")
        }
        var isDisplayable: Bool { !title.isEmpty && (resourceType?.lowercased() != "song" || song != nil) }
        var numericID: Int64? { resourceID.flatMap(Int64.init) }
        var isSupportedMusicResource: Bool {
            guard let numericID, numericID > 0 else { return false }
            return ["song", "list", "playlist", "album", "artist"].contains(resourceType?.lowercased() ?? "")
        }
        var title: String { uiElement?.mainTitle?.title ?? song?.title ?? "" }
        var artworkURL: URL? { NeteaseMusicClient.url(uiElement?.image?.imageUrl) ?? song?.artworkURL }
        enum CodingKeys: String, CodingKey { case resourceType, resourceId, uiElement, resourceExtInfo, song }
        private typealias FeedSong = NeteaseSongPayload.Home
        private struct Extra: Decodable {
            let songData: FeedSong?
            let song: FeedSong?
        }
        init(song: NeteaseMusicSong) {
            resourceType = "song"; resourceID = String(song.id); uiElement = nil; self.song = song
        }
        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            resourceType = try c.decodeIfPresent(String.self, forKey: .resourceType)
            resourceID = (try? c.decode(String.self, forKey: .resourceId)) ?? (try? c.decode(Int64.self, forKey: .resourceId)).map(String.init)
            uiElement = try c.decodeIfPresent(Element.self, forKey: .uiElement)
            let extra = try? c.decode(Extra.self, forKey: .resourceExtInfo)
            song = (try? c.decode(NeteaseMusicSong.self, forKey: .song)) ?? extra?.songData?.model ?? extra?.song?.model
        }
        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encodeIfPresent(resourceType, forKey: .resourceType)
            try c.encodeIfPresent(resourceID, forKey: .resourceId)
            try c.encodeIfPresent(uiElement, forKey: .uiElement)
            try c.encodeIfPresent(song, forKey: .song)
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
        return .init(blocks: result, hasMore: page.hasMore, cursor: page.cursor)
    }
}

extension NeteaseMusicClient {
    @concurrent func homeFeed(credential: NeteaseCredential?, refresh: Bool = false, cursor: String? = nil) async throws -> NeteaseHomeFeed {
        struct Response: Decodable { let data: NeteaseHomeFeed }
        var fields: [String: any Sendable] = ["refresh": refresh]
        if let cursor, !cursor.isEmpty { fields["cursor"] = cursor }
        let response: Response = try await read("/api/homepage/block/page", fields, credential)
        return response.data
    }

    #if DEBUG
    @concurrent func rawHomeFeedReport(credential: NeteaseCredential?) async throws -> String {
        var lines: [String] = [
            "登录状态：\(credential == nil ? "未登录（匿名）" : "已登录真实账号")"
        ]
        var cursor: String?
        var seenCursors = Set<String>()
        var pageIndex = 0
        var blockIndex = 0

        while pageIndex < 8 {
            try Task.checkCancellation()
            pageIndex += 1
            var fields: [String: any Sendable] = ["refresh": pageIndex == 1]
            if let cursor, !cursor.isEmpty { fields["cursor"] = cursor }
            let raw = try await transport.request(path: "/api/homepage/block/page", fields: fields, credential: credential, retryTLS: true)
            guard let root = try JSONSerialization.jsonObject(with: raw) as? [String: Any],
                  let data = root["data"] as? [String: Any] else {
                lines.append("第 \(pageIndex) 页：无法解析 data 字典")
                break
            }
            if pageIndex == 1 {
                let pageConfig = data["pageConfig"] as? [String: Any]
                let mode = (pageConfig?["homepageMode"] as? String) ?? "未知"
                lines.append("homepageMode：\(mode)")
                lines.append("data 顶层字段：\(data.keys.sorted().joined(separator: ", "))")
                lines.append("")
            }
            let blocks = (data["blocks"] as? [[String: Any]]) ?? []
            for block in blocks {
                blockIndex += 1
                let code = (block["blockCode"] as? String) ?? "(无代号)"
                let showType = (block["showType"] as? String) ?? "-"
                let ui = block["uiElement"] as? [String: Any]
                let subTitle = (ui?["subTitle"] as? [String: Any])?["title"] as? String
                let mainTitle = (ui?["mainTitle"] as? [String: Any])?["title"] as? String
                let title = subTitle ?? mainTitle ?? ""
                let creatives = (block["creatives"] as? [[String: Any]]) ?? []
                var resourceTypes: [String] = []
                var samples: [String] = []
                for creative in creatives {
                    if let cTitle = ((creative["uiElement"] as? [String: Any])?["mainTitle"] as? [String: Any])?["title"] as? String,
                       !cTitle.isEmpty, samples.count < 5, !samples.contains(cTitle) {
                        samples.append(cTitle)
                    }
                    let resources = (creative["resources"] as? [[String: Any]]) ?? []
                    for res in resources {
                        if let rt = res["resourceType"] as? String, !resourceTypes.contains(rt) {
                            resourceTypes.append(rt)
                        }
                        if let rTitle = ((res["uiElement"] as? [String: Any])?["mainTitle"] as? [String: Any])?["title"] as? String,
                           !rTitle.isEmpty, samples.count < 5, !samples.contains(rTitle) {
                            samples.append(rTitle)
                        }
                    }
                }
                let hasDSL = block["dslData"] != nil
                lines.append(String(format: "[%02d] P%d | %@ | showType=%@%@",
                                    blockIndex, pageIndex, code, showType, hasDSL ? " | 含dslData" : ""))
                lines.append("     标题：\(title.isEmpty ? "（无标题）" : title) | 资源类型：\(resourceTypes.isEmpty ? "-" : resourceTypes.joined(separator: ","))")
                if !samples.isEmpty {
                    lines.append("     样本：\(samples.joined(separator: " / "))")
                }
            }
            let hasMore = (data["hasMore"] as? Bool) == true
            let nextCursor = data["cursor"] as? String
            guard hasMore, let nextCursor, !nextCursor.isEmpty, seenCursors.insert(nextCursor).inserted else { break }
            cursor = nextCursor
        }
        return lines.joined(separator: "\n")
    }
    #endif
}
