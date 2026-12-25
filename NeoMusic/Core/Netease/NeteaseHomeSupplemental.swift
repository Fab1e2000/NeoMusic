import Foundation

// Endpoints follow NeteaseCloudMusicApiEnhanced/api-enhanced (GPL-3.0).
// Playback and new-song parameters follow MeloX (GPL-3.0).
enum NeteaseHomeSupplemental {
    struct Intelligence: Decodable, Sendable {
        struct Item: Decodable, Sendable { let id: Int64 }
        let data: [Item]
        var songIDs: [Int64] {
            var seen = Set<Int64>()
            return data.map(\.id).filter { $0 > 0 && seen.insert($0).inserted }
        }
    }
    struct SongBatch: Decodable, Sendable {
        let data: [Song]
        var songs: [NeteaseMusicSong] { NeteaseHomeSupplemental.songs(data) }
    }
    struct PersonalizedNewSongs: Decodable, Sendable {
        struct Entry: Decodable, Sendable {
            let song: Song?
        }
        let result: [Entry]?
        var songs: [NeteaseMusicSong] {
            NeteaseHomeSupplemental.songs((result ?? []).compactMap(\.song))
        }
    }
    struct Similar: Decodable, Sendable {
        let songs: [Song]
        var models: [NeteaseMusicSong] { NeteaseHomeSupplemental.songs(songs) }
    }
    typealias Song = NeteaseSongPayload.Home
    private static func songs(_ items: [Song]) -> [NeteaseMusicSong] {
        var seen = Set<Int64>()
        return items.map(\.model).filter { $0.id > 0 && !$0.title.isEmpty && seen.insert($0.id).inserted }
    }
    struct Charts: Decodable, Sendable {
        struct Chart: Decodable, Sendable {
            let id: Int64
            let name: String
            let coverImgUrl: String?
        }
        let list: [Chart]
        var block: NeteaseHomeFeed.Block {
            var seen = Set<Int64>()
            let resources = list.filter { $0.id > 0 && !$0.name.isEmpty && seen.insert($0.id).inserted }.map {
                NeteaseHomeFeed.Resource(type: "list", id: $0.id, title: $0.name, artist: "", image: $0.coverImgUrl)
            }
            return NeteaseHomeSupplemental.block(code: "NEOMUSIC_CHARTS", title: "排行榜", resources: resources)
        }
    }
    struct Followed: Decodable, Sendable {
        struct Payload: Decodable, Sendable { let newWorks: [Work] }
        struct Work: Decodable, Sendable {
            struct Title: Decodable, Sendable {
                let resourceId: Int64
                let resourceName: String
                let resourcePicUrl: String?
                let artistName: String
            }
            let blockTitle: Title
            let blockType: String
            let albumId: Int64?
        }
        let data: Payload
        var block: NeteaseHomeFeed.Block {
            var seen = Set<String>()
            let resources = data.newWorks.compactMap { work -> NeteaseHomeFeed.Resource? in
                guard ["album", "song"].contains(work.blockType),
                      !work.blockTitle.resourceName.isEmpty else { return nil }
                if let albumID = work.albumId, albumID > 0 {
                    guard seen.insert("album:\(albumID)").inserted else { return nil }
                    return .init(type: "album", id: albumID, title: work.blockTitle.resourceName,
                                 artist: work.blockTitle.artistName, image: work.blockTitle.resourcePicUrl)
                }
                if work.blockType == "album", work.blockTitle.resourceId > 0 {
                    let albumID = work.blockTitle.resourceId
                    guard seen.insert("album:\(albumID)").inserted else { return nil }
                    return .init(type: "album", id: albumID, title: work.blockTitle.resourceName,
                                 artist: work.blockTitle.artistName, image: work.blockTitle.resourcePicUrl)
                }
                if work.blockType == "song", work.blockTitle.resourceId > 0 {
                    let songID = work.blockTitle.resourceId
                    guard seen.insert("song:\(songID)").inserted else { return nil }
                    let song = NeteaseMusicSong(
                        id: songID,
                        title: work.blockTitle.resourceName,
                        artist: work.blockTitle.artistName,
                        album: "",
                        artworkURL: NeteaseMusicClient.url(work.blockTitle.resourcePicUrl),
                        duration: 0
                    )
                    return NeteaseHomeFeed.Resource(song: song)
                }
                return nil
            }
            return NeteaseHomeSupplemental.block(code: "NEOMUSIC_FOLLOWED_RELEASES", title: "你关注的艺人新动向", resources: resources)
        }
    }
    static func block(code: String, title: String, resources: [NeteaseHomeFeed.Resource]) -> NeteaseHomeFeed.Block {
        .init(blockCode: code, uiElement: .init(mainTitle: nil, subTitle: .init(title: title), image: nil),
              creatives: [.init(creativeId: code, creativeType: nil, uiElement: nil, resources: resources)])
    }
}

