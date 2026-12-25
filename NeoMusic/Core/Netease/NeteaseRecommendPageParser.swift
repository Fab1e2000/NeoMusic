import Foundation

nonisolated enum NeteaseRecommendPageParser {
    struct ParsedPage: Sendable {
        let heroCards: [NeteaseHomeFeed.HeroCard]
        let blocks: [NeteaseHomeFeed.Block]
        let hasMore: Bool
        let nextCursor: String?
        let blockCodeOrderList: String?
        let algDemoteBlockCodeOrderList: String?
        let callbackParameters: String?
        let rawPositionCodes: [String]
    }

    static let defaultFallbackOrder: [String] = [
        "PAGE_RECOMMEND_DAILY_RECOMMEND", "PAGE_RECOMMEND_FANS_GROUP_LEADER",
        "PAGE_RECOMMEND_VIP_SMALL_CARD", "PAGE_RECOMMEND_VIP_MODULE", "PAGE_RECOMMEND_BANNER_6",
        "PAGE_RECOMMEND_RADAR", "PAGE_RECOMMEND_BANNER_1", "PAGE_RECOMMEND_FEELING_PLAYLIST_LOCATION",
        "PAGE_RECOMMEND_SHORTCUT", "PAGE_RECOMMEND_SCENE_PLAYLIST_LOCATION", "PAGE_RECOMMEND_COMBINATION",
        "PAGE_RECOMMEND_SPECIAL_CLOUD_VILLAGE_PLAYLIST", "PAGE_RECOMMEND_SURVEY", "PAGE_RECOMMEND_FIRM_PLAYLIST",
        "PAGE_RECOMMEND_RANK", "PAGE_RECOMMEND_NEW_SONG_AND_ALBUM", "PAGE_RECOMMEND_RED_SIMILAR_SONG",
        "PAGE_RECOMMEND_MONTH_YEAR_PLAYLIST", "PAGE_RECOMMEND_PRIVATE_RCMD_SONG", "PAGE_RECOMMEND_ARTIST_TREND",
        "PAGE_RECOMMEND_PODCAST_RADIO_PROGRAM"
    ]

    private static let excludedPositionCodes: Set<String> = [
        "PAGE_RECOMMEND_SHORTCUT",
        "PAGE_RECOMMEND_INSPIRATION_PLAYLIST",
        "PAGE_RECOMMEND_SURVEY",
        "PAGE_RECOMMEND_FANS_GROUP_LEADER",
        "PAGE_RECOMMEND_VIP_SMALL_CARD",
        "PAGE_RECOMMEND_VIP_MODULE"
    ]

    private static let excludedPositionTokens: [String] = [
        "PODCAST", "AUDIOBOOK", "AUDIO_BOOK", "VOICE",
        "BANNER", "SURVEY", "FANS_GROUP", "VIP_", "AD_", "LIVE", "VIDEO", "GAME"
    ]

    static func cleanCoverURL(_ raw: String?) -> URL? {
        guard let raw, !raw.isEmpty else { return nil }
        let stripped: String
        if let queryIndex = raw.firstIndex(of: "?"), raw.contains("music.126.net") {
            stripped = String(raw[..<queryIndex])
        } else {
            stripped = raw
        }
        return NeteaseMusicClient.url(stripped)
    }

    static func parsePage(from data: Data) throws -> ParsedPage {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = root["data"] as? [String: Any] else {
            throw NeteaseAccountError.invalidResponse
        }
        let rawBlocks = (payload["blocks"] as? [[String: Any]]) ?? []
        var heroCards: [NeteaseHomeFeed.HeroCard] = []
        var blocks: [NeteaseHomeFeed.Block] = []
        var rawPositions: [String] = []

        for rawBlock in rawBlocks {
            guard let positionCode = rawBlock["positionCode"] as? String, !positionCode.isEmpty else { continue }
            rawPositions.append(positionCode)

            if positionCode == "PAGE_RECOMMEND_DAILY_RECOMMEND" {
                if let dsl = rawBlock["dslData"] as? [String: Any] {
                    heroCards.append(contentsOf: parseHeroCards(from: dsl))
                }
                continue
            }

            if isExcluded(positionCode: positionCode, rawBlock: rawBlock) {
                continue
            }

            guard let dsl = rawBlock["dslData"] as? [String: Any] else { continue }
            if let parsed = parseMusicBlock(positionCode: positionCode, dsl: dsl) {
                blocks.append(parsed)
            }
        }

        let hasMore = (payload["hasMore"] as? Bool) == true
        let cursorString: String? = {
            if let value = payload["cursor"] as? String, !value.isEmpty { return value }
            if let value = payload["cursor"] as? Int { return String(value) }
            if let value = payload["cursor"] as? Int64 { return String(value) }
            return nil
        }()

        return ParsedPage(
            heroCards: heroCards,
            blocks: blocks,
            hasMore: hasMore,
            nextCursor: cursorString,
            blockCodeOrderList: payload["blockCodeOrderList"] as? String,
            algDemoteBlockCodeOrderList: payload["algDemoteBlockCodeOrderList"] as? String,
            callbackParameters: payload["callbackParameters"] as? String,
            rawPositionCodes: rawPositions
        )
    }

    private static func isExcluded(positionCode: String, rawBlock: [String: Any]) -> Bool {
        let upper = positionCode.uppercased()
        if excludedPositionCodes.contains(upper) { return true }
        if excludedPositionTokens.contains(where: { upper.contains($0) }) { return true }
        if let nativeData = rawBlock["nativeData"] as? [String: Any], nativeData["banners"] != nil {
            return true
        }
        return false
    }

    private static func isAdIdentifier(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        if lower == "ad" || lower == "ads" || lower.contains("advert") || lower.contains("banner") || lower.contains("sponsor") {
            return true
        }
        let tokens = lower.split { !$0.isLetter && !$0.isNumber }
        return tokens.contains("ad") || tokens.contains("ads") || tokens.contains("banner")
    }

    private static func isExcludedHeroResource(_ item: [String: Any]) -> Bool {
        let type = (item["resourceType"] as? String ?? "").lowercased()
        let moduleType = (item["moduleType"] as? String ?? "").lowercased()
        let subTitle = (item["subTitle"] as? String ?? "")
        if type.contains("podcast") || type.contains("voice") || type.contains("dj") || isAdIdentifier(type) {
            return true
        }
        if moduleType.contains("podcast") || moduleType.contains("voice") || isAdIdentifier(moduleType) {
            return true
        }
        if subTitle.contains("播客") || subTitle.contains("有声书") || subTitle.contains("广告") {
            return true
        }
        return false
    }

    private static func parseHeroCards(from dsl: [String: Any]) -> [NeteaseHomeFeed.HeroCard] {
        guard let content = findContentNode(in: dsl, depth: 4),
              let resources = (content["resources"] ?? content["items"]) as? [[String: Any]] else {
            return []
        }
        var cards: [NeteaseHomeFeed.HeroCard] = []
        var seenIDs = Set<String>()
        var seenPrimaryDaily = false
        var seenStyleDaily = false
        for (index, item) in resources.enumerated() {
            if isExcludedHeroResource(item) { continue }
            let rawType = (item["resourceType"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let moduleType = (item["moduleType"] as? String ?? "").lowercased()
            let action = (item["action"] as? String ?? "").lowercased()
            let resourceID = stringValue(item["resourceId"]) ?? ""
            let title = (item["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let singleLine = (item["singleLineTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let subTitle = (item["subTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let cover = cleanCoverURL((item["coverImg"] as? String) ?? (item["coverUrl"] as? String))

            let kind: NeteaseHomeFeed.HeroCard.Kind
            let lowerType = rawType.lowercased()
            switch rawType {
            case _ where rawType == "dailySongs" || (lowerType.contains("daily") && lowerType.contains("song")):
                let isExplicitStyle = lowerType.contains("style")
                    || lowerType.contains("category")
                    || moduleType.contains("style")
                    || moduleType.contains("category")
                    || action.contains("style")
                    || action.contains("category")
                    || subTitle.contains("风格")
                    || title.contains("风格")
                    || singleLine.contains("风格")
                if isExplicitStyle || seenPrimaryDaily {
                    if seenStyleDaily { continue }
                    seenStyleDaily = true
                    kind = .styleDailySongs
                } else {
                    seenPrimaryDaily = true
                    kind = .dailySongs
                }
            case "star": kind = .heartMode
            case "fm": kind = .privateRoaming
            case "playList", "playlist", "list": kind = .playlist
            case "similarArtist": kind = .similarArtist
            case "similarSong": kind = .similarSong
            default: kind = .placeholder
            }

            let eyebrow = subTitle.isEmpty ? defaultEyebrow(for: kind) : subTitle
            let resolvedTitle = title.isEmpty ? eyebrow : title
            guard !resolvedTitle.isEmpty else { continue }
            let cardID = "\(kind.rawValue):\(resourceID.isEmpty ? String(index) : resourceID)"
            guard seenIDs.insert(cardID).inserted else { continue }
            let artists = parseHeroArtists(from: item, fallbackResourceID: resourceID, fallbackTitle: resolvedTitle, fallbackCover: cover)
            let seedSong = kind == .heartMode ? parseEmbeddedHeroSeedSong(from: item) : nil
            let seedSongID: Int64? = {
                if let seedSong { return seedSong.id }
                switch kind {
                case .heartMode:
                    if let ext = item["extInfo"] as? [String: Any], let id = int64Value(ext["songId"]), id > 0 {
                        return id
                    }
                    return nil
                case .privateRoaming:
                    if let id = int64Value(item["coverId"]) ?? int64Value(item["resourceId"]), id > 0 {
                        return id
                    }
                    return nil
                default:
                    return nil
                }
            }()
            cards.append(NeteaseHomeFeed.HeroCard(
                id: cardID,
                kind: kind,
                eyebrow: eyebrow,
                title: resolvedTitle,
                subtitle: singleLine,
                resourceID: resourceID,
                artworkURL: cover ?? artists?.first?.artworkURL,
                artists: artists,
                seedSongID: seedSongID,
                seedSong: seedSong
            ))
        }
        return cards
    }

    private static func parseEmbeddedHeroSeedSong(from item: [String: Any]) -> NeteaseMusicSong? {
        guard let ext = item["extInfo"] as? [String: Any],
              let playInfo = ext["firstSongPlayInfo"] as? [String: Any],
              let songData = playInfo["songData"] as? [String: Any],
              let id = int64Value(songData["id"]), id > 0 else {
            return nil
        }
        let title = (songData["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty else { return nil }
        let rawArtists = (songData["artists"] as? [[String: Any]]) ?? []
        let parsedArtists: [NeteaseArtistReference] = rawArtists.compactMap { artist in
            let name = (artist["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !name.isEmpty else { return nil }
            let artistID = int64Value(artist["id"]) ?? 0
            return NeteaseArtistReference(id: artistID, name: name)
        }
        let artistLine = parsedArtists.map(\.name).joined(separator: " / ")
        let albumDict = songData["album"] as? [String: Any]
        let albumName = (albumDict?["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let albumID = int64Value(albumDict?["id"]).flatMap { $0 > 0 ? $0 : nil }
        let artworkURL = cleanCoverURL((albumDict?["picUrl"] as? String) ?? (item["coverImg"] as? String))
        let durationMs = (songData["duration"] as? Double)
            ?? (songData["duration"] as? Int).map(Double.init)
            ?? (songData["duration"] as? Int64).map(Double.init)
            ?? 0
        let privilege = (playInfo["songPrivilege"] as? [String: Any]) ?? (songData["privilege"] as? [String: Any])
        let status = (privilege?["st"] as? Int)
            ?? (privilege?["st"] as? Int64).map(Int.init)
            ?? (songData["status"] as? Int)
            ?? (songData["st"] as? Int)
            ?? 0
        let isCloud = (privilege?["cs"] as? Bool == true)
            || (privilege?["cs"] as? Int ?? 0) != 0
            || (songData["cs"] as? Bool == true)
            || (songData["cs"] as? Int ?? 0) != 0
        let unavailable = status < 0 && !isCloud
        return NeteaseMusicSong(
            id: id,
            title: title,
            artist: artistLine,
            album: albumName,
            artworkURL: artworkURL,
            duration: max(0, durationMs / 1000.0),
            unavailable: unavailable,
            artists: parsedArtists.isEmpty ? nil : parsedArtists,
            albumID: albumID
        )
    }

    private static func parseHeroArtists(
        from item: [String: Any],
        fallbackResourceID: String,
        fallbackTitle: String,
        fallbackCover: URL?
    ) -> [NeteaseHomeFeed.HeroCard.ArtistBadge]? {
        if let ext = item["resourceExtInfo"] as? [String: Any],
           let rawArtists = ext["artists"] as? [[String: Any]] {
            var parsed: [NeteaseHomeFeed.HeroCard.ArtistBadge] = []
            var seen = Set<Int64>()
            for artist in rawArtists {
                guard let id = int64Value(artist["id"]), id > 0, seen.insert(id).inserted else { continue }
                let name = (artist["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let cover = cleanCoverURL((artist["imgUrl"] as? String) ?? (artist["picUrl"] as? String) ?? (artist["img1v1Url"] as? String))
                parsed.append(.init(id: id, name: name, artworkURL: cover))
            }
            if !parsed.isEmpty { return parsed }
        }
        guard (item["resourceType"] as? String) == "similarArtist" else { return nil }
        let ids = parseIDArray(from: fallbackResourceID)
        guard !ids.isEmpty else { return nil }
        let names = fallbackTitle
            .split(whereSeparator: { $0 == "、" || $0 == "," || $0 == "，" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return ids.enumerated().map { idx, id in
            .init(
                id: id,
                name: idx < names.count ? names[idx] : "",
                artworkURL: idx == 0 ? fallbackCover : nil
            )
        }
    }

    private static func parseIDArray(from raw: String) -> [Int64] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if let data = trimmed.data(using: .utf8),
           let array = try? JSONSerialization.jsonObject(with: data) as? [Any] {
            var seen = Set<Int64>()
            return array.compactMap(int64Value).filter { $0 > 0 && seen.insert($0).inserted }
        }
        var seen = Set<Int64>()
        return trimmed
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .split(separator: ",")
            .compactMap { Int64($0.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: "\"'")))) }
            .filter { $0 > 0 && seen.insert($0).inserted }
    }

    static func defaultEyebrow(for kind: NeteaseHomeFeed.HeroCard.Kind) -> String {
        switch kind {
        case .dailySongs: "每日推荐"
        case .styleDailySongs: "风格推荐"
        case .heartMode: "心动模式"
        case .privateRoaming: "私人漫游"
        case .playlist: "精选歌单"
        case .similarArtist: "相似艺人"
        case .similarSong: "相似歌曲"
        case .placeholder: "推荐"
        }
    }
}
