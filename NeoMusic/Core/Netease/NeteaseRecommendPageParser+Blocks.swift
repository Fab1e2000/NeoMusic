import Foundation

nonisolated extension NeteaseRecommendPageParser {
    static func parseMusicBlock(positionCode: String, dsl: [String: Any]) -> NeteaseHomeFeed.Block? {
        if positionCode == "PAGE_RECOMMEND_ARTIST_TREND" {
            return parseArtistTrendBlock(positionCode: positionCode, dsl: dsl)
        }
        if positionCode == "PAGE_RECOMMEND_MUSIC_FM_LIST" {
            return parseMusicFMListBlock(positionCode: positionCode, dsl: dsl)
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
            var combinedCreatives = songCreatives
            if !coverResources.isEmpty {
                combinedCreatives.append(.init(
                    creativeId: "\(positionCode)#covers",
                    creativeType: nil,
                    uiElement: nil,
                    resources: coverResources
                ))
            }
            return NeteaseHomeFeed.Block(
                blockCode: positionCode,
                uiElement: .init(mainTitle: nil, subTitle: .init(title: title), image: nil),
                creatives: combinedCreatives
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
                    let memoryCover = cover ?? extractFMItemCoverURL(from: item)?.absoluteString
                    parsedResources.append(NeteaseHomeFeed.Resource(
                        resourceType: "list",
                        resourceID: String(numericID),
                        title: displayTitle,
                        subtitle: subtitle,
                        image: memoryCover,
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

        var year: Int? = NeteaseMemoryPlaylist.extractYear(from: rawTitle)
        var month: Int?
        var isAnnual = rawTitle.contains("年度") || rawTitle.contains("年报")
        var rawPlaylistTitle: String? = (rawTitle.contains("月歌单") || rawTitle.contains("年度报告")) ? rawTitle : nil
        var artistsText: String?

        let yearKeys = ["year", "yearText", "yearStr", "reportYear", "memoryYear"]
        let monthKeys = ["month", "monthNum", "monthText", "monthStr", "monthEn", "enMonth", "monthName"]
        let explicitDateKeys = ["date", "dateText", "timeText", "time", "badge", "label"]
        let titleKeys = ["specialText", "mainTitle", "playlistName", "name"]
        let subtitleKeys = ["singleLineTitle", "subTitle"]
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
            if let coverText = dict["coverText"] as? [String] {
                let joined = coverText.joined(separator: " ")
                if year == nil { year = NeteaseMemoryPlaylist.extractYear(from: joined) }
                if joined.contains("年度") || joined.contains("年报") { isAnnual = true }
            }
            for key in explicitDateKeys + titleKeys + subtitleKeys {
                guard let str = dict[key] as? String else { continue }
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                if rawPlaylistTitle == nil, (trimmed.contains("月歌单") || trimmed.contains("年度报告")) {
                    rawPlaylistTitle = trimmed
                }
                if year == nil { year = NeteaseMemoryPlaylist.extractYear(from: trimmed) }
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

        if !isAnnual {
            for dict in containers where month == nil {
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
                        if let parsed = NeteaseMemoryPlaylist.extractMonth(from: trimmed, allowEnglish: true) {
                            month = parsed
                            break
                        }
                    }
                }
            }
            for dict in containers where month == nil {
                if let coverText = dict["coverText"] as? [String] {
                    let joined = coverText.joined(separator: " ")
                    month = NeteaseMemoryPlaylist.extractMonth(from: joined, allowEnglish: true)
                }
                if month == nil {
                    for key in explicitDateKeys {
                        guard let str = dict[key] as? String else { continue }
                        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                        if let parsed = NeteaseMemoryPlaylist.extractMonth(from: trimmed, allowEnglish: true) {
                            month = parsed
                            break
                        }
                    }
                }
            }
            for dict in containers where month == nil {
                for key in titleKeys + subtitleKeys {
                    guard let str = dict[key] as? String else { continue }
                    let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let parsed = NeteaseMemoryPlaylist.extractMonth(from: trimmed, allowEnglish: false) {
                        month = parsed
                        break
                    }
                }
            }
        }

        if let action = item["action"] as? String, !action.isEmpty {
            if year == nil { year = NeteaseMemoryPlaylist.extractYear(from: action) }
            if !isAnnual, month == nil { month = NeteaseMemoryPlaylist.extractMonth(from: action, allowEnglish: false) }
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

    private static func parseMusicFMListBlock(positionCode: String, dsl: [String: Any]) -> NeteaseHomeFeed.Block? {
        guard let contentNode = findContentNode(in: dsl, depth: 4) else { return nil }
        let extractedTitle = extractTitle(positionCode: positionCode, dsl: dsl, content: contentNode)
        let title = extractedTitle.isEmpty ? "从你喜欢的歌曲开始漫游" : extractedTitle

        let rawItems: [[String: Any]]
        if let flat = (contentNode["resources"] ?? contentNode["items"]) as? [[String: Any]], !flat.isEmpty {
            rawItems = flat
        } else if let inner = contentNode["content"] as? [String: Any],
                  let groups = inner["items"] as? [[String: Any]] {
            rawItems = groups.flatMap { ($0["items"] as? [[String: Any]]) ?? [$0] }
        } else {
            return nil
        }

        var resources: [NeteaseHomeFeed.Resource] = []
        var seenIDs = Set<String>()

        for item in rawItems {
            let rawType = (item["resourceType"] as? String ?? "").lowercased()
            if rawType.contains("podcast") || rawType.contains("dj") || rawType.contains("voice") { continue }
            let rawTitle = (item["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !rawTitle.isEmpty else { continue }
            let rawSub = (item["subTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? (item["singleLineTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? ""
            let cover = extractFMItemCoverURL(from: item)?.absoluteString
            let action = (item["action"] as? String ?? "").lowercased()

            let isExplicitPlaylist = ["playlist", "list", "toplist"].contains(rawType)
                && !action.contains("radio")
                && !action.contains("fm")
                && !action.contains("roam")
            if isExplicitPlaylist, let numericID = int64Value(item["resourceId"]), numericID > 0 {
                let key = "list:\(numericID)"
                guard seenIDs.insert(key).inserted else { continue }
                resources.append(NeteaseHomeFeed.Resource(
                    resourceType: "list",
                    resourceID: String(numericID),
                    title: rawTitle,
                    subtitle: rawSub.isEmpty ? nil : NeteaseBrandText.display(rawSub),
                    image: cover
                ))
                continue
            }

            if rawType == "similarartist" {
                let artistIDs = extractFMSeedIDs(from: item)
                guard !artistIDs.isEmpty else { continue }
                let idString = artistIDs.map(String.init).joined(separator: ",")
                guard seenIDs.insert("similarArtist:\(idString)").inserted else { continue }
                resources.append(NeteaseHomeFeed.Resource(
                    resourceType: "similarArtist",
                    resourceID: idString,
                    title: rawTitle,
                    subtitle: rawSub.isEmpty ? nil : NeteaseBrandText.display(rawSub),
                    image: cover,
                    seedSongIDs: artistIDs
                ))
                continue
            }

            let songIDs = extractFMSeedIDs(from: item)
            guard !songIDs.isEmpty else { continue }
            let idString = songIDs.map(String.init).joined(separator: ",")
            guard seenIDs.insert("similarSong:\(idString)").inserted else { continue }
            resources.append(NeteaseHomeFeed.Resource(
                resourceType: "similarSong",
                resourceID: idString,
                title: rawTitle,
                subtitle: rawSub.isEmpty ? nil : NeteaseBrandText.display(rawSub),
                image: cover,
                seedSongIDs: songIDs
            ))
        }

        guard !resources.isEmpty else { return nil }
        return NeteaseHomeFeed.Block(
            blockCode: positionCode,
            uiElement: .init(mainTitle: nil, subTitle: .init(title: title), image: nil),
            creatives: [.init(creativeId: positionCode, creativeType: nil, uiElement: nil, resources: resources)]
        )
    }

    private static func extractFMItemCoverURL(from item: [String: Any]) -> URL? {
        let directKeys = ["coverImg", "coverUrl", "picUrl", "imageUrl", "bgImg", "backgroundUrl", "backgroundImg"]
        for key in directKeys {
            if let url = cleanCoverURL(item[key] as? String) { return url }
        }
        for arrayKey in ["coverImgs", "images"] {
            if let urls = item[arrayKey] as? [String] {
                for raw in urls {
                    if let url = cleanCoverURL(raw) { return url }
                }
            }
        }
        for nestedKey in ["extInfo", "resourceExtInfo", "uiElement", "extraMap", "trackExtInfo", "ext"] {
            guard let dict = item[nestedKey] as? [String: Any] else { continue }
            for key in directKeys {
                if let url = cleanCoverURL(dict[key] as? String) { return url }
            }
            if let playInfo = dict["firstSongPlayInfo"] as? [String: Any],
               let songData = playInfo["songData"] as? [String: Any],
               let album = (songData["album"] as? [String: Any]) ?? (songData["al"] as? [String: Any]),
               let url = cleanCoverURL(album["picUrl"] as? String) {
                return url
            }
            for listKey in ["songs", "songList", "songDataList"] {
                guard let songs = dict[listKey] as? [[String: Any]], let first = songs.first else { continue }
                if let album = (first["album"] as? [String: Any]) ?? (first["al"] as? [String: Any]),
                   let url = cleanCoverURL(album["picUrl"] as? String) {
                    return url
                }
                if let url = cleanCoverURL((first["picUrl"] as? String) ?? (first["coverUrl"] as? String)) {
                    return url
                }
            }
        }
        return nil
    }

    private static func extractFMSeedIDs(from item: [String: Any]) -> [Int64] {
        var result: [Int64] = []
        var seen = Set<Int64>()
        func append(_ ids: [Int64]) {
            for id in ids where id > 0 && seen.insert(id).inserted {
                result.append(id)
            }
        }
        func parseAnyIDs(_ raw: Any?) -> [Int64] {
            if let id = int64Value(raw), id > 0 { return [id] }
            if let str = raw as? String { return NeteaseHomeFeed.parseNumericIDList(from: str) }
            if let arr = raw as? [Any] {
                return arr.compactMap { entry -> Int64? in
                    if let id = int64Value(entry), id > 0 { return id }
                    if let dict = entry as? [String: Any] {
                        return int64Value(dict["id"]) ?? int64Value(dict["songId"]) ?? int64Value(dict["resourceId"])
                    }
                    return nil
                }
            }
            return []
        }

        let rawType = (item["resourceType"] as? String ?? "").lowercased()
        let isPlaylistTyped = ["playlist", "list", "toplist"].contains(rawType)

        if !isPlaylistTyped {
            append(parseAnyIDs(item["resourceId"]))
        }
        for key in ["songIds", "sourceIds", "songId", "musicId"] {
            append(parseAnyIDs(item[key]))
        }

        if result.isEmpty, let action = item["action"] as? String, !action.isEmpty {
            append(extractIDsFromAction(action))
        }

        for nestedKey in ["extInfo", "resourceExtInfo", "extraMap", "trackExtInfo", "ext"] {
            guard let dict = item[nestedKey] as? [String: Any] else { continue }
            for key in ["songIds", "sourceIds", "songId", "musicId"] {
                append(parseAnyIDs(dict[key]))
            }
            if let playInfo = dict["firstSongPlayInfo"] as? [String: Any],
               let songData = playInfo["songData"] as? [String: Any] {
                append(parseAnyIDs(songData["id"]))
            }
            for listKey in ["songs", "songList", "songDataList"] {
                append(parseAnyIDs(dict[listKey]))
            }
        }

        if isPlaylistTyped, result.isEmpty {
            append(parseAnyIDs(item["resourceId"]))
        }

        if result.isEmpty {
            append(parseAnyIDs(item["coverId"]))
        }
        return result
    }

    private static func extractIDsFromAction(_ action: String) -> [Int64] {
        var result: [Int64] = []
        var seen = Set<Int64>()
        let preferredKeys: Set<String> = ["sourceids", "songids", "songid", "musicid"]
        let fallbackKeys: Set<String> = ["id", "targetid"]
        if let components = URLComponents(string: action), let queryItems = components.queryItems {
            for keySet in [preferredKeys, fallbackKeys] {
                for query in queryItems where keySet.contains(query.name.lowercased()) {
                    guard let value = query.value?.removingPercentEncoding ?? query.value else { continue }
                    for id in NeteaseHomeFeed.parseNumericIDList(from: value) where id > 0 && seen.insert(id).inserted {
                        result.append(id)
                    }
                }
                if !result.isEmpty { break }
            }
        }
        return result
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
                  creatives.contains(where: { creative in
                      (creative.resources ?? []).contains { resource in
                          resource.song != nil || resource.resourceType?.lowercased() == "similarsong"
                      }
                  }) else {
                return block
            }
            let updatedCreatives = creatives.map { creative -> NeteaseHomeFeed.Creative in
                let updatedResources = (creative.resources ?? []).map { resource -> NeteaseHomeFeed.Resource in
                    if let song = resource.song, let enriched = lookup[song.id] {
                        if resource.resourceType?.lowercased() == "similarsong" {
                            return resource.attachingSong(enriched)
                        }
                        return NeteaseHomeFeed.Resource(song: enriched)
                    }
                    if resource.resourceType?.lowercased() == "similarsong",
                       let firstID = resource.resolvedSeedSongIDs.first,
                       let enriched = lookup[firstID] {
                        return resource.attachingSong(enriched)
                    }
                    return resource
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
