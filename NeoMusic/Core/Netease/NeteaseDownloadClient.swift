// Download endpoint and NCM handling reference: NeoDizzy (GPL-3.0).
import Foundation

extension NeteaseMusicClient {
    @concurrent func downloadSource(id: Int64, quality: NeteaseMusicQuality,
                                    credential: NeteaseCredential) async throws -> NeteaseDownloadSource {
        struct Trial: Decodable {}
        struct Item: Decodable {
            let id: Int64; let url: String?; let type: String?; let level: String?
            let size: Int64?; let freeTrialInfo: Trial?
        }
        struct Response: Decodable { let data: Item? }
        var fallbackSource: NeteaseDownloadSource?
        for candidate in quality.fallbacks {
            try Task.checkCancellation()
            let response: Response = try await read("/api/song/enhance/download/url/v1",
                ["id": id, "level": candidate.rawValue], credential)
            guard let item = response.data, item.id == id, item.freeTrialInfo == nil,
                  let text = item.url, let url = Self.url(text), url.host != nil,
                  url.user == nil, url.password == nil,
                  let type = item.type?.lowercased() else { continue }
            let resolvedQuality = NeteaseMusicQuality.resolveServerLevel(item.level, fileExtension: type, requested: candidate)
            let source = NeteaseDownloadSource(url: url, type: type, quality: resolvedQuality, size: item.size.flatMap { $0 > 0 ? $0 : nil })
            if ["ncm", "mp3", "flac"].contains(type) {
                return source
            }
            if fallbackSource == nil, ["m4a", "wav", "aac"].contains(type) {
                fallbackSource = source
            }
        }
        if let fallbackSource {
            return fallbackSource
        }
        throw NeteaseDownloadError.unavailable
    }

    @concurrent func downloadSongs(ids: [Int64], credential: NeteaseCredential,
        onAuthenticationRequired: (@MainActor @Sendable () -> Void)? = nil) async throws -> [NeteaseDownloadSong] {
        typealias Item = NeteaseSongPayload.Download
        struct Response: Decodable {
            let songs: NeteaseSongPayload.LossyList<Item>?
            let privileges: NeteaseSongPayload.LossyList<NeteaseSongPayload.Privilege>?
        }
        var unique = Set<Int64>(), ordered: [Int64] = []
        for id in ids where unique.insert(id).inserted { ordered.append(id) }
        var songs: [Int64: NeteaseDownloadSong] = Dictionary(minimumCapacity: ordered.count)
        let ranges = stride(from: 0, to: ordered.count, by: 100).map { $0..<min($0 + 100, ordered.count) }
        let uniqueIDs = unique
        @Sendable func fetchBatch(_ slice: [Int64]) async throws -> [NeteaseDownloadSong] {
            try Task.checkCancellation()
            let data = try JSONSerialization.data(withJSONObject: slice.map { ["id": $0] })
            let fields: [String: any Sendable] = ["c": String(decoding: data, as: UTF8.self)]
            let response: Response
            do {
                response = try await self.read("/api/v3/song/detail", fields, credential)
            } catch NeteaseAccountError.emptyResponse {
                let webData = try await self.transport.requestWeb(path: "/api/v3/song/detail", fields: fields, credential: credential, retryTLS: true)
                response = try JSONDecoder().decode(Response.self, from: webData)
            }
            let privileges = NeteaseSongPayload.privilegeMap([response.privileges])
            return (response.songs?.items ?? []).compactMap {
                uniqueIDs.contains($0.id) ? $0.model(privileges: privileges) : nil
            }
        }
        if ranges.count <= 1 {
            for range in ranges {
                for model in try await fetchBatch(Array(ordered[range])) { songs[model.song.id] = model }
            }
        } else {
            let batchResults = try await withThrowingTaskGroup(of: [NeteaseDownloadSong].self) { group in
                var next = 0
                var collected: [NeteaseDownloadSong] = []
                collected.reserveCapacity(ordered.count)
                func submit(_ range: Range<Int>) {
                    let slice = Array(ordered[range])
                    group.addTask { try await fetchBatch(slice) }
                }
                for _ in 0..<min(3, ranges.count) { submit(ranges[next]); next += 1 }
                while let items = try await group.next() {
                    collected.append(contentsOf: items)
                    if next < ranges.count { submit(ranges[next]); next += 1 }
                }
                return collected
            }
            for model in batchResults { songs[model.song.id] = model }
        }
        let albumIDs = Array(Set(songs.values.compactMap { $0.song.albumID }.filter { $0 > 0 })).sorted()
        let albums = try await withThrowingTaskGroup(of: (Int64, NeteaseArtistAlbumDetail?).self) { group in
            var next = 0, result: [Int64: NeteaseArtistAlbumDetail] = [:]
            func add(_ id: Int64) {
                group.addTask {
                    do { return (id, try await self.albumDetail(id: id, credential: credential)) }
                    catch is CancellationError { throw CancellationError() }
                    catch {
                        try Task.checkCancellation()
                        if error as? NeteaseAccountError == .authenticationRequired { await onAuthenticationRequired?() }
                        return (id, nil)
                    }
                }
            }
            for _ in 0..<min(3, albumIDs.count) { add(albumIDs[next]); next += 1 }
            while let (id, album) = try await group.next() {
                if let album { result[id] = album }
                if next < albumIDs.count { add(albumIDs[next]); next += 1 }
            }
            return result
        }
        var trackIndexByAlbum: [Int64: [Int64: Int]] = [:]
        for id in songs.keys {
            guard var value = songs[id], let albumID = value.song.albumID, let album = albums[albumID] else { continue }
            if !album.album.artist.isEmpty { value.albumArtist = album.album.artist }
            value.year = album.album.releaseYear
            if value.trackNumber == 0 {
                let positions: [Int64: Int]
                if let cached = trackIndexByAlbum[albumID] {
                    positions = cached
                } else {
                    var built: [Int64: Int] = Dictionary(minimumCapacity: album.songs.count)
                    for (idx, s) in album.songs.enumerated() where built[s.id] == nil { built[s.id] = idx + 1 }
                    trackIndexByAlbum[albumID] = built
                    positions = built
                }
                if let position = positions[id] { value.trackNumber = position }
            }
            songs[id] = value
        }
        return ordered.compactMap { songs[$0] }
    }
}
