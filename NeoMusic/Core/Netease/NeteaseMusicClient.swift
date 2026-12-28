// Endpoint parameters follow MeloX (GPL-3.0), 1fe5fbab3f554e8529c4847fc54281a472b7b61a.
import Foundation

final class NeteaseMusicClient: Sendable {
    let transport: NeteaseAccountClient
    init(transport: NeteaseAccountClient = NeteaseAccountClient()) { self.transport = transport }
    @concurrent func read<T: Decodable & Sendable>(_ path: String, _ fields: [String: any Sendable], _ credential: NeteaseCredential?) async throws -> T {
        try await transport.decoded(path: path, fields: fields, credential: credential, retryTLS: true)
    }
    @concurrent func playlists(userID: Int64, credential: NeteaseCredential) async throws -> [NeteaseMusicPlaylist] {
        struct Response: Decodable { let playlist: [Playlist]; let more: Bool }
        return try await NeteasePagination.collect(id: \.id) { offset in
            let page: Response = try await read("/api/user/playlist", ["uid": userID, "limit": 200, "offset": offset], credential)
            let items = page.playlist.map { item in
                var value = item.model
                value.isSubscribed = item.subscribed == true && value.creatorID != userID && !value.isFavorites
                value.isFavorites = value.isFavorites && value.creatorID == userID
                return value
            }
            return .init(items: items, hasMore: page.more, advance: 200)
        }
    }
    @concurrent func detail(id: Int64, credential: NeteaseCredential?, trackLimit: Int? = nil,
                            prefetched: [NeteaseMusicSong] = []) async throws -> NeteasePlaylistDetail {
        struct Response: Decodable {
            let playlist: Playlist
            let privileges: NeteaseSongPayload.LossyList<NeteaseSongPayload.Privilege>?
        }
        let response: Response = try await read("/api/v6/playlist/detail", ["id": id, "n": min(max(trackLimit ?? 100, 0), 100), "s": 0], credential)
        guard let ids = response.playlist.trackIds else { throw NeteaseAccountError.invalidResponse }
        let privileges = NeteaseSongPayload.privilegeMap([response.privileges, response.playlist.privileges])
        var dates: [Int64: Date] = [:]
        for item in ids { if let at = item.at, at > 0 { dates[item.id] = Date(timeIntervalSince1970: at / 1000) } }
        let detail = NeteasePlaylistDetail(playlist: response.playlist.model, songs: [], addedTimes: dates,
                                           trackIDs: ids.map(\.id), loadedTrackCount: 0)
        let responseTracks = (response.playlist.tracks?.items ?? []).map { $0.model(privileges: privileges) }
        return try await load(detail, through: min(max(trackLimit ?? ids.count, 0), ids.count),
                              prefetched: prefetched.filter { !$0.unavailable } + responseTracks,
                              credential: credential)
    }
    @concurrent func loadMore(_ detail: NeteasePlaylistDetail, credential: NeteaseCredential?, limit: Int = 100) async throws -> NeteasePlaylistDetail {
        try Task.checkCancellation()
        guard !detail.isComplete else { return detail }
        return try await load(detail, through: min(detail.nextOffset + max(1, limit), detail.orderedTrackIDs.count),
                              credential: credential)
    }

    @concurrent func complete(_ detail: NeteasePlaylistDetail, credential: NeteaseCredential?) async throws -> NeteasePlaylistDetail {
        try Task.checkCancellation()
        guard !detail.isComplete else { return detail }
        return try await load(detail, through: detail.orderedTrackIDs.count, credential: credential)
    }

