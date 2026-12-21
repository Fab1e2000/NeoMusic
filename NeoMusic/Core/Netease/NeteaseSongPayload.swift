import Foundation

enum NeteaseSongPayload {
    struct LossyList<Element: Decodable & Sendable>: Decodable, Sendable {
        let items: [Element]

        private struct AnyCodingKey: CodingKey {
            let stringValue: String
            let intValue: Int?
            init?(stringValue: String) { self.stringValue = stringValue; self.intValue = nil }
            init?(intValue: Int) { self.stringValue = String(intValue); self.intValue = intValue }
        }

        private struct IgnoredValue: Decodable {
            init(from decoder: any Decoder) throws {
                if let single = try? decoder.singleValueContainer(), single.decodeNil() { return }
                if var unkeyed = try? decoder.unkeyedContainer() {
                    while !unkeyed.isAtEnd { _ = try unkeyed.decode(IgnoredValue.self) }
                    return
                }
                if let keyed = try? decoder.container(keyedBy: AnyCodingKey.self) {
                    for key in keyed.allKeys { _ = try keyed.decode(IgnoredValue.self, forKey: key) }
                    return
                }
                let single = try decoder.singleValueContainer()
                if (try? single.decode(Bool.self)) != nil { return }
                if (try? single.decode(Int64.self)) != nil { return }
                if (try? single.decode(Double.self)) != nil { return }
                _ = try? single.decode(String.self)
            }
        }

        init(from decoder: any Decoder) throws {
            var container = try decoder.unkeyedContainer()
            var decoded: [Element] = []
            while !container.isAtEnd {
                let before = container.currentIndex
                if let item = try? container.decode(Element.self) {
                    decoded.append(item)
                } else {
                    _ = try? container.decode(IgnoredValue.self)
                }
                if container.currentIndex == before { break }
            }
            items = decoded
        }
    }

    struct Artist: Decodable, Sendable {
        let id: Int64?
        let name: String?

        var displayName: String? {
            guard let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
            return trimmed
        }

        var reference: NeteaseArtistReference? {
            guard let id, id > 0, let displayName else { return nil }
            return .init(id: id, name: displayName)
        }
    }

    struct Album: Decodable, Sendable {
        let id: Int64?
        let name: String?
        let picUrl: String?
    }

    struct Music: Decodable, Sendable {
        let id: Int64
        let name: String?
        let ar: [Artist]?
        let al: Album?
        let dt: Double?
        let no: Int?
        let cd: String?

        private enum CodingKeys: String, CodingKey { case id, name, ar, al, dt, no, cd }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(Int64.self, forKey: .id)
            name = try? values.decodeIfPresent(String.self, forKey: .name)
            ar = (try? values.decodeIfPresent(LossyList<Artist>.self, forKey: .ar))?.items
            al = try? values.decodeIfPresent(Album.self, forKey: .al)
            dt = try? values.decodeIfPresent(Double.self, forKey: .dt)
            no = try? values.decodeIfPresent(Int.self, forKey: .no)
            if let text = try? values.decodeIfPresent(String.self, forKey: .cd) {
                cd = text
            } else if let number = try? values.decodeIfPresent(Int.self, forKey: .cd) {
                cd = String(number)
            } else {
                cd = nil
            }
        }

