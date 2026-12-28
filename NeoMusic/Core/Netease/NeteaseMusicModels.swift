import Foundation

struct NeteaseMusicSong: Codable, Sendable, Equatable, Identifiable {
    let id: Int64
    let title: String
    let artist: String
    let album: String
    let artworkURL: URL?
    let duration: Double
    var unavailable = false
    var artists: [NeteaseArtistReference]? = nil
    var albumID: Int64? = nil
    var trackNumber: Int? = nil
    var discNumber: Int? = nil
}
struct NeteaseMusicPlaylist: Codable, Sendable, Equatable, Identifiable {
    let id: Int64
    let title: String
    let creator: String
    let creatorID: Int64
    let artworkURL: URL?
    let trackCount: Int
    var isFavorites: Bool
    var isSubscribed: Bool? = nil
    var createTime: Date? = nil
    var updateTime: Date? = nil
    var description: String? = nil
    var updateFrequency: String? = nil
    var privacy: Int? = nil
    var specialType: Int? = nil
    var coverID: Int64? = nil

    var isOfficialChart: Bool {
        if specialType == 10 { return true }
        let cleanCreator = creator.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let isEditorial = cleanCreator == "网易云音乐"
            || cleanCreator == "NeoMusic"
            || cleanCreator.hasPrefix("云音乐")
            || cleanCreator.hasPrefix("NeoMusic ")
        return isEditorial && (cleanTitle.hasSuffix("榜") || cleanTitle.contains("排行榜"))
    }

    func isManageable(by owner: Int64) -> Bool {
        creatorID == owner && !isFavorites && specialType == 0 && isSubscribed != true
    }
}
struct NeteasePlaylistDetail: Codable, Sendable {
    let playlist: NeteaseMusicPlaylist
    let songs: [NeteaseMusicSong]
    let addedTimes: [Int64: Date]
    var trackIDs: [Int64]? = nil
    var loadedTrackCount: Int? = nil

    var orderedTrackIDs: [Int64] { trackIDs ?? songs.map(\.id) }
    func displayArtworkURL(ownerID: Int64? = nil, isChart: Bool = false) -> URL? {
        if isChart || playlist.isOfficialChart {
            return songs.first(where: { $0.artworkURL != nil })?.artworkURL
        }
        return playlist.artworkURL
    }
    static let initialPageSize = 100
    var initialPageCount: Int { min(Self.initialPageSize, orderedTrackIDs.count) }
    var hasInitialPage: Bool { nextOffset >= initialPageCount }
    var nextOffset: Int { min(max(0, loadedTrackCount ?? songs.count), orderedTrackIDs.count) }
    var isComplete: Bool { nextOffset >= orderedTrackIDs.count }
}
enum NeteaseMusicQuality: String, Codable, CaseIterable, Sendable {
    case standard, high = "exhigh", lossless, hiRes = "hires"
    var title: String {
        switch self { case .standard: "标准"; case .high: "高品质"; case .lossless: "无损"; case .hiRes: "高解析度无损" }
    }
    var isLosslessOrHigher: Bool {
        switch self { case .standard, .high: false; case .lossless, .hiRes: true }
    }
    var fallbacks: [Self] {
        switch self { case .standard: [.standard]; case .high: [.high, .standard]; case .lossless: [.lossless, .high, .standard]; case .hiRes: [.hiRes, .lossless, .high, .standard] }
    }

    static func resolveServerLevel(_ rawLevel: String?, fileExtension: String?, requested: Self) -> Self {
        let ext = fileExtension?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isKnownLossy = ext.map { ["mp3", "aac", "ogg", "opus", "wma"].contains($0) } ?? false
        let normalized = rawLevel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""

        let parsed: Self? = switch normalized {
        case "standard", "higher": .standard
        case "exhigh": .high
        case "lossless": .lossless
        case "hires", "jyeffect", "sky", "jymaster": .hiRes
        default: nil
        }

        if let parsed {
            if isKnownLossy, parsed.isLosslessOrHigher {
                return .high
            }
            return parsed
        }
        if isKnownLossy, requested.isLosslessOrHigher {
            return .high
        }
        if !normalized.isEmpty, requested.isLosslessOrHigher {
            return .high
        }
        return requested
    }
}
struct NeteaseMusicStream: Sendable {
    let url: URL
    let expiresAt: Date
    let quality: NeteaseMusicQuality
    var fileExtension: String? = nil
    var byteCount: Int64? = nil
    var checksum: String? = nil
    var isAccompaniment: Bool = false

    var contentVersion: String? {
        if isAccompaniment {
            guard let checksum else { return "accompany:\(quality.rawValue)" }
            return "accompany:\(quality.rawValue):\(checksum)"
        }
        guard let checksum else { return nil }
        return quality.rawValue + ":" + checksum
    }
}
struct NeteaseMusicLyrics: Codable, Sendable {
    static let currentTimingVersion = 3
    let original: String
    let translation: String
    var timingChecked: Bool? = nil
    var timingVersion: Int? = nil
}
enum NeteaseMusicError: LocalizedError {
    case unavailable
    var errorDescription: String? { "此歌曲当前没有可用的完整音源。" }
}
