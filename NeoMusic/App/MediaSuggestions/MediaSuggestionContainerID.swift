import Foundation

enum MediaSuggestionContainerID: Hashable, Sendable {
    case favorites(ownerID: String?)
    case localAlbum(albumID: String)
    case localPlaylist(playlistID: String)
    case onlineAlbum(ownerID: String?, albumID: Int64)
    case accountPlaylist(ownerID: String, playlistID: Int64)
    case homePlaylist(ownerID: String?, playlistID: Int64)
    case dailyRecommended(ownerID: String)

    private static let prefix = "neomusic-container:v1:"
    private static let guestToken = "guest"

    var isAlbum: Bool {
        switch self {
        case .localAlbum, .onlineAlbum: true
        case .favorites, .localPlaylist, .accountPlaylist, .homePlaylist, .dailyRecommended: false
        }
    }

    var requiresOnlineReadiness: Bool {
        switch self {
        case .localAlbum, .localPlaylist:
            return false
        case .favorites(let ownerID):
            return ownerID != nil
        case .onlineAlbum, .accountPlaylist, .homePlaylist, .dailyRecommended:
            return true
        }
    }

    var requiredOwnerID: String? {
        switch self {
        case .favorites(let ownerID), .onlineAlbum(let ownerID, _), .homePlaylist(let ownerID, _):
            return ownerID
        case .accountPlaylist(let ownerID, _), .dailyRecommended(let ownerID):
            return ownerID
        case .localAlbum, .localPlaylist:
            return nil
        }
    }

    var ownerScopeGroupID: String {
        if let owner = requiredOwnerID, !owner.isEmpty {
            return "account:\(owner)"
        }
        return "local"
    }

    var rawValue: String {
        switch self {
        case .favorites(let ownerID):
            if let ownerID, !ownerID.isEmpty {
                return "\(Self.prefix)favorites:u:\(ownerID)"
            }
            return "\(Self.prefix)favorites:local"
        case .localAlbum(let albumID):
            return "\(Self.prefix)local-album:\(Self.encodeBase64URL(albumID))"
        case .localPlaylist(let playlistID):
            return "\(Self.prefix)local-playlist:\(Self.encodeBase64URL(playlistID))"
        case .onlineAlbum(let ownerID, let albumID):
            let owner = (ownerID?.isEmpty == false ? ownerID! : Self.guestToken)
            return "\(Self.prefix)online-album:\(owner):\(albumID)"
        case .accountPlaylist(let ownerID, let playlistID):
            return "\(Self.prefix)account-playlist:\(ownerID):\(playlistID)"
        case .homePlaylist(let ownerID, let playlistID):
            let owner = (ownerID?.isEmpty == false ? ownerID! : Self.guestToken)
            return "\(Self.prefix)home-playlist:\(owner):\(playlistID)"
        case .dailyRecommended(let ownerID):
            return "\(Self.prefix)daily:\(ownerID)"
        }
    }