    private func load(_ detail: NeteasePlaylistDetail, through end: Int, prefetched: [NeteaseMusicSong] = [],
                      credential: NeteaseCredential?) async throws -> NeteasePlaylistDetail {
        try Task.checkCancellation()
        let ids = Array(detail.orderedTrackIDs.prefix(end))
        var lookup = Dictionary((detail.songs + prefetched).map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        var seen = Set<Int64>()
        let missing = ids.filter { lookup[$0] == nil && seen.insert($0).inserted }
        let batches = stride(from: 0, to: missing.count, by: 100).map { Array(missing[$0..<min($0 + 100, missing.count)]) }
        try await withThrowingTaskGroup(of: [NeteaseMusicSong].self) { group in
            var next = 0
            for _ in 0..<min(3, batches.count) {
                let batch = batches[next]
                next += 1
                group.addTask { try await self.songs(ids: batch, credential: credential) }
            }
            while let songs = try await group.next() {
                for song in songs { lookup[song.id] = song }
                if next < batches.count {
                    let batch = batches[next]
                    next += 1
                    group.addTask { try await self.songs(ids: batch, credential: credential) }
                }
            }
        }
        try Task.checkCancellation()
        return .init(playlist: detail.playlist, songs: ids.compactMap { lookup[$0] }, addedTimes: detail.addedTimes, trackIDs: detail.orderedTrackIDs, loadedTrackCount: end)
    }

    @concurrent func songs(ids: [Int64], credential: NeteaseCredential?) async throws -> [NeteaseMusicSong] {
        struct Response: Decodable {
            let songs: NeteaseSongPayload.LossyList<Song>?
            let privileges: NeteaseSongPayload.LossyList<NeteaseSongPayload.Privilege>?
        }
        try Task.checkCancellation()
        let data = try JSONSerialization.data(withJSONObject: ids.map { ["id": $0] })
        let fields: [String: any Sendable] = ["c": String(decoding: data, as: UTF8.self)]
        let response: Response
        do {
            response = try await read("/api/v3/song/detail", fields, credential)
        } catch NeteaseAccountError.emptyResponse {
            let webData = try await transport.requestWeb(path: "/api/v3/song/detail", fields: fields, credential: credential, retryTLS: true)
            response = try JSONDecoder().decode(Response.self, from: webData)
        }
        let privileges = NeteaseSongPayload.privilegeMap([response.privileges])
        return (response.songs?.items ?? []).map { $0.model(privileges: privileges) }
    }

    @concurrent func homeRecommendations(credential: NeteaseCredential?) async throws -> [NeteaseMusicPlaylist] {
        struct Item: Decodable {
            let id: Int64; let name: String; let picUrl: String?; let trackCount: Int?
            struct Creator: Decodable { let userId: Int64; let nickname: String }
            let creator: Creator?
        }
        struct Response: Decodable { let result: [Item]?; let recommend: [Item]? }
        let path = credential == nil ? "/api/personalized/playlist" : "/api/v1/discovery/recommend/resource"
        let fields: [String: any Sendable] = ["limit": 30, "total": true, "n": 1000]
        let response: Response
        do {
            response = try await read(path, fields, credential)
        } catch let error as NeteaseAccountError where credential != nil && (error == .invalidResponse || error.isEmptyResponse) {
            let webData = try await transport.requestWeb(path: path, fields: fields, credential: credential, retryTLS: true)
            response = try JSONDecoder().decode(Response.self, from: webData)
        }
        guard let items = response.result ?? response.recommend else { throw NeteaseAccountError.invalidResponse }
        var seen = Set<Int64>()
        return items.filter { seen.insert($0.id).inserted }.map {
            .init(id: $0.id, title: $0.name, creator: $0.creator?.nickname ?? "", creatorID: $0.creator?.userId ?? 0,
                  artworkURL: Self.url($0.picUrl), trackCount: $0.trackCount ?? 0, isFavorites: false)
        }
    }
    @concurrent func dailyRecommendations(credential: NeteaseCredential) async throws -> [NeteaseMusicSong] {
        struct Payload: Decodable {
            let dailySongs: [Song]
            let privileges: NeteaseSongPayload.LossyList<NeteaseSongPayload.Privilege>?
        }
        struct Response: Decodable { let data: Payload }
        let response: Response
        do {
            response = try await read("/api/v3/discovery/recommend/songs", [:], credential)
        } catch let error as NeteaseAccountError where error == .invalidResponse || error.isEmptyResponse {
            let webData = try await transport.requestWeb(path: "/api/v3/discovery/recommend/songs", fields: [:], credential: credential, retryTLS: true)
            response = try JSONDecoder().decode(Response.self, from: webData)
        }
        let privileges = NeteaseSongPayload.privilegeMap([response.data.privileges])
        var seen = Set<Int64>()
        return response.data.dailySongs.filter { seen.insert($0.id).inserted }.map { $0.model(privileges: privileges) }
    }
    @concurrent func styleDailyRecommendations(credential: NeteaseCredential) async throws -> (tags: [NeteaseStyleTag], songs: [NeteaseMusicSong]) {
        struct SongsWrapper: Decodable {
            struct Payload: Decodable { let dailySongs: [NeteaseSongPayload.Home]? }
            let data: Payload?
        }
        let path = "/api/homepage/category/daily/song/list"
        let rawData: Data
        let decodedSongs: [NeteaseSongPayload.Home]
        do {
            let first = try await transport.request(path: path, fields: [:], credential: credential, retryTLS: true)
            if let wrapper = try? JSONDecoder().decode(SongsWrapper.self, from: first),
               let list = wrapper.data?.dailySongs {
                rawData = first
                decodedSongs = list
            } else {
                throw NeteaseAccountError.invalidResponse
            }
        } catch let error as NeteaseAccountError where error == .invalidResponse || error.isEmptyResponse {
            let webData = try await transport.requestWeb(path: path, fields: [:], credential: credential, retryTLS: true)
            guard let wrapper = try? JSONDecoder().decode(SongsWrapper.self, from: webData),
                  let list = wrapper.data?.dailySongs else {
                throw NeteaseAccountError.invalidResponse
            }
            rawData = webData
            decodedSongs = list
        }
        var seen = Set<Int64>()
        let songs = decodedSongs.map(\.model).filter { $0.id > 0 && seen.insert($0.id).inserted }
        let tags = Self.parseStyleTagsFromDailyResponse(rawData)
        return (tags, songs)
    }
    @concurrent func styleDailyConfigs(credential: NeteaseCredential) async throws -> [NeteaseStyleCategory] {
        let path = "/api/homepage/daily/song/config/get"
        let rawData: Data
        do {
            rawData = try await transport.request(path: path, fields: [:], credential: credential, retryTLS: true)
        } catch let error as NeteaseAccountError where error == .invalidResponse || error.isEmptyResponse {
            rawData = try await transport.requestWeb(path: path, fields: [:], credential: credential, retryTLS: true)
        }
        return Self.parseStyleCategories(from: rawData)
    }
    @concurrent func saveStyleDailyTag(categoryID: Int64, tagIDs: [Int64], credential: NeteaseCredential) async throws {
        let idsLiteral = tagIDs.map(String.init).joined(separator: ",")
        let tagsJSON = #"{"tagIds":[\#(idsLiteral)],"categoryId":\#(categoryID)}"#
        let path = "/api/homepage/daily/song/tag/save"
        struct SaveResponse: Decodable { let code: Int }
        let response: SaveResponse = try await read(path, ["tags": tagsJSON], credential)
        guard response.code == 200 else {
            throw NeteaseAccountError.server(response.code)
        }
    }

    private nonisolated static func parseInt64(_ raw: Any?) -> Int64? {
        if let n = raw as? Int64 { return n }
        if let n = raw as? Int { return Int64(n) }
        if let n = raw as? NSNumber { return n.int64Value }
        if let s = raw as? String { return Int64(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    private nonisolated static func parseStyleTagsFromDailyResponse(_ data: Data) -> [NeteaseStyleTag] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = root["data"] as? [String: Any] else {
            return []
        }
        let categories = extractCategories(from: payload["tags"] ?? payload)
        return categories.flatMap(\.tags)
    }

    nonisolated static func parseStyleCategories(from data: Data) -> [NeteaseStyleCategory] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        let target = root["data"] ?? root
        return extractCategories(from: target)
    }

    private nonisolated static func extractCategories(from node: Any) -> [NeteaseStyleCategory] {
        var collected: [(id: Int64, name: String, tags: [NeteaseStyleTag])] = []
        var seenTags = Set<String>()
        var syntheticCategoryIDsByName: [String: Int64] = [:]
        var nextSyntheticCategoryID: Int64 = 1000

        func appendCategory(id: Int64, name: String, rawTags: [[String: Any]]) {
            var parsed: [NeteaseStyleTag] = []
            for rawTag in rawTags {
                guard let tagID = parseInt64(rawTag["tagId"] ?? rawTag["id"]), tagID > 0 else { continue }
                let tagName = ((rawTag["tagName"] ?? rawTag["name"] ?? rawTag["title"]) as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !tagName.isEmpty else { continue }
                let catID = parseInt64(rawTag["categoryId"]) ?? id
                let catName = ((rawTag["categoryName"]) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? name
                let tag = NeteaseStyleTag(
                    tagID: tagID,
                    tagName: tagName,
                    categoryID: catID,
                    categoryName: catName
                )
                if seenTags.insert(tag.id).inserted {
                    parsed.append(tag)
                }
            }
            guard !parsed.isEmpty else { return }
            let effectiveID = parsed.first?.categoryID ?? id
            if let existingIndex = collected.firstIndex(where: { $0.id == effectiveID && (!$0.name.isEmpty || name.isEmpty) }) {
                collected[existingIndex].tags.append(contentsOf: parsed)
            } else {
                collected.append((effectiveID, name, parsed))
            }
        }

        func walk(_ current: Any, depth: Int) {
            guard depth <= 5 else { return }
            if let array = current as? [Any] {
                for element in array { walk(element, depth: depth + 1) }
                return
            }
            guard let dict = current as? [String: Any] else { return }
            let catName = ((dict["categoryName"] ?? dict["name"] ?? dict["title"]) as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let explicitCatID = parseInt64(dict["categoryId"] ?? dict["id"])

            for tagListKey in ["tagVOList", "tagList", "tags", "subTagList", "children"] {
                if let tagDicts = dict[tagListKey] as? [[String: Any]],
                   tagDicts.contains(where: { $0["tagId"] != nil || $0["tagName"] != nil }) {
                    let catID: Int64
                    if let explicitCatID {
                        catID = explicitCatID
                    } else if !catName.isEmpty, let existingID = syntheticCategoryIDsByName[catName] {
                        catID = existingID
                    } else {
                        catID = nextSyntheticCategoryID
                        nextSyntheticCategoryID += 1
                        if !catName.isEmpty {
                            syntheticCategoryIDsByName[catName] = catID
                        }
                    }
                    appendCategory(id: catID, name: catName, rawTags: tagDicts)
                }
            }

            for (key, value) in dict {
                if key == "dailySongs" || key == "orderSongs" || key == "recommendReasons" { continue }
                if value is [String: Any] || value is [Any] {
                    walk(value, depth: depth + 1)
                }
            }
        }

        walk(node, depth: 0)
        return collected.map {
            NeteaseStyleCategory(
                categoryID: $0.id,
                categoryName: $0.name.isEmpty ? "曲风" : $0.name,
                tags: $0.tags
            )
        }
    }
    @concurrent func likedIDs(userID: Int64, credential: NeteaseCredential) async throws -> Set<Int64> {
        struct Response: Decodable { let ids: [Int64] }
        let response: Response = try await read("/api/song/like/get", ["uid": userID], credential)
        return Set(response.ids)
    }
    @concurrent func setPlaylistSubscribed(id: Int64, subscribed: Bool, credential: NeteaseCredential) async throws {
        _ = try await transport.requestWeb(path: subscribed ? "/api/playlist/subscribe" : "/api/playlist/unsubscribe",
            fields: ["id": id], credential: credential, retryEmptyResponse: false)
    }
    @concurrent func setLiked(id: Int64, liked: Bool, credential: NeteaseCredential) async throws {
        _ = try await transport.request(path: "/api/radio/like", fields: ["alg": "itembased", "trackId": id, "like": liked, "time": "3"], credential: credential)
    }
    @concurrent func setLikedInPlaylist(playlistID: Int64, songID: Int64, liked: Bool, credential: NeteaseCredential) async throws {
        _ = try await transport.requestWeb(path: "/api/playlist/manipulate/tracks",
            fields: ["pid": playlistID, "trackIds": "[\(songID)]", "op": liked ? "add" : "del", "imme": "true"],
            credential: credential, retryEmptyResponse: false)
    }
    @concurrent func reportPlaybackStart(songID: Int64, sourceID: Int64?, credential: NeteaseCredential) async throws {
        guard songID > 0 else { return }
        let resolvedSource = max(0, sourceID ?? 0)
        let logEntries: [[String: Any]] = [[
            "action": "startplay",
            "json": [
                "id": String(songID),
                "type": "song",
                "mainsite": "1",
                "mainsiteWeb": "1",
                "content": "id=\(resolvedSource)"
            ]
        ]]
        let logsData = try JSONSerialization.data(withJSONObject: logEntries)
        let logsJSON = String(decoding: logsData, as: UTF8.self)
        _ = try await transport.request(
            path: "/api/feedback/weblog",
            fields: ["logs": logsJSON],
            credential: credential,
            profile: .clientLog,
            retryTLS: true
        )
    }
    @concurrent func reportPlaybackDuration(
        songID: Int64,
        sourceID: Int64?,
        sourceType: NeteasePlaybackReportSource = .list,
        seconds: Int,
        endReason: NeteasePlaybackReportEndReason = .playend,
        downloaded: Bool = false,
        wifi: Bool,
        credential: NeteaseCredential
    ) async throws {
        guard songID > 0, seconds > 0 else { return }
        let resolvedSource = max(0, sourceID ?? 0)
        var payload: [String: Any] = [
            "download": downloaded ? 1 : 0,
            "end": endReason.rawValue,
            "id": String(songID),
            "time": String(seconds),
            "type": "song",
            "wifi": wifi ? 1 : 0,
            "source": sourceType.rawValue,
            "mainsite": "1",
            "mainsiteWeb": "1",
            "content": "id=\(resolvedSource)"
        ]
        if resolvedSource > 0 {
            payload["sourceId"] = String(resolvedSource)
        }
        let logEntries: [[String: Any]] = [[
            "action": "play",
            "json": payload
        ]]
        let logsData = try JSONSerialization.data(withJSONObject: logEntries)
        let logsJSON = String(decoding: logsData, as: UTF8.self)
        _ = try await transport.request(
            path: "/api/feedback/weblog",
            fields: ["logs": logsJSON],
            credential: credential,
            profile: .clientLog,
            retryTLS: true
        )
    }
    @concurrent func stream(id: Int64, quality: NeteaseMusicQuality, credential: NeteaseCredential) async throws -> NeteaseMusicStream {
        struct Trial: Decodable {}
        struct Item: Decodable {
            let id: Int64
            let url: String?
            let expi: Double?
            let freeTrialInfo: Trial?
            let level: String?
            let type: String?
            let size: Int64?
            let md5: String?
        }
        struct Response: Decodable { let data: [Item] }
        for candidate in quality.fallbacks {
            let response: Response = try await transport.decoded(path: "/api/song/enhance/player/url/v1",
                fields: ["ids": "[\(id)]", "level": candidate.rawValue, "encodeType": "flac"],
                credential: credential, profile: .playback)
            guard let item = response.data.first(where: { $0.id == id }), item.freeTrialInfo == nil,
                  let value = item.url, let url = Self.url(value) else { continue }
            let checksum = item.md5?.lowercased()
            let validChecksum = checksum.flatMap { value in
                value.utf8.count == 32 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
                    ? value : nil
            }
            return .init(url: url, expiresAt: Date().addingTimeInterval(max(0, (item.expi ?? 300) - 30)),
                         quality: NeteaseMusicQuality.resolveServerLevel(item.level, fileExtension: item.type, requested: candidate),
                         fileExtension: item.type, byteCount: item.size.flatMap { $0 > 0 ? $0 : nil },
                         checksum: validChecksum)
        }
        throw NeteaseMusicError.unavailable
    }
    @concurrent func accompanimentStream(id: Int64, quality: NeteaseMusicQuality, credential: NeteaseCredential) async throws -> NeteaseMusicStream? {
        struct Trial: Decodable {}
        struct Item: Decodable {
            let id: Int64
            let url: String?
            let expi: Double?
            let freeTrialInfo: Trial?
            let level: String?
            let type: String?
            let size: Int64?
            let md5: String?
            let accompany: Bool

            enum CodingKeys: String, CodingKey {
                case id, url, expi, freeTrialInfo, level, type, size, md5, accompany
            }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                id = try container.decode(Int64.self, forKey: .id)
                url = try container.decodeIfPresent(String.self, forKey: .url)
                expi = try container.decodeIfPresent(Double.self, forKey: .expi)
                freeTrialInfo = try container.decodeIfPresent(Trial.self, forKey: .freeTrialInfo)
                level = try container.decodeIfPresent(String.self, forKey: .level)
                type = try container.decodeIfPresent(String.self, forKey: .type)
                size = try container.decodeIfPresent(Int64.self, forKey: .size)
                md5 = try container.decodeIfPresent(String.self, forKey: .md5)
                if let boolValue = try? container.decodeIfPresent(Bool.self, forKey: .accompany) {
                    accompany = boolValue
                } else if let intValue = try? container.decodeIfPresent(Int.self, forKey: .accompany) {
                    accompany = intValue == 1
                } else {
                    accompany = false
                }
            }
        }
        struct Response: Decodable { let data: [Item] }
        let response: Response = try await transport.decoded(
            path: "/api/song/enhance/player/url/v1",
            fields: ["ids": "[\(id)]", "level": quality.rawValue, "encodeType": "flac", "accompany": "1"],
            credential: credential,
            profile: .playback
        )
        guard let item = response.data.first(where: { $0.id == id }),
              item.accompany,
              item.freeTrialInfo == nil,
              let value = item.url,
              let url = Self.url(value) else {
            return nil
        }
        let checksum = item.md5?.lowercased()
        let validChecksum = checksum.flatMap { value in
            value.utf8.count == 32 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
                ? value : nil
        }
        return .init(
            url: url,
            expiresAt: Date().addingTimeInterval(max(0, (item.expi ?? 300) - 30)),
            quality: NeteaseMusicQuality.resolveServerLevel(item.level, fileExtension: item.type, requested: quality),
            fileExtension: item.type,
            byteCount: item.size.flatMap { $0 > 0 ? $0 : nil },
            checksum: validChecksum,
            isAccompaniment: true
        )
    }
    @concurrent func lyrics(id: Int64, credential: NeteaseCredential) async throws -> NeteaseMusicLyrics {
        struct Text: Decodable { let lyric: String? }
        struct Response: Decodable { let lrc: Text?; let tlyric: Text?; let yrc: Text?; let ytlrc: Text? }
        do {
            let response: Response = try await read("/api/song/lyric/v1",
                ["id": id, "lv": -1, "tv": -1, "yv": -1, "rv": -1, "kv": -1], credential)
            let augmented = LyricsDocument.augmentWithClock(response.lrc?.lyric ?? "", yrc: response.yrc?.lyric ?? "")
            let lrcTranslation = response.tlyric?.lyric ?? ""
            let yrcTranslation = response.ytlrc?.lyric ?? ""
            let hasLRCTranslation = !lrcTranslation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let hasYRCTranslation = !yrcTranslation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let translation: String
            switch augmented.clock {
            case .originalLRC:
                translation = hasLRCTranslation ? lrcTranslation : yrcTranslation
            case .standaloneYRC:
                translation = hasYRCTranslation ? yrcTranslation : lrcTranslation
            }
            return .init(
                original: augmented.text,
                translation: translation,
                timingChecked: true,
                timingVersion: NeteaseMusicLyrics.currentTimingVersion
            )
        } catch NeteaseAccountError.authenticationRequired {
            throw NeteaseAccountError.authenticationRequired
        } catch {
            try Task.checkCancellation()
        }
        let response: Response = try await read("/api/song/lyric", ["id": id, "lv": -1, "tv": -1], credential)
        return .init(original: response.lrc?.lyric ?? "", translation: response.tlyric?.lyric ?? "")
    }
    nonisolated static func url(_ value: String?) -> URL? {
        guard let value, !value.isEmpty else { return nil }
        if value.hasPrefix("https://") {
            return URL(string: value)
        }
        if value.hasPrefix("http://") {
            return URL(string: "https://" + value.dropFirst(7))
        }
        guard var parts = URLComponents(string: value), ["https", "http"].contains(parts.scheme) else { return nil }
        parts.scheme = "https"
        return parts.url
    }
    private struct Playlist: Decodable {
        struct Creator: Decodable { let userId: Int64?; let nickname: String? }
        struct Track: Decodable { let id: Int64; let at: Double? }
        let id: Int64; let name: String?; let creator: Creator?; let coverImgUrl: String?; let trackCount: Int?; let specialType: Int?; let subscribed: Bool?; let trackIds: [Track]?; let tracks: NeteaseSongPayload.LossyList<Song>?; let createTime: Double?; let updateTime: Double?
        let description: String?; let updateFrequency: String?; let privacy: Int?; let coverImgId: Int64?
        let privileges: NeteaseSongPayload.LossyList<NeteaseSongPayload.Privilege>?
        var model: NeteaseMusicPlaylist { .init(id: id, title: name ?? "", creator: creator?.nickname ?? "", creatorID: creator?.userId ?? 0, artworkURL: NeteaseMusicClient.url(coverImgUrl), trackCount: trackCount ?? 0, isFavorites: specialType == 5, createTime: createTime.map { Date(timeIntervalSince1970: $0 / 1000) }, updateTime: updateTime.map { Date(timeIntervalSince1970: $0 / 1000) }, description: description, updateFrequency: updateFrequency, privacy: privacy, specialType: specialType, coverID: coverImgId) }
    }
    typealias Song = NeteaseSongPayload.Music
}
