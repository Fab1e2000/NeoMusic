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

struct NeteaseStyleTag: Codable, Sendable, Equatable, Hashable, Identifiable {
    let tagID: Int64
    let tagName: String
    let categoryID: Int64
    let categoryName: String

    var id: String { "\(categoryID):\(tagID)" }
}

struct NeteaseStyleCategory: Codable, Sendable, Equatable, Identifiable {
    let categoryID: Int64
    let categoryName: String
    let tags: [NeteaseStyleTag]

    var id: Int64 { categoryID }
}

struct NeteaseStyleDailySnapshot: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let date: String
    let activeTags: [NeteaseStyleTag]
    let songs: [NeteaseMusicSong]

    var activeTagLabel: String {
        activeTags.map(\.tagName).filter { !$0.isEmpty }.joined(separator: " / ")
    }

    init(date: String, activeTags: [NeteaseStyleTag], songs: [NeteaseMusicSong], id: String = UUID().uuidString) {
        self.id = id
        self.date = date
        self.activeTags = activeTags
        self.songs = songs
    }
}

enum NeteaseHomeCategory: String, CaseIterable, Codable, Sendable {
    case likedSongs, songRecommendations, recommendedPlaylists, radarPlaylists
    case charts, followedArtists, scenePlaylists, newSongs
}

enum NeteaseHomeShelfKind: String, Codable, Sendable, Equatable {
    case songs
    case covers
    case placeholder
}

struct NeteaseMemoryPlaylistMeta: Codable, Sendable, Equatable {
    var year: Int?
    var month: Int?
    var isAnnual: Bool = false
    var eyebrow: String? = nil
    var artistsText: String? = nil
    var rawTitle: String? = nil
}

enum NeteaseMemoryPlaylist {
    static let blockCode = "PAGE_RECOMMEND_MONTH_YEAR_PLAYLIST"
    static let creatorName = "云村听歌足迹"
    static let defaultEyebrow = "你的足迹"
    static let defaultMonthlyUpdateCaption = "每月3号更新"

    enum Period: Equatable, Sendable {
        case monthly(year: Int?, month: Int)
        case annual(year: Int)
        case footprint
    }

    struct Descriptor: Equatable, Sendable {
        let period: Period
        let title: String
        let eyebrow: String
        let artistsText: String
        let byline: String
        let updateCaption: String?

        var year: Int? {
            switch period {
            case .monthly(let year, _): year
            case .annual(let year): year
            case .footprint: nil
            }
        }

        var month: Int? {
            switch period {
            case .monthly(_, let month): month
            case .annual, .footprint: nil
            }
        }

        var isAnnual: Bool {
            if case .annual = period { return true }
            return false
        }

        var primaryBadge: String? {
            switch period {
            case .monthly(_, let month): String(format: "%02d", month)
            case .annual(let year): String(year)
            case .footprint: nil
            }
        }

        var monthAbbreviation: String? {
            guard let month else { return nil }
            return NeteaseMemoryPlaylist.englishMonthAbbreviation(month)
        }

        var secondaryBadge: String? {
            switch period {
            case .monthly(let year, _): year.map(String.init)
            case .annual: "年度报告"
            case .footprint: nil
            }
        }
    }

    private static let chineseMonths: [(String, Int)] = [
        ("十二", 12), ("十一", 11), ("十", 10),
        ("九", 9), ("八", 8), ("七", 7), ("六", 6),
        ("五", 5), ("四", 4), ("三", 3), ("二", 2), ("一", 1)
    ]

    private static let englishMonths: [(String, Int)] = [
        ("january", 1), ("february", 2), ("march", 3), ("april", 4),
        ("may", 5), ("june", 6), ("july", 7), ("august", 8),
        ("september", 9), ("october", 10), ("november", 11), ("december", 12),
        ("jan", 1), ("feb", 2), ("mar", 3), ("apr", 4),
        ("jun", 6), ("jul", 7), ("aug", 8), ("sep", 9), ("sept", 9),
        ("oct", 10), ("nov", 11), ("dec", 12)
    ]