extension NeteaseHomeFeed.Resource {
    init(type: String, id: Int64, title: String, artist: String, image: String?) {
        resourceType = type
        resourceID = String(id)
        uiElement = .init(mainTitle: .init(title: title), subTitle: .init(title: artist),
                          image: .init(imageUrl: NeteaseMusicClient.url(image)?.absoluteString))
        song = nil
    }
}

enum NeteaseSimilarRoamingSourceType: String, Codable, Sendable, Equatable {
    case artist
    case song
}

extension NeteaseMusicClient {
    @concurrent func intelligenceModeSongs(playlistID: Int64, seedSongID: Int64,
                                           credential: NeteaseCredential) async throws -> [NeteaseMusicSong] {
        let response: NeteaseHomeSupplemental.Intelligence = try await read("/api/playmode/intelligence/list",
            ["songId": seedSongID, "type": "fromPlayOne", "playlistId": playlistID,
             "startMusicId": seedSongID, "count": 1], credential)
        let ids = response.songIDs
        guard !ids.isEmpty else { return [] }
        let details = try await songs(ids: ids, credential: credential)
        let lookup = Dictionary(details.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        return ids.compactMap { lookup[$0] }
    }
    @concurrent func personalFM(credential: NeteaseCredential, mode: String = "EXPLORE",
                               limit: Int = 30) async throws -> [NeteaseMusicSong] {
        let response: NeteaseHomeSupplemental.SongBatch = try await read("/api/v1/radio/get",
            ["mode": mode, "limit": min(max(limit, 1), 50)], credential)
        return response.songs
    }
    @concurrent func similarRoamingFM(
        sourceType: NeteaseSimilarRoamingSourceType,
        sourceIDs: [Int64],
        credential: NeteaseCredential,
        limit: Int = 9
    ) async throws -> [NeteaseMusicSong] {
        var seen = Set<Int64>()
        let uniqueIDs = sourceIDs.filter { $0 > 0 && seen.insert($0).inserted }
        guard !uniqueIDs.isEmpty else { return [] }
        let encodedIDs = "[\(uniqueIDs.map(String.init).joined(separator: ","))]"
        let bounded = min(max(limit, 1), 9)
        let response: NeteaseHomeSupplemental.SongBatch = try await read(
            "/api/v1/radio/get",
            [
                "mode": "SIMILAR",
                "sourceType": sourceType.rawValue,
                "sourceIds": encodedIDs,
                "limit": bounded
            ],
            credential
        )
        return response.songs
    }
    @concurrent func similarSongs(id: Int64, credential: NeteaseCredential?, limit: Int = 50) async throws -> [NeteaseMusicSong] {
        let bounded = min(max(limit, 1), 50)
        do {
            let response: NeteaseHomeSupplemental.Similar = try await read("/api/v1/discovery/simiSong",
                ["songid": id, "limit": bounded, "offset": 0], credential)
            return response.models
        } catch let error as NeteaseAccountError where error == .invalidResponse || error.isEmptyResponse {
            let webData = try await transport.requestWeb(path: "/api/v1/discovery/simiSong",
                fields: ["songid": id, "limit": bounded, "offset": 0], credential: credential, retryTLS: true)
            return try JSONDecoder().decode(NeteaseHomeSupplemental.Similar.self, from: webData).models
        }
    }
    @concurrent func newSongs(credential: NeteaseCredential?, limit: Int = 12) async throws -> [NeteaseMusicSong] {
        let bounded = min(max(limit, 1), 100)
        if let credential {
            let fields: [String: any Sendable] = ["type": "recommend", "limit": bounded, "areaId": 0]
            if let data = try? await transport.requestWeb(path: "/api/personalized/newsong", fields: fields, credential: credential, retryTLS: true),
               let personalized = try? JSONDecoder().decode(NeteaseHomeSupplemental.PersonalizedNewSongs.self, from: data),
               !personalized.songs.isEmpty {
                return Array(personalized.songs.prefix(bounded))
            }
            if let personalized: NeteaseHomeSupplemental.PersonalizedNewSongs = try? await read("/api/personalized/newsong", fields, credential),
               !personalized.songs.isEmpty {
                return Array(personalized.songs.prefix(bounded))
            }
        }
        let response: NeteaseHomeSupplemental.SongBatch = try await read("/api/v1/discovery/new/songs",
            ["areaId": 0, "total": true], credential)
        return Array(response.songs.prefix(bounded))
    }
    @concurrent func homeCharts(credential: NeteaseCredential?) async throws -> NeteaseHomeFeed.Block {
        let response: NeteaseHomeSupplemental.Charts = try await read("/api/toplist", [:], credential)
        return response.block
    }
    @concurrent func followedArtistReleases(credential: NeteaseCredential, cached: NeteaseHomeFeed.Block? = nil,
        onAuthenticationRequired: (@MainActor @Sendable () -> Void)? = nil) async throws -> NeteaseHomeFeed.Block {
        let response: NeteaseHomeSupplemental.Followed = try await read("/api/sub/artist/new/works/song/list",
            ["limit": 20, "startTimestamp": Int64(Date().timeIntervalSince1970 * 1000)], credential)
        let block = response.block
        var covers: [Int64: URL] = [:]
        for resource in cached?.resources ?? [] {
            if let id = resource.numericID, let url = resource.artworkURL { covers[id] = url }
        }
        var missingIDs: [Int64] = []
        var seenMissing = Set<Int64>()
        var missingSongIDs: [Int64] = []
        var seenMissingSongs = Set<Int64>()
        for resource in block.resources where resource.artworkURL == nil {
            if let song = resource.song, song.id > 0 {
                if seenMissingSongs.insert(song.id).inserted { missingSongIDs.append(song.id) }
            } else if resource.resourceType == "album",
                      let id = resource.numericID, covers[id] == nil, seenMissing.insert(id).inserted {
                missingIDs.append(id)
            }
        }
        if !missingIDs.isEmpty {
            let fetched = try await withThrowingTaskGroup(of: (Int64, URL?).self) { group in
                var next = 0
                var result: [Int64: URL] = [:]
                func enqueue(_ id: Int64) {
                    group.addTask {
                        try Task.checkCancellation()
                        do {
                            let detail = try await self.albumDetail(id: id, credential: credential)
                            return (id, detail.album.artworkURL)
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            try Task.checkCancellation()
                            if error as? NeteaseAccountError == .authenticationRequired { await onAuthenticationRequired?() }
                            return (id, nil)
                        }
                    }
                }
                for _ in 0..<min(5, missingIDs.count) { enqueue(missingIDs[next]); next += 1 }
                while let (id, url) = try await group.next() {
                    if let url { result[id] = url }
                    if next < missingIDs.count { enqueue(missingIDs[next]); next += 1 }
                }
                return result
            }
            for (id, url) in fetched { covers[id] = url }
        }
        var fetchedSongs: [Int64: NeteaseMusicSong] = [:]
        if !missingSongIDs.isEmpty,
           let details = try? await songs(ids: missingSongIDs, credential: credential) {
            for item in details { fetchedSongs[item.id] = item }
        }
        try Task.checkCancellation()
        let resources = block.resources.map { resource -> NeteaseHomeFeed.Resource in
            if let song = resource.song {
                if let enriched = fetchedSongs[song.id] {
                    return NeteaseHomeFeed.Resource(song: enriched)
                }
                return resource
            }
            return NeteaseHomeFeed.Resource(type: resource.resourceType ?? "album", id: resource.numericID ?? 0,
                title: resource.uiElement?.mainTitle?.title ?? "",
                artist: resource.uiElement?.subTitle?.title ?? "",
                image: (resource.artworkURL ?? resource.numericID.flatMap { covers[$0] })?.absoluteString)
        }
        return NeteaseHomeSupplemental.block(code: block.blockCode,
            title: "你关注的艺人新动向", resources: resources)
    }
}
