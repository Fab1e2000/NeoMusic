import Foundation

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
            do {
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
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if error as? NeteaseAccountError == .authenticationRequired {
                    throw error
                }
                if pageIndex > 1 && (!allHeroCards.isEmpty || !allBlocks.isEmpty) {
                    break
                }
                throw error
            }
        }

        // Batch-enrich recommended songs and song-seeded roaming cards with full metadata in batches of up to 100.
        var seenSongIDs = Set<Int64>()
        let songIDs: [Int64] = allBlocks
            .flatMap { block -> [Int64] in
                block.resources.compactMap { resource in
                    if let songID = resource.song?.id { return songID }
                    if resource.resourceType?.lowercased() == "similarsong" {
                        return resource.resolvedSeedSongIDs.first
                    }
                    return nil
                }
            }
            .filter { $0 > 0 && seenSongIDs.insert($0).inserted }
        var enriched = [NeteaseMusicSong]()
        for offset in stride(from: 0, to: songIDs.count, by: 100) {
            try Task.checkCancellation()
            let batch = Array(songIDs[offset...].prefix(100))
            if let details = try? await songs(ids: batch, credential: credential) {
                enriched.append(contentsOf: details)
            }
        }
        try Task.checkCancellation()
        if !enriched.isEmpty {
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
