import Foundation
import FrontAMCore

enum MediaSuggestionArtworkInput: Hashable, Sendable {
    case file(URL)
    case deferred(String)
    case customPlaylist(String)
    case data(Data)
    case none
}

struct MediaSuggestionCandidate: Equatable, Sendable {
    enum Tier: Int, Comparable, Sendable {
        case active = 0
        case recentPlayed = 1
        case dailyOrFavorites = 2
        case pinned = 3
        case recentOrHome = 4

        static func < (lhs: Tier, rhs: Tier) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    let id: MediaSuggestionContainerID
    let title: String
    let subtitle: String?
    let artworkInput: MediaSuggestionArtworkInput
    let fallbackArtworkInput: MediaSuggestionArtworkInput
    let tier: Tier
    let orderKey: Double
    let isOnline: Bool
    let isOfflinePlayable: Bool
    let isDeleted: Bool
    let isEmpty: Bool

    init(
        id: MediaSuggestionContainerID,
        title: String,
        subtitle: String? = nil,
        artworkInput: MediaSuggestionArtworkInput = .none,
        fallbackArtworkInput: MediaSuggestionArtworkInput = .none,
        tier: Tier,
        orderKey: Double = 0,
        isOnline: Bool,
        isOfflinePlayable: Bool,
        isDeleted: Bool = false,
        isEmpty: Bool = false
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.artworkInput = artworkInput
        self.fallbackArtworkInput = fallbackArtworkInput
        self.tier = tier
        self.orderKey = orderKey
        self.isOnline = isOnline
        self.isOfflinePlayable = isOfflinePlayable
        self.isDeleted = isDeleted
        self.isEmpty = isEmpty
    }
}

enum MediaSuggestionCandidateRanker {
    static let defaultLimit = 6

    static func rank(
        candidates: [MediaSuggestionCandidate],
        activeOwnerID: String?,
        isOffline: Bool,
        limit: Int = defaultLimit
    ) -> [MediaSuggestionCandidate] {
        guard limit > 0 else { return [] }

        let eligible = candidates.filter { candidate in
            guard !candidate.isDeleted, !candidate.isEmpty else { return false }
            let trimmedTitle = candidate.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedTitle.isEmpty else { return false }

            if let requiredOwner = candidate.id.requiredOwnerID {
                guard activeOwnerID == requiredOwner else { return false }
            } else if candidate.isOnline, activeOwnerID == nil, !candidate.isOfflinePlayable {
                return false
            }

            if isOffline, !candidate.isOfflinePlayable {
                return false
            }
            return true
        }

        let sorted = eligible.sorted { lhs, rhs in
            if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
            if lhs.orderKey != rhs.orderKey { return lhs.orderKey > rhs.orderKey }
            return lhs.id.rawValue < rhs.id.rawValue
        }

        var seen = Set<MediaSuggestionContainerID>()
        var result: [MediaSuggestionCandidate] = []
        result.reserveCapacity(min(limit, sorted.count))

        for candidate in sorted {
            guard seen.insert(candidate.id).inserted else { continue }
            result.append(candidate)
            if result.count == limit { break }
        }
        return result
    }
}
