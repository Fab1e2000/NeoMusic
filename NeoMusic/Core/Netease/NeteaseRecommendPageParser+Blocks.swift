import Foundation

nonisolated extension NeteaseRecommendPageParser {
    private static func isRadarPlaylistItem(_ item: [String: Any]) -> Bool {
        if let moduleType = item["moduleType"] as? String,
           moduleType.lowercased().contains("radar") {
            return true
        }
        if let action = item["action"] as? String,
           action.lowercased().contains("radar") {
            return true
        }
        if let alg = item["alg"] as? String,
           alg.lowercased().contains("radar") {
            return true
        }
        for key in ["subTitle", "singleLineTitle", "tagText", "iconText", "label"] {
            if let value = item[key] as? String, value.contains("雷达") {
                return true
            }
        }
        if let labels = item["labelTexts"] as? [String],
           labels.contains(where: { $0.contains("雷达") }) {
            return true
        }
        if let ext = item["resourceExtInfo"] as? [String: Any] {
            if let coverText = ext["coverText"] as? [String],
               coverText.joined().contains("雷达") {
                return true
            }
            if let extAlg = ext["alg"] as? String, extAlg.lowercased().contains("radar") {
                return true
            }
            if let extTag = ext["tag"] as? String, extTag.contains("雷达") {
                return true
            }
        }
        return false
    }

    static func parseMusicBlock(positionCode: String, dsl: [String: Any]) -> NeteaseHomeFeed.Block? {
        if positionCode == "PAGE_RECOMMEND_ARTIST_TREND" {
            return parseArtistTrendBlock(positionCode: positionCode, dsl: dsl)
        }

        guard let contentNode = findContentNode(in: dsl, depth: 4) else { return nil }
        let title = extractTitle(positionCode: positionCode, dsl: dsl, content: contentNode)
        guard !title.isEmpty else { return nil }

        // 1. Grouped rows (may contain songs like PAGE_RECOMMEND_RED_SIMILAR_SONG
        //    OR playlists like PAGE_RECOMMEND_REAL_TIME_INTEREST_RCMD)
        if let innerContent = contentNode["content"] as? [String: Any],
           let groups = innerContent["items"] as? [[String: Any]] {
            var songCreatives: [NeteaseHomeFeed.Creative] = []
            var coverResources: [NeteaseHomeFeed.Resource] = []
            var seenCoverIDs = Set<String>()

            for (groupIndex, group) in groups.enumerated() {
                let rawItems = (group["items"] as? [[String: Any]]) ?? []
                var groupSongs: [NeteaseHomeFeed.Resource] = []
                for itemDict in rawItems {
                    let rawType = (itemDict["resourceType"] as? String ?? "").lowercased()
                    if rawType.contains("podcast") || rawType.contains("dj") || rawType.contains("voice") {
                        continue
                    }
                    let action = (itemDict["action"] as? String ?? "").lowercased()
                    guard let numericID = int64Value(itemDict["resourceId"]), numericID > 0 else { continue }
                    let itemTitle = (itemDict["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    guard !itemTitle.isEmpty else { continue }
                    let coverURL = cleanCoverURL((itemDict["coverUrl"] as? String) ?? (itemDict["coverImg"] as? String))

                    let isPlaylist = ["playlist", "list", "toplist"].contains(rawType)
                        || action.contains("playlist/detail")
                        || action.hasPrefix("orpheus://playlist/")
                    if isPlaylist {
                        if positionCode != "PAGE_RECOMMEND_RADAR" && isRadarPlaylistItem(itemDict) {
                            continue
                        }
                        let key = "list:\(numericID)"
                        guard seenCoverIDs.insert(key).inserted else { continue }
                        let sub = (itemDict["subTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        coverResources.append(NeteaseHomeFeed.Resource(
                            resourceType: "list",
                            resourceID: String(numericID),
                            title: itemTitle,
                            subtitle: sub.isEmpty ? nil : sub,
                            image: coverURL?.absoluteString
                        ))
                    } else if rawType == "album" || rawType == "artist" {
                        let key = "\(rawType):\(numericID)"
                        guard seenCoverIDs.insert(key).inserted else { continue }
                        let sub = (itemDict["subTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        coverResources.append(NeteaseHomeFeed.Resource(
                            resourceType: rawType,
                            resourceID: String(numericID),
                            title: itemTitle,
                            subtitle: sub.isEmpty ? nil : sub,
                            image: coverURL?.absoluteString
                        ))
                    } else if rawType.isEmpty || rawType == "song" {
                        let artist = (itemDict["artistName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let song = NeteaseMusicSong(
                            id: numericID,
                            title: itemTitle,
                            artist: artist,
                            album: "",
                            artworkURL: coverURL,
                            duration: 0
                        )
                        groupSongs.append(NeteaseHomeFeed.Resource(song: song))
                    }
                }
                if !groupSongs.isEmpty {
                    songCreatives.append(NeteaseHomeFeed.Creative(
                        creativeId: "\(positionCode)#\(groupIndex)",
                        creativeType: "songGroup",
                        uiElement: nil,
                        resources: groupSongs
                    ))
                }
            }
            if !coverResources.isEmpty && songCreatives.isEmpty {
                return NeteaseHomeFeed.Block(
                    blockCode: positionCode,
                    uiElement: .init(mainTitle: nil, subTitle: .init(title: title), image: nil),
                    creatives: [.init(creativeId: positionCode, creativeType: nil, uiElement: nil, resources: coverResources)]
                )
            }
            guard !songCreatives.isEmpty else { return nil }
            return NeteaseHomeFeed.Block(
                blockCode: positionCode,
                uiElement: .init(mainTitle: nil, subTitle: .init(title: title), image: nil),
                creatives: songCreatives
            )
        }

        // 2. Flat resources/items shelf (playlists, toplists, or unimplemented card styles -> placeholder)
        guard let rawResources = (contentNode["resources"] ?? contentNode["items"]) as? [[String: Any]],
              !rawResources.isEmpty else {
            return nil
        }

        let isRadar = positionCode == "PAGE_RECOMMEND_RADAR"
        let isMemory = positionCode == NeteaseMemoryPlaylist.blockCode
        var parsedResources: [NeteaseHomeFeed.Resource] = []
        var placeholderResources: [NeteaseHomeFeed.Resource] = []

        for (idx, item) in rawResources.enumerated() {
            let rawType = (item["resourceType"] as? String ?? "").lowercased()
            if rawType.contains("podcast") || rawType.contains("dj") || rawType.contains("voice") { continue }
            let rawID = stringValue(item["resourceId"]) ?? ""
            let rawTitle = (item["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawSub = (item["subTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let cover = cleanCoverURL((item["coverImg"] as? String) ?? (item["coverUrl"] as? String))?.absoluteString

            if ["playlist", "list", "toplist"].contains(rawType),
               let numericID = Int64(rawID), numericID > 0 {
                if !isRadar && isRadarPlaylistItem(item) {
                    continue
                }
                if isMemory {
                    let memoryMeta = parseMemoryPlaylistMeta(from: item)
                    let descriptor = NeteaseMemoryPlaylist.parseDescriptor(
                        rawTitle: memoryMeta.rawTitle ?? rawTitle,
                        creator: "",
                        blockCode: positionCode,
                        meta: memoryMeta
                    )
                    let displayTitle = descriptor?.title ?? (rawTitle.isEmpty ? NeteaseMemoryPlaylist.defaultEyebrow : rawTitle)
                    let subtitle = memoryMeta.artistsText ?? (rawSub.isEmpty ? nil : rawSub)
                    parsedResources.append(NeteaseHomeFeed.Resource(
                        resourceType: "list",
                        resourceID: String(numericID),
                        title: displayTitle,
                        subtitle: subtitle,
                        image: cover,
                        memoryMeta: memoryMeta
                    ))
                    continue
                }
                let displayTitle: String
                if isRadar,
                   let ext = item["resourceExtInfo"] as? [String: Any],
                   let coverText = ext["coverText"] as? [String],
                   !coverText.isEmpty {
                    let joined = coverText.joined().trimmingCharacters(in: .whitespacesAndNewlines)
                    displayTitle = joined.isEmpty ? rawTitle : joined
                } else {
                    displayTitle = rawTitle
                }
                guard !displayTitle.isEmpty else { continue }
                let subtitle = isRadar ? "NeoMusic 私人雷达" : (rawSub.isEmpty ? nil : NeteaseBrandText.display(rawSub))
                parsedResources.append(NeteaseHomeFeed.Resource(
                    resourceType: "list",
                    resourceID: String(numericID),
                    title: displayTitle,
                    subtitle: subtitle,
                    image: cover
                ))
            } else if rawType == "album" || rawType == "artist",
                      let numericID = Int64(rawID), numericID > 0, !rawTitle.isEmpty {
                parsedResources.append(NeteaseHomeFeed.Resource(
                    resourceType: rawType,
                    resourceID: String(numericID),
                    title: rawTitle,
                    subtitle: rawSub.isEmpty ? nil : rawSub,
                    image: cover
                ))
            } else if !rawTitle.isEmpty {
                placeholderResources.append(NeteaseHomeFeed.Resource(
                    resourceType: "placeholder",
                    resourceID: rawID.isEmpty ? "\(positionCode)#\(idx)" : rawID,
                    title: rawTitle,
                    subtitle: rawSub.isEmpty ? nil : rawSub,
                    image: cover
                ))
            }
        }

        if !parsedResources.isEmpty {
            return NeteaseHomeFeed.Block(
                blockCode: positionCode,
                uiElement: .init(mainTitle: nil, subTitle: .init(title: title), image: nil),
                creatives: [.init(creativeId: positionCode, creativeType: nil, uiElement: nil, resources: parsedResources)]
            )
        }

        if !placeholderResources.isEmpty {
            return NeteaseHomeFeed.Block(
                blockCode: positionCode,
                uiElement: .init(mainTitle: nil, subTitle: .init(title: title), image: nil),
                creatives: [.init(creativeId: positionCode, creativeType: "placeholder", uiElement: nil, resources: placeholderResources)]
            )
        }

        return nil
    }

    private static func parseMemoryPlaylistMeta(from item: [String: Any]) -> NeteaseMemoryPlaylistMeta {
        var containers: [[String: Any]] = [item]
        for key in ["extInfo", "resourceExtInfo", "uiElement", "extraMap", "trackExtInfo", "ext"] {
            if let dict = item[key] as? [String: Any] {
                containers.append(dict)
            }
        }
        let rawTitle = (item["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let eyebrow = rawTitle.isEmpty ? NeteaseMemoryPlaylist.defaultEyebrow : rawTitle

        var year: Int?
        var month: Int?
        var isAnnual = false
        var rawPlaylistTitle: String?
        var artistsText: String?

        let yearKeys = ["year", "yearText", "yearStr", "reportYear", "memoryYear"]
        let monthKeys = ["month", "monthNum", "monthText", "monthStr", "monthEn", "enMonth", "monthName"]
        let dateTextKeys = ["date", "dateText", "timeText", "time", "specialText", "badge", "label", "mainTitle", "playlistName", "name", "singleLineTitle", "subTitle"]
        let artistKeys = ["subTitle", "singleLineTitle", "desc", "description", "artistNames", "artistsText", "bottomText"]

        for dict in containers {
            if year == nil {
                for key in yearKeys {
                    if let num = int64Value(dict[key]), (2010...2099).contains(Int(num)) {
                        year = Int(num)
                        break
                    }
                    if let str = dict[key] as? String, let parsed = NeteaseMemoryPlaylist.extractYear(from: str) {
                        year = parsed
                        break
                    }
                }
            }
            if month == nil {
                for key in monthKeys {
                    if let num = int64Value(dict[key]), (1...12).contains(Int(num)) {
                        month = Int(num)
                        break
                    }
                    if let str = dict[key] as? String {
                        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                        if let exact = Int(trimmed), (1...12).contains(exact) {
                            month = exact
                            break
                        }
                        if let parsed = NeteaseMemoryPlaylist.extractMonth(from: trimmed) {
                            month = parsed
                            break
                        }
                    }
                }
            }
            if let coverText = dict["coverText"] as? [String] {
                let joined = coverText.joined(separator: " ")
                if year == nil { year = NeteaseMemoryPlaylist.extractYear(from: joined) }
                if month == nil { month = NeteaseMemoryPlaylist.extractMonth(from: joined) }
                if joined.contains("年度") || joined.contains("年报") { isAnnual = true }
            }
            for key in dateTextKeys {
                guard let str = dict[key] as? String else { continue }
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                if rawPlaylistTitle == nil, (trimmed.contains("月歌单") || trimmed.contains("年度报告")) {
                    rawPlaylistTitle = trimmed
                }
                if year == nil { year = NeteaseMemoryPlaylist.extractYear(from: trimmed) }
                if month == nil { month = NeteaseMemoryPlaylist.extractMonth(from: trimmed) }
                if trimmed.contains("年度") || trimmed.contains("年报") { isAnnual = true }
            }
            if artistsText == nil {
                if let rawArtists = dict["artists"] as? [[String: Any]] {
                    let names = rawArtists.compactMap { ($0["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                    if !names.isEmpty { artistsText = names.joined(separator: "、") }
                } else if let rawArtists = dict["artists"] as? [String] {
                    let names = rawArtists.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                    if !names.isEmpty { artistsText = names.joined(separator: "、") }
                } else {
                    for key in artistKeys {
                        guard let str = dict[key] as? String else { continue }
                        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty,
                              trimmed != NeteaseMemoryPlaylist.defaultEyebrow,
                              trimmed != NeteaseMemoryPlaylist.creatorName,
                              !trimmed.hasPrefix("每月"),
                              !trimmed.contains("月歌单"),
                              !trimmed.contains("年度报告") else { continue }
                        if Int(trimmed) == nil {
                            artistsText = trimmed
                            break
                        }
                    }
                }
            }
        }

        if let action = item["action"] as? String, !action.isEmpty {
            if year == nil { year = NeteaseMemoryPlaylist.extractYear(from: action) }
            if month == nil { month = NeteaseMemoryPlaylist.extractMonth(from: action) }
        }
        if !isAnnual, month == nil, year != nil {
            isAnnual = true
        }

        return NeteaseMemoryPlaylistMeta(
            year: year,
            month: month,
            isAnnual: isAnnual,
            eyebrow: eyebrow,
            artistsText: artistsText,
            rawTitle: rawPlaylistTitle
        )
    }

    private static func parseArtistTrendBlock(positionCode: String, dsl: [String: Any]) -> NeteaseHomeFeed.Block? {
        var title = ""
        var rawItems: [[String: Any]] = []
        for value in dsl.values {
            guard let dict = value as? [String: Any] else { continue }
            if title.isEmpty, let blockTitle = dict["blockTitle"] as? String, !blockTitle.isEmpty {
                title = blockTitle
            }
            if rawItems.isEmpty, let items = dict["items"] as? [[String: Any]], !items.isEmpty {
                rawItems = items
            }
        }
        if title.isEmpty { title = "你关注的艺人新动向" }
        guard !rawItems.isEmpty else { return nil }
        let resources: [NeteaseHomeFeed.Resource] = rawItems.compactMap { item in
            let rawType = (item["resourceType"] as? String ?? "").lowercased()
            if rawType.contains("podcast") || rawType.contains("dj") || rawType.contains("voice") { return nil }
            guard let numericID = int64Value(item["resourceId"]), numericID > 0 else { return nil }
            let itemTitle = (item["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !itemTitle.isEmpty else { return nil }
            let artist = (item["subTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let coverURL = cleanCoverURL((item["coverUrl"] as? String) ?? (item["coverImg"] as? String))

            switch rawType {
            case "album":
                return NeteaseHomeFeed.Resource(
                    resourceType: "album",
                    resourceID: String(numericID),
                    title: itemTitle,
                    subtitle: artist.isEmpty ? nil : artist,
                    image: coverURL?.absoluteString
                )
            case "song":
                let song = NeteaseMusicSong(
                    id: numericID,
                    title: itemTitle,
                    artist: artist,
                    album: "",
                    artworkURL: coverURL,
                    duration: 0
                )
                return NeteaseHomeFeed.Resource(song: song)
            case "playlist", "list", "toplist":
                return NeteaseHomeFeed.Resource(
                    resourceType: "list",
                    resourceID: String(numericID),
                    title: itemTitle,
                    subtitle: artist.isEmpty ? nil : artist,
                    image: coverURL?.absoluteString
                )
            case "artist":
                return NeteaseHomeFeed.Resource(
                    resourceType: "artist",
                    resourceID: String(numericID),
                    title: itemTitle,
                    subtitle: artist.isEmpty ? nil : artist,
                    image: coverURL?.absoluteString
                )
            default:
                return nil
            }
        }
        guard !resources.isEmpty else { return nil }
        return NeteaseHomeFeed.Block(
            blockCode: positionCode,
            uiElement: .init(mainTitle: nil, subTitle: .init(title: title), image: nil),
            creatives: [.init(creativeId: positionCode, creativeType: nil, uiElement: nil, resources: resources)]
        )
    }

    static func findContentNode(in node: [String: Any], depth: Int) -> [String: Any]? {
        if node["resources"] is [[String: Any]] || node["items"] is [[String: Any]] || node["content"] is [String: Any] {
            return node
        }
        guard depth > 0 else { return nil }
        if let blockResource = node["blockResource"] as? [String: Any],
           let found = findContentNode(in: blockResource, depth: depth - 1) {
            return found
        }
        let ignoredKeys: Set<String> = ["header", "extInfo", "track", "log", "client"]
        for key in node.keys.sorted() where !ignoredKeys.contains(key) {
            if let child = node[key] as? [String: Any],
               let found = findContentNode(in: child, depth: depth - 1) {
                return found
            }
        }
        return nil
    }

    private static func extractTitle(positionCode: String, dsl: [String: Any], content: [String: Any]) -> String {
        let candidates: [String?] = [
            (content["header"] as? [String: Any])?["title"] as? String,
            content["title"] as? String,
            (dsl["header"] as? [String: Any])?["title"] as? String,
            dsl["title"] as? String
        ]
        for candidate in candidates {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        if positionCode == "PAGE_RECOMMEND_RADAR" { return "雷达歌单" }
        if positionCode == "PAGE_RECOMMEND_RANK" { return "排行榜" }
        return ""
    }

    static func stringValue(_ raw: Any?) -> String? {
        if let str = raw as? String, !str.isEmpty { return str }
        if let num = raw as? Int64 { return String(num) }
        if let num = raw as? Int { return String(num) }
        if let num = raw as? NSNumber { return num.stringValue }
        return nil
    }

    static func int64Value(_ raw: Any?) -> Int64? {
        if let num = raw as? Int64 { return num }
        if let num = raw as? Int { return Int64(num) }
        if let str = raw as? String { return Int64(str) }
        if let num = raw as? NSNumber { return num.int64Value }
        return nil
    }

    static func enrichSongs(in blocks: [NeteaseHomeFeed.Block], lookup: [Int64: NeteaseMusicSong]) -> [NeteaseHomeFeed.Block] {
        guard !lookup.isEmpty else { return blocks }
        return blocks.map { block in
            guard let creatives = block.creatives,
                  creatives.contains(where: { ($0.resources ?? []).contains(where: { $0.song != nil }) }) else {
                return block
            }
            let updatedCreatives = creatives.map { creative -> NeteaseHomeFeed.Creative in
                let updatedResources = (creative.resources ?? []).map { resource -> NeteaseHomeFeed.Resource in
                    guard let song = resource.song, let enriched = lookup[song.id] else { return resource }
                    return NeteaseHomeFeed.Resource(song: enriched)
                }
                return NeteaseHomeFeed.Creative(
                    creativeId: creative.creativeId,
                    creativeType: creative.creativeType,
                    uiElement: creative.uiElement,
                    resources: updatedResources
                )
            }
            return NeteaseHomeFeed.Block(blockCode: block.blockCode, uiElement: block.uiElement, creatives: updatedCreatives)
        }
    }
}