    static func chineseMonthName(_ month: Int) -> String? {
        switch month {
        case 1: "一月"
        case 2: "二月"
        case 3: "三月"
        case 4: "四月"
        case 5: "五月"
        case 6: "六月"
        case 7: "七月"
        case 8: "八月"
        case 9: "九月"
        case 10: "十月"
        case 11: "十一月"
        case 12: "十二月"
        default: nil
        }
    }

    static func englishMonthAbbreviation(_ month: Int) -> String? {
        switch month {
        case 1: "Jan"
        case 2: "Feb"
        case 3: "Mar"
        case 4: "Apr"
        case 5: "May"
        case 6: "Jun"
        case 7: "Jul"
        case 8: "Aug"
        case 9: "Sep"
        case 10: "Oct"
        case 11: "Nov"
        case 12: "Dec"
        default: nil
        }
    }

    static func isMemoryCreator(_ creator: String) -> Bool {
        creator.trimmingCharacters(in: .whitespacesAndNewlines) == creatorName
    }

    static func conciseTitle(rawTitle: String, creator: String) -> String? {
        guard let descriptor = parseDescriptor(rawTitle: rawTitle, creator: creator) else { return nil }
        return descriptor.title
    }

    static func parseDescriptor(
        rawTitle: String,
        creator: String,
        blockCode: String? = nil,
        meta: NeteaseMemoryPlaylistMeta? = nil,
        description: String? = nil,
        updateFrequency: String? = nil,
        artistsFallback: [String] = []
    ) -> Descriptor? {
        let trimmedTitle = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCreator = creator.trimmingCharacters(in: .whitespacesAndNewlines)
        let matchesBlock = blockCode == Self.blockCode
        let matchesCreator = isMemoryCreator(trimmedCreator)
        let matchesTitlePattern = matchesMemoryTitlePattern(trimmedTitle)
        guard matchesBlock || matchesCreator || meta != nil || matchesTitlePattern else {
            return nil
        }

        let sourceCandidates = [trimmedTitle, meta?.rawTitle ?? ""]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var parsedYear: Int?
        var parsedMonth: Int?
        var parsedAnnual = false

        for candidate in sourceCandidates {
            if parsedYear == nil { parsedYear = extractYear(from: candidate) }
            if parsedMonth == nil { parsedMonth = extractMonth(from: candidate) }
            if candidate.contains("年度") || candidate.contains("年报") { parsedAnnual = true }
        }

        if parsedYear == nil { parsedYear = meta?.year }
        if parsedMonth == nil { parsedMonth = meta?.month }
        if !parsedAnnual, meta?.isAnnual == true { parsedAnnual = true }

        let trimmedDescription = (description ?? "")
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if parsedMonth == nil, !trimmedDescription.isEmpty {
            parsedMonth = extractMonth(from: trimmedDescription)
        }
        if parsedYear == nil, !trimmedDescription.isEmpty {
            parsedYear = extractYear(from: trimmedDescription)
        }
        if !parsedAnnual, parsedMonth == nil, trimmedDescription.contains("年度") {
            parsedAnnual = true
        }

        let period: Period
        if let month = parsedMonth, (1...12).contains(month) {
            period = .monthly(year: parsedYear, month: month)
        } else if let year = parsedYear, (parsedAnnual || matchesBlock || matchesCreator || matchesTitlePattern) {
            period = .annual(year: year)
        } else {
            period = .footprint
        }

        let title: String
        switch period {
        case .monthly(_, let month):
            title = (chineseMonthName(month) ?? "\(month)月") + "歌单"
        case .annual(let year):
            let cleanedAnnual = cleanedBarSuffix(trimmedTitle)
            if cleanedAnnual.contains("\(year)") && (cleanedAnnual.contains("年度") || cleanedAnnual.contains("年报")) {
                title = cleanedAnnual
            } else if cleanedAnnual.contains("年度") || cleanedAnnual.contains("年报") {
                title = "\(year)\(cleanedAnnual)"
            } else {
                title = "\(year)年度报告歌单"
            }
        case .footprint:
            let candidate = cleanedBarSuffix(trimmedTitle)
            title = candidate.isEmpty ? defaultEyebrow : candidate
        }

        let eyebrow: String = {
            if let value = meta?.eyebrow?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return value
            }
            return defaultEyebrow
        }()