        var trackNumber: Int { max(0, no ?? 0) }
        var discNumber: Int { max(1, Int(cd ?? "1") ?? 1) }
        var model: NeteaseMusicSong {
            let artists = ar ?? []
            return NeteaseSongPayload.song(id: id, name: name ?? "", artistNames: artists.compactMap(\.displayName),
                album: al, duration: dt ?? 0, credits: artists.compactMap(\.reference),
                trackNumber: trackNumber, discNumber: discNumber)
        }
    }

    struct Download: Decodable, Sendable {
        private let item: Music
        private let albumID: Int64?

        init(from decoder: any Decoder) throws {
            item = try Music(from: decoder)
            albumID = NeteaseSongPayload.validCatalogID(item.al?.id)
        }

        var id: Int64 { item.id }
        var model: NeteaseDownloadSong {
            let artists = item.ar ?? []
            let names = artists.compactMap(\.displayName)
            let credits = artists.compactMap(\.reference).filter { $0.id > 0 }
            let song = NeteaseSongPayload.song(id: id, name: item.name ?? "", artistNames: names,
                album: .init(id: albumID, name: item.al?.name, picUrl: item.al?.picUrl),
                duration: item.dt ?? 0, credits: credits.isEmpty ? nil : credits)
            return .init(song: song, albumArtist: song.artist, trackNumber: item.trackNumber, discNumber: item.discNumber)
        }
    }

    struct Home: Decodable, Sendable {
        let model: NeteaseMusicSong

        private enum CodingKeys: String, CodingKey { case id, name, artists, ar, album, al, duration, dt }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let artists = (try? values.decodeIfPresent(LossyList<Artist>.self, forKey: .artists))?.items
                ?? (try? values.decodeIfPresent(LossyList<Artist>.self, forKey: .ar))?.items
                ?? []
            let album = (try? values.decodeIfPresent(Album.self, forKey: .album))
                ?? (try? values.decodeIfPresent(Album.self, forKey: .al))
            let duration = (try? values.decodeIfPresent(Double.self, forKey: .duration))
                ?? (try? values.decodeIfPresent(Double.self, forKey: .dt))
                ?? 0
            let title = (try? values.decodeIfPresent(String.self, forKey: .name)) ?? ""
            model = try NeteaseSongPayload.song(id: values.decode(Int64.self, forKey: .id),
                name: title, artistNames: artists.compactMap(\.displayName),
                album: album, duration: duration, credits: artists.compactMap(\.reference))
        }
    }

    struct Search: Decodable, Sendable {
        struct Artist: Decodable, Sendable {
            let id: Int64
            let name: String
            let picUrl: String?
            let img1v1Url: String?

            var reference: NeteaseArtistReference {
                .init(id: id, name: name, artworkURL: NeteaseArtworkURL.artist(img1v1Url: img1v1Url, picUrl: picUrl))
            }
        }

        struct Album: Decodable, Sendable {
            let id: Int64
            let name: String
            let picUrl: String?
            let artist: Artist?
            let artists: [Artist]?
        }

        let id: Int64
        let name: String
        let ar: [Artist]?
        let artists: [Artist]?
        let al: Album?
        let album: Album?
        let dt: Double?
        let duration: Double?

        var model: NeteaseMusicSong {
            let performers = ar ?? artists ?? []
            let release = (al ?? album).map { NeteaseSongPayload.Album(id: $0.id, name: $0.name, picUrl: $0.picUrl) }
            let credits = performers.map(\.reference).filter { $0.id > 0 }
            return NeteaseSongPayload.song(id: id, name: name, artistNames: performers.map(\.name),
                album: release, duration: dt ?? duration ?? 0, credits: credits.isEmpty ? nil : credits)
        }
    }

    static let missingValuePlaceholder = "——"

    static func isMissingPlaceholder(_ value: String) -> Bool {
        value.trimmingCharacters(in: .whitespacesAndNewlines) == missingValuePlaceholder
    }

    static func realText(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed != missingValuePlaceholder else {
            return nil
        }
        return trimmed
    }

    static func validCatalogID(_ id: Int64?) -> Int64? {
        guard let id, id > 0 else { return nil }
        return id
    }

    private static func textOrPlaceholder(_ value: String?) -> String {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return missingValuePlaceholder
        }
        return trimmed
    }

    private static func song(id: Int64, name: String, artistNames: [String], album: Album?,
        duration: Double, credits: [NeteaseArtistReference]?, trackNumber: Int? = nil, discNumber: Int? = nil) -> NeteaseMusicSong {
        let validArtists = artistNames
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let validCredits = credits?.filter { $0.id > 0 }
        return .init(
            id: id,
            title: textOrPlaceholder(name),
            artist: validArtists.isEmpty ? missingValuePlaceholder : validArtists.joined(separator: " / "),
            album: textOrPlaceholder(album?.name),
            artworkURL: NeteaseMusicClient.url(album?.picUrl),
            duration: duration / 1000,
            artists: validCredits?.isEmpty == false ? validCredits : nil,
            albumID: validCatalogID(album?.id),
            trackNumber: trackNumber,
            discNumber: discNumber
        )
    }
}