    init?(rawValue: String) {
        guard rawValue.hasPrefix(Self.prefix) else { return nil }
        let body = String(rawValue.dropFirst(Self.prefix.count))
        let parts = body.split(separator: ":", omittingEmptySubsequences: false)
        guard let kind = parts.first else { return nil }

        switch kind {
        case "favorites":
            if parts.count == 2, parts[1] == "local" {
                self = .favorites(ownerID: nil)
            } else if parts.count == 3, parts[1] == "u", !parts[2].isEmpty {
                self = .favorites(ownerID: String(parts[2]))
            } else {
                return nil
            }
        case "local-album":
            guard parts.count == 2, let decoded = Self.decodeBase64URL(String(parts[1])), !decoded.isEmpty else {
                return nil
            }
            self = .localAlbum(albumID: decoded)
        case "local-playlist":
            guard parts.count == 2, let decoded = Self.decodeBase64URL(String(parts[1])), !decoded.isEmpty else {
                return nil
            }
            self = .localPlaylist(playlistID: decoded)
        case "online-album":
            guard parts.count == 3, !parts[1].isEmpty, let albumID = Int64(parts[2]), albumID > 0 else {
                return nil
            }
            let owner = parts[1] == Self.guestToken ? nil : String(parts[1])
            self = .onlineAlbum(ownerID: owner, albumID: albumID)
        case "account-playlist":
            guard parts.count == 3, !parts[1].isEmpty, let playlistID = Int64(parts[2]), playlistID > 0 else {
                return nil
            }
            self = .accountPlaylist(ownerID: String(parts[1]), playlistID: playlistID)
        case "home-playlist":
            guard parts.count == 3, !parts[1].isEmpty, let playlistID = Int64(parts[2]), playlistID > 0 else {
                return nil
            }
            let owner = parts[1] == Self.guestToken ? nil : String(parts[1])
            self = .homePlaylist(ownerID: owner, playlistID: playlistID)
        case "daily":
            guard parts.count == 2, !parts[1].isEmpty else { return nil }
            self = .dailyRecommended(ownerID: String(parts[1]))
        default:
            return nil
        }
    }

    init?(reference: PlaybackCollectionReference) {
        switch reference.kind {
        case .favorites:
            self = .favorites(ownerID: reference.ownerID)
        case .localAlbum:
            if let albumID = CatalogRouteIdentity.parseAlbumID(reference.id) {
                self = .onlineAlbum(ownerID: reference.ownerID, albumID: albumID)
            } else {
                guard !reference.id.isEmpty else { return nil }
                self = .localAlbum(albumID: reference.id)
            }
        case .onlineAlbum:
            guard let albumID = CatalogRouteIdentity.parseAlbumID(reference.id) ?? Int64(reference.id),
                  albumID > 0 else { return nil }
            self = .onlineAlbum(ownerID: reference.ownerID, albumID: albumID)
        case .localPlaylist:
            guard !reference.id.isEmpty else { return nil }
            self = .localPlaylist(playlistID: reference.id)
        case .onlinePlaylist:
            switch PlaylistRouteIdentity(reference.id) {
            case .account(let owner, let id):
                self = .accountPlaylist(ownerID: String(owner), playlistID: id)
            case .homePlaylist(let id):
                self = .homePlaylist(ownerID: reference.ownerID, playlistID: id)
            case .downloaded(let id):
                if let owner = reference.ownerID, !owner.isEmpty {
                    self = .accountPlaylist(ownerID: owner, playlistID: id)
                } else {
                    self = .homePlaylist(ownerID: nil, playlistID: id)
                }
            default:
                guard let id = Int64(reference.id), id > 0 else { return nil }
                if let owner = reference.ownerID, !owner.isEmpty {
                    self = .accountPlaylist(ownerID: owner, playlistID: id)
                } else {
                    self = .homePlaylist(ownerID: nil, playlistID: id)
                }
            }
        case .daily:
            guard let owner = reference.ownerID, !owner.isEmpty else { return nil }
            self = .dailyRecommended(ownerID: owner)
        }
    }

    func matches(reference: PlaybackCollectionReference) -> Bool {
        guard let other = MediaSuggestionContainerID(reference: reference) else { return false }
        if self == other { return true }
        switch (self, other) {
        case (.accountPlaylist(_, let lhs), .homePlaylist(_, let rhs)),
             (.homePlaylist(_, let lhs), .accountPlaylist(_, let rhs)):
            return lhs == rhs
        case (.onlineAlbum(_, let lhs), .onlineAlbum(_, let rhs)):
            return lhs == rhs
        default:
            return false
        }
    }

    static func encodeBase64URL(_ text: String) -> String {
        Data(text.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decodeBase64URL(_ encoded: String) -> String? {
        guard !encoded.isEmpty else { return nil }
        var base64 = encoded
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder == 1 { return nil }
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: base64) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
