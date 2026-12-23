import Foundation

struct NeteaseDailySnapshot: Codable, Sendable, Identifiable {
    let id: String
    let date: String
    let songs: [NeteaseMusicSong]

    init(date: String, songs: [NeteaseMusicSong], id: String = UUID().uuidString) {
        self.id = id; self.date = date; self.songs = songs
    }
    enum CodingKeys: String, CodingKey { case id, date, songs }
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
            if candidate.contains("年度") || candidate.contains("年报") { parsedAnnual = true }
            if parsedYear == nil { parsedYear = extractYear(from: candidate) }
        }
        if !parsedAnnual {
            for candidate in sourceCandidates {
                if parsedMonth == nil { parsedMonth = extractMonth(from: candidate) }
            }
        }

        if parsedYear == nil { parsedYear = meta?.year }
        if !parsedAnnual, parsedMonth == nil, meta?.isAnnual == true { parsedAnnual = true }
        if !parsedAnnual, parsedMonth == nil { parsedMonth = meta?.month }

        let trimmedDescription = (description ?? "")
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if parsedYear == nil, !trimmedDescription.isEmpty {
            parsedYear = extractYear(from: trimmedDescription)
        }
        if !parsedAnnual, parsedMonth == nil, !trimmedDescription.isEmpty,
           trimmedDescription.contains("年度") || trimmedDescription.contains("年报") {
            parsedAnnual = true
        }
        if !parsedAnnual, parsedMonth == nil, !trimmedDescription.isEmpty {
            parsedMonth = extractMonth(from: trimmedDescription, allowEnglish: false)
        }

        let period: Period
        if parsedAnnual, let year = parsedYear {
            period = .annual(year: year)
        } else if let month = parsedMonth, (1...12).contains(month) {
            period = .monthly(year: parsedYear, month: month)
        } else if let year = parsedYear, (matchesBlock || matchesCreator || matchesTitlePattern) {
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
            return explicit.isEmpty ? nil : explicit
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
            switch period {
            case .monthly(let year, let month):
                return year.map { "\($0)年\(month)月听歌足迹" } ?? "月度听歌足迹"
            case .annual(let year):
                return "\(year)年度听歌足迹"
            case .footprint:
                return nil
            }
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
        if let regex = try? NSRegularExpression(pattern: #"(?<![\d歌伴道立满逾超近达])(1[3-9]|[23]\d)\s*年(?![代龄华纪轻少前内后间来])"#),
           let match = regex.firstMatch(in: text, range: fullRange),
           let short = Int(ns.substring(with: match.range(at: 1))) {
            return 2000 + short
        }
        return nil
    }

    static func extractMonth(from text: String, allowEnglish: Bool = true) -> Int? {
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
        guard allowEnglish, !text.contains("://") else { return nil }
        let lowered = text.lowercased()
        let words = lowered.split { !$0.isLetter && !$0.isNumber }
        for word in words {
            if word == "may", words.count > 1, extractYear(from: text) == nil { continue }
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