        let artistsText: String = {
            if let value = meta?.artistsText?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return value
            }
            let cleaned = artistsFallback
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return cleaned.prefix(4).joined(separator: "、")
        }()

        let byline: String = {
            switch period {
            case .monthly(let year, _):
                if let year { return "\(year)年 · \(creatorName)" }
                return creatorName
            case .annual, .footprint:
                return creatorName
            }
        }()

        let cadence: String? = {
            let explicit = updateFrequency?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !explicit.isEmpty { return explicit }
            if case .monthly = period { return defaultMonthlyUpdateCaption }
            return nil
        }()

        let updateCaption: String? = {
            if !trimmedDescription.isEmpty {
                let boilerplateMarkers = ["，基于你的月度听歌数据", ",基于你的月度听歌数据", "，基于你的听歌数据", ",基于你的听歌数据"]
                for marker in boilerplateMarkers {
                    if let range = trimmedDescription.range(of: marker) {
                        let prefix = String(trimmedDescription[..<range.lowerBound])
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if !prefix.isEmpty {
                            if let cadence { return "\(prefix) · \(cadence)" }
                            return prefix
                        }
                    }
                }
                if let cadence, !trimmedDescription.contains(cadence), trimmedDescription.count + cadence.count <= 26 {
                    return "\(trimmedDescription) · \(cadence)"
                }
                return trimmedDescription
            }
            if let cadence { return cadence }
            if case .annual(let year) = period { return "\(year)年度听歌足迹" }
            return nil
        }()

        return Descriptor(
            period: period,
            title: title,
            eyebrow: eyebrow,
            artistsText: artistsText,
            byline: byline,
            updateCaption: updateCaption
        )
    }

    private static func matchesMemoryTitlePattern(_ title: String) -> Bool {
        guard !title.isEmpty else { return false }
        if title.contains("年度报告歌单") { return true }
        let isBar: (Character) -> Bool = { $0 == "|" || $0 == "｜" }
        guard let first = title.firstIndex(where: isBar) else { return false }
        let left = title[..<first].trimmingCharacters(in: .whitespacesAndNewlines)
        let last = title.lastIndex(where: isBar) ?? first
        let right = title[title.index(after: last)...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard extractYear(from: left) != nil else { return false }
        return right.hasSuffix("月歌单") || right.contains("年度报告")
    }

    private static func cleanedBarSuffix(_ title: String) -> String {
        let isBar: (Character) -> Bool = { $0 == "|" || $0 == "｜" }
        guard let first = title.firstIndex(where: isBar) else { return title }
        let left = title[..<first].trimmingCharacters(in: .whitespacesAndNewlines)
        let last = title.lastIndex(where: isBar) ?? first
        let right = title[title.index(after: last)...].trimmingCharacters(in: .whitespacesAndNewlines)
        if !right.isEmpty { return right }
        return left
    }

    static func extractYear(from text: String) -> Int? {
        guard !text.isEmpty else { return nil }
        let ns = text as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        if let regex = try? NSRegularExpression(pattern: #"(?<!\d)(20[1-9]\d)(?!\d)"#),
           let match = regex.firstMatch(in: text, range: fullRange),
           let value = Int(ns.substring(with: match.range(at: 1))) {
            return value
        }
        if let regex = try? NSRegularExpression(pattern: #"(?<!\d)([1-9]\d)\s*年"#),
           let match = regex.firstMatch(in: text, range: fullRange),
           let short = Int(ns.substring(with: match.range(at: 1))) {
            return 2000 + short
        }
        return nil
    }

    static func extractMonth(from text: String) -> Int? {
        guard !text.isEmpty else { return nil }
        for (token, number) in chineseMonths {
            if text.contains("\(token)月") {
                return number
            }
        }
        let ns = text as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        if let regex = try? NSRegularExpression(pattern: #"(?<!\d)(1[0-2]|0?[1-9])\s*月"#),
           let match = regex.firstMatch(in: text, range: fullRange),
           let value = Int(ns.substring(with: match.range(at: 1))),
           (1...12).contains(value) {
            return value
        }
        if let regex = try? NSRegularExpression(pattern: #"(?<!\d)20[1-9]\d[-/.](1[0-2]|0?[1-9])(?!\d)"#),
           let match = regex.firstMatch(in: text, range: fullRange),
           let value = Int(ns.substring(with: match.range(at: 1))),
           (1...12).contains(value) {
            return value
        }
        let lowered = text.lowercased()
        let words = lowered.split { !$0.isLetter }
        for word in words {
            if let match = englishMonths.first(where: { $0.0 == word }) {
                return match.1
            }
        }
        return nil
    }
}

enum NeteaseBrandText {
    private static let legacyBrands = ["网易云音乐", "云音乐"]
    private static let replacementBrand = "NeoMusic"

    static func display(_ text: String) -> String {
        guard text.contains("云音乐") else { return text }
        var result = ""
        result.reserveCapacity(text.count + 8)
        var cursor = text.startIndex

        while cursor < text.endIndex {
            var earliestRange: Range<String.Index>?
            for token in legacyBrands {
                if let range = text.range(of: token, range: cursor..<text.endIndex) {
                    if let current = earliestRange {
                        if range.lowerBound < current.lowerBound
                            || (range.lowerBound == current.lowerBound && range.upperBound > current.upperBound) {
                            earliestRange = range
                        }
                    } else {
                        earliestRange = range
                    }
                }
            }
            guard let match = earliestRange else { break }

            result.append(contentsOf: text[cursor..<match.lowerBound])

            if let prev = result.last, (prev.isLetter || prev.isNumber) {
                result.append(" ")
            }
            result.append(replacementBrand)
            if match.upperBound < text.endIndex {
                let next = text[match.upperBound]
                if next.isLetter || next.isNumber {
                    result.append(" ")
                }
            }
            cursor = match.upperBound
        }

        if cursor < text.endIndex {
            result.append(contentsOf: text[cursor..<text.endIndex])
        }
        return result
    }
}

enum NeteasePlaylistTitle {
    private static let editorialCreators: Set<String> = [
        "网易云音乐",
        "云音乐官方歌单", "云音乐私人雷达", "云音乐VIP", "云音乐游戏酱",
        "云音乐电音星球", "云音乐运动星球", "云音乐古典星球", "云音乐KPOP星球",
        "NeoMusic", "NeoMusic 官方歌单", "NeoMusic 私人雷达", "NeoMusic VIP",
        NeteaseMemoryPlaylist.creatorName
    ]

    private static let listeningVerbs: Set<Character> = ["听", "聽"]
    private static let middleDots: Set<Character> = ["·", "・", "•", "∙", "･", "⋅"]

    static func isEditorialCreator(_ creator: String) -> Bool {
        let trimmed = creator.trimmingCharacters(in: .whitespacesAndNewlines)
        if editorialCreators.contains(trimmed) { return true }
        return trimmed.hasPrefix("云音乐") || trimmed.hasPrefix("NeoMusic ") || trimmed == "NeoMusic"
    }

    static func stripListeningDotPrefix(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first, listeningVerbs.contains(first) else { return raw }
        var cursor = trimmed.index(after: trimmed.startIndex)
        while cursor < trimmed.endIndex, trimmed[cursor].isWhitespace {
            cursor = trimmed.index(after: cursor)
        }
        guard cursor < trimmed.endIndex, middleDots.contains(trimmed[cursor]) else { return raw }
        while cursor < trimmed.endIndex, middleDots.contains(trimmed[cursor]) || trimmed[cursor].isWhitespace {
            cursor = trimmed.index(after: cursor)
        }
        let remainder = trimmed[cursor...].trimmingCharacters(in: .whitespacesAndNewlines)
        return remainder.isEmpty ? raw : remainder
    }

    static func hasListeningDotPrefix(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return stripListeningDotPrefix(trimmed) != trimmed
    }

    static func display(_ title: String, creator: String, category: @autoclosure () -> NeteaseHomeCategory?) -> String {
        if let memoryTitle = NeteaseMemoryPlaylist.conciseTitle(rawTitle: title, creator: creator) {
            return NeteaseBrandText.display(memoryTitle)
        }
        let isBar: (Character) -> Bool = { $0 == "|" || $0 == "｜" }
        guard let first = title.firstIndex(where: isBar) else {
            return NeteaseBrandText.display(stripListeningDotPrefix(title))
        }
        let left = title[..<first].trimmingCharacters(in: .whitespacesAndNewlines)
        let last = title.lastIndex(where: isBar) ?? first
        let right = title[title.index(after: last)...].trimmingCharacters(in: .whitespacesAndNewlines)
        let leftHasPrefix = hasListeningDotPrefix(left)
        let rightHasPrefix = hasListeningDotPrefix(right)
        let source = category()
        guard source == .radarPlaylists || source == .scenePlaylists || isEditorialCreator(creator) || leftHasPrefix || rightHasPrefix else {
            return NeteaseBrandText.display(stripListeningDotPrefix(title))
        }
        let resolved: String
        if left.isEmpty {
            resolved = right.isEmpty ? stripListeningDotPrefix(title) : stripListeningDotPrefix(right)
        } else if right.isEmpty {
            resolved = stripListeningDotPrefix(left)
        } else if right.hasSuffix("雷达") || right == "每日推荐" {
            resolved = stripListeningDotPrefix(right)
        } else if source == .radarPlaylists && !left.hasSuffix("雷达") {
            resolved = stripListeningDotPrefix(right)
        } else if !leftHasPrefix && rightHasPrefix {
            resolved = stripListeningDotPrefix(right)
        } else {
            resolved = stripListeningDotPrefix(left)
        }
        return NeteaseBrandText.display(resolved)
    }
}

enum NeteaseHomeQuickAction: String, CaseIterable, Sendable {
    case dailySongs, styleDailySongs, hotSongs, heartMode, privateRadar, privateRoaming, similarSongs
}

enum NeteaseHomeQuickActionState: Equatable, Sendable {
    case loading
    case failed(String)
}

enum NeteaseHomeQuickActionResult: Sendable {
    case daily(NeteaseDailySnapshot)
    case styleDaily(NeteaseStyleDailySnapshot)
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
            let trimmed = resourceID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return [] }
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

        private static let placeholderBlockCodes: Set<String> = [
            "PAGE_RECOMMEND_MUSIC_FM_LIST"
        ]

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
                } else if ["list", "playlist", "album", "artist"].contains(type) {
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
        var memoryMeta: NeteaseMemoryPlaylistMeta? = nil
        var id: String {
            let type = resourceType?.lowercased() ?? ""
            return (type == "playlist" ? "list" : type) + "/" + (resourceID ?? song.map { String($0.id) } ?? "")
        }
        var isDisplayable: Bool { !title.isEmpty && (resourceType?.lowercased() != "song" || song != nil) }
        var numericID: Int64? { resourceID.flatMap(Int64.init) }
        var isSupportedMusicResource: Bool {
            let type = resourceType?.lowercased() ?? ""
            if type == "placeholder" {
                return !(resourceID ?? "").isEmpty && !title.isEmpty
            }
            guard let numericID, numericID > 0 else { return false }
            return ["song", "list", "playlist", "album", "artist"].contains(type)
        }
        var title: String { uiElement?.mainTitle?.title ?? song?.title ?? "" }
        var artworkURL: URL? { NeteaseMusicClient.url(uiElement?.image?.imageUrl) ?? song?.artworkURL }
        enum CodingKeys: String, CodingKey { case resourceType, resourceId, uiElement, resourceExtInfo, song, memoryMeta }
        private typealias FeedSong = NeteaseSongPayload.Home
        private struct Extra: Decodable {
            let songData: FeedSong?
            let song: FeedSong?
        }
        init(song: NeteaseMusicSong) {
            resourceType = "song"; resourceID = String(song.id); uiElement = nil; self.song = song; self.memoryMeta = nil
        }
        init(resourceType: String?, resourceID: String?, uiElement: Element?, song: NeteaseMusicSong?, memoryMeta: NeteaseMemoryPlaylistMeta? = nil) {
            self.resourceType = resourceType
            self.resourceID = resourceID
            self.uiElement = uiElement
            self.song = song
            self.memoryMeta = memoryMeta
        }
        init(resourceType: String, resourceID: String, title: String, subtitle: String?, image: String?, song: NeteaseMusicSong? = nil, memoryMeta: NeteaseMemoryPlaylistMeta? = nil) {
            self.resourceType = resourceType
            self.resourceID = resourceID
            self.uiElement = .init(
                mainTitle: .init(title: title),
                subTitle: subtitle.map { .init(title: $0) },
                image: image.map { .init(imageUrl: $0) }
            )
            self.song = song
            self.memoryMeta = memoryMeta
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
                memoryMeta: memoryMeta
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
        }
        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encodeIfPresent(resourceType, forKey: .resourceType)
            try c.encodeIfPresent(resourceID, forKey: .resourceId)
            try c.encodeIfPresent(uiElement, forKey: .uiElement)
            try c.encodeIfPresent(song, forKey: .song)
            try c.encodeIfPresent(memoryMeta, forKey: .memoryMeta)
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
        let privilege = playInfo["songPrivilege"] as? [String: Any]
        let status = (privilege?["st"] as? Int) ?? (privilege?["st"] as? Int64).map(Int.init) ?? 0
        let fee = (privilege?["fee"] as? Int) ?? (songData["fee"] as? Int) ?? 0
        let unavailable = status < 0 || (fee == 4 && status < 0)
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

    private static func defaultEyebrow(for kind: NeteaseHomeFeed.HeroCard.Kind) -> String {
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

    private static func parseMusicBlock(positionCode: String, dsl: [String: Any]) -> NeteaseHomeFeed.Block? {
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

    private static func findContentNode(in node: [String: Any], depth: Int) -> [String: Any]? {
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

    private static func stringValue(_ raw: Any?) -> String? {
        if let str = raw as? String, !str.isEmpty { return str }
        if let num = raw as? Int64 { return String(num) }
        if let num = raw as? Int { return String(num) }
        if let num = raw as? NSNumber { return num.stringValue }
        return nil
    }

    private static func int64Value(_ raw: Any?) -> Int64? {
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

extension NeteaseMusicClient {
    @concurrent func homeFeed(credential: NeteaseCredential?, refresh: Bool = false, cursor: String? = nil) async throws -> NeteaseHomeFeed {
        struct Response: Decodable { let data: NeteaseHomeFeed }
        var fields: [String: any Sendable] = ["refresh": refresh]
        if let cursor, !cursor.isEmpty { fields["cursor"] = cursor }
        let response: Response = try await read("/api/homepage/block/page", fields, credential)
        return response.data
    }

    @concurrent func homeRecommendFeed(credential: NeteaseCredential?, refresh: Bool = false) async throws -> NeteaseHomeFeed {
        var allHeroCards: [NeteaseHomeFeed.HeroCard] = []
        var allBlocks: [NeteaseHomeFeed.Block] = []
        var loadedPositions: [String] = []
        var cursor = "0"
        var seenCursors = Set<String>()
        var blockCodeOrderList: String?
        var algDemoteOrder = Self.jsonString(NeteaseRecommendPageParser.defaultFallbackOrder) ?? "[]"
        var callbackParameters = ""

        for pageIndex in 1...6 {
            try Task.checkCancellation()
            let fields = Self.recommendPageFields(
                pageIndex: pageIndex,
                refresh: refresh,
                cursor: cursor,
                loadedPositions: loadedPositions,
                blockCodeOrderList: blockCodeOrderList,
                algDemoteOrder: pageIndex == 1 ? algDemoteOrder : nil,
                callbackParameters: callbackParameters
            )
            let raw = try await transport.request(
                path: "/api/link/page/rcmd/resource/show",
                fields: fields,
                credential: credential,
                profile: .recommend,
                retryTLS: true
            )
            try Task.checkCancellation()
            let parsed = try NeteaseRecommendPageParser.parsePage(from: raw)
            if allHeroCards.isEmpty { allHeroCards = parsed.heroCards }
            for block in parsed.blocks where !allBlocks.contains(where: { $0.contentIdentity == block.contentIdentity }) {
                allBlocks.append(block)
            }
            for pos in parsed.rawPositionCodes where !loadedPositions.contains(pos) {
                loadedPositions.append(pos)
            }
            if let demote = parsed.algDemoteBlockCodeOrderList, !demote.isEmpty {
                algDemoteOrder = demote
            }
            guard parsed.hasMore,
                  let nextCursor = parsed.nextCursor,
                  !nextCursor.isEmpty,
                  nextCursor != cursor,
                  seenCursors.insert(nextCursor).inserted else {
                break
            }
            cursor = nextCursor
            blockCodeOrderList = parsed.blockCodeOrderList
            callbackParameters = parsed.callbackParameters ?? ""
        }

        // Batch-enrich recommended songs with full metadata (duration, album, artists) in a single call.
        var seenSongIDs = Set<Int64>()
        let songIDs = allBlocks
            .flatMap { $0.resources.compactMap(\.song?.id) }
            .filter { $0 > 0 && seenSongIDs.insert($0).inserted }
        if !songIDs.isEmpty, let enriched = try? await songs(ids: Array(songIDs.prefix(100)), credential: credential) {
            let lookup = Dictionary(enriched.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            allBlocks = NeteaseRecommendPageParser.enrichSongs(in: allBlocks, lookup: lookup)
        }

        return NeteaseHomeFeed(blocks: allBlocks, hasMore: false, cursor: nil, heroCards: allHeroCards)
    }

    /// Builds a continuous station queue for a Similar Artists hero card by interleaving
    /// the seed artists' signature tracks and expanding with related artists when needed.
    @concurrent func similarArtistStationSongs(
        artistIDs: [Int64],
        credential: NeteaseCredential?
    ) async throws -> [NeteaseMusicSong] {
        var seenIDs = Set<Int64>()
        let uniqueSeedIDs = artistIDs.filter { $0 > 0 && seenIDs.insert($0).inserted }
        guard !uniqueSeedIDs.isEmpty else { throw NeteaseHomeActionError.emptySongs }

        let primaryIDs = Array(uniqueSeedIDs.prefix(3))
        let seedTracksByArtist = await fetchHotSongsByArtist(ids: primaryIDs, credential: credential)

        var orderedBuckets: [[NeteaseMusicSong]] = primaryIDs.compactMap { id in
            guard let tracks = seedTracksByArtist[id], !tracks.isEmpty else { return nil }
            return tracks
        }

        if let firstArtistID = primaryIDs.first {
            let related = (try? await similarArtists(id: firstArtistID, credential: credential)) ?? []
            let extraIDs = related.map(\.id).filter { $0 > 0 && seenIDs.insert($0).inserted }.prefix(2)
            if !extraIDs.isEmpty {
                let extraTracksByArtist = await fetchHotSongsByArtist(ids: Array(extraIDs), credential: credential)
                for id in extraIDs {
                    if let tracks = extraTracksByArtist[id], !tracks.isEmpty {
                        orderedBuckets.append(tracks)
                    }
                }
            }
        }

        var station: [NeteaseMusicSong] = []
        var seenSongs = Set<Int64>()
        let maxPerArtist = 15
        for round in 0..<maxPerArtist {
            for bucket in orderedBuckets {
                guard round < bucket.count else { continue }
                let song = bucket[round]
                guard song.id > 0, !song.unavailable, seenSongs.insert(song.id).inserted else { continue }
                station.append(song)
                if station.count >= 45 { break }
            }
            if station.count >= 45 { break }
        }

        guard !station.isEmpty else { throw NeteaseHomeActionError.emptySongs }
        return station
    }

    @concurrent private func fetchHotSongsByArtist(
        ids: [Int64],
        credential: NeteaseCredential?
    ) async -> [Int64: [NeteaseMusicSong]] {
        await withTaskGroup(of: (Int64, [NeteaseMusicSong]).self) { group in
            for id in ids {
                group.addTask {
                    let detail = try? await self.artistDetail(id: id, credential: credential)
                    let valid = (detail?.songs ?? []).filter { $0.id > 0 && !$0.unavailable }
                    return (id, valid)
                }
            }
            var result: [Int64: [NeteaseMusicSong]] = [:]
            for await (id, songs) in group {
                result[id] = songs
            }
            return result
        }
    }

    private nonisolated static func recommendPageFields(
        pageIndex: Int,
        refresh: Bool,
        cursor: String,
        loadedPositions: [String],
        blockCodeOrderList: String?,
        algDemoteOrder: String?,
        callbackParameters: String
    ) -> [String: any Sendable] {
        let isFirst = pageIndex == 1
        let refreshAction = isFirst ? (refresh ? "pull" : "init") : "loadMore"
        let extDict: [String: Any] = [
            "fmName": ["fmTitle": "漫游", "fmLongTitle": "私人漫游"],
            "currentExploreHomeType": "main",
            "homeFrameworkType": "fastPlay",
            "homeReqSource": "home",
            "network": "wifi",
            "refreshAction": refreshAction,
            "firstRequestPerLaunch": isFirst && !refresh,
            "clientMobileSize": #"{"width":720,"length":1475}"#,
            "noteHomeType": "note"
        ]
        let adExtDict: [String: Any] = [
            "homePageType": 1,
            "sourceFrame": "rcmd",
            "teenMode": false
        ]
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"

        var fields: [String: any Sendable] = [
            "pageCode": "HOME_RECOMMEND_PAGE",
            "isFirstScreen": isFirst ? "true" : "false",
            "cursor": cursor,
            "refresh": "true",
            "widthDp": "393",
            "heightDp": "852",
            "loadedPositionCodes": loadedPositions.isEmpty ? "" : (jsonString(loadedPositions) ?? ""),
            "clientCacheBlockCode": "[]",
            "callbackParameters": callbackParameters,
            "extJson": jsonString(extDict) ?? "{}",
            "pageStyleType": "cutBlock",
            "adExtJson": jsonString(adExtDict) ?? "{}",
            "reqTimeStamp": String(Int64(Date().timeIntervalSince1970 * 1000)),
            "clientTime": formatter.string(from: Date()),
            "ruleJson": "{}"
        ]
        if let algDemoteOrder { fields["algDemoteBlockCodeOrderList"] = algDemoteOrder }
        if let blockCodeOrderList { fields["blockCodeOrderList"] = blockCodeOrderList }
        return fields
    }

    private nonisolated static func jsonString(_ object: Any) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    #if DEBUG
    @concurrent func rawHomeFeedReport(credential: NeteaseCredential?) async throws -> String {
        var lines: [String] = [
            "接口：新版推荐页 (/api/link/page/rcmd/resource/show)",
            "登录状态：\(credential == nil ? "未登录（匿名）" : "已登录真实账号")",
            ""
        ]
        let feed = try await homeRecommendFeed(credential: credential, refresh: true)
        if let heroCards = feed.heroCards, !heroCards.isEmpty {
            lines.append("【首屏大卡】(\(heroCards.count) 张，已过滤播客/广告)")
            for (idx, card) in heroCards.enumerated() {
                lines.append("  \(idx + 1). [\(card.kind.rawValue)] \(card.eyebrow) | \(card.title)")
            }
            lines.append("")
        }
        lines.append("【推荐流板块】(\(feed.blocks.count) 栏，已过滤播客/广告/最近常听)")
        for (idx, block) in feed.blocks.enumerated() {
            let kind = block.shelfKind?.rawValue ?? "none"
            let samples = block.resources.prefix(4).map(\.title).joined(separator: " / ")
            lines.append(String(format: "[%02d] %@ | kind=%@ | %@ (%d 项)",
                                idx + 1, block.blockCode, kind, block.title, block.resources.count))
            if !samples.isEmpty {
                lines.append("     样本：\(samples)")
            }
        }
        return lines.joined(separator: "\n")
    }
    #endif
}
