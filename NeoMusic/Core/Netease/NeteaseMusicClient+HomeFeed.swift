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
    /// the seed artists' signature tracks and expanding with related artists.
    @concurrent func similarArtistStationSongs(
        artistIDs: [Int64],
        credential: NeteaseCredential?,
        limit: Int = 20
    ) async throws -> [NeteaseMusicSong] {
        var seenArtistIDs = Set<Int64>()
        let uniqueSeedIDs = artistIDs.filter { $0 > 0 && seenArtistIDs.insert($0).inserted }
        guard !uniqueSeedIDs.isEmpty else { throw NeteaseHomeActionError.emptySongs }

        let boundedLimit = max(1, limit)
        let primaryIDs = Array(uniqueSeedIDs.prefix(3))
        let relatedSeedIDs = Array(primaryIDs.prefix(2))

        async let seedTracksTask = fetchHotSongsByArtist(ids: primaryIDs, credential: credential)
        async let relatedArtistsTask = fetchSimilarArtistsByArtist(ids: relatedSeedIDs, credential: credential)
        let (seedTracksByArtist, relatedBySeed) = await (seedTracksTask, relatedArtistsTask)
        try Task.checkCancellation()

        var anySucceeded = false
        var firstError: Error?
        var orderedBuckets: [[NeteaseMusicSong]] = []
        for id in primaryIDs {
            guard let outcome = seedTracksByArtist[id] else { continue }
            switch outcome {
            case .success(let tracks):
                anySucceeded = true
                if !tracks.isEmpty { orderedBuckets.append(tracks) }
            case .failure(let error):
                if Self.shouldRethrowStationError(error) { throw error }
                if firstError == nil { firstError = error }
            }
        }

        var relatedLists: [[Int64]] = []
        for id in relatedSeedIDs {
            guard let outcome = relatedBySeed[id] else { continue }
            switch outcome {
            case .success(let artists):
                anySucceeded = true
                relatedLists.append(artists.map(\.id))
            case .failure(let error):
                if Self.shouldRethrowStationError(error) { throw error }
                if firstError == nil { firstError = error }
            }
        }

        let maxRelatedArtists = max(2, 5 - primaryIDs.count)
        let extraIDs = Array(
            Self.interleaveArtistIDs(relatedLists, excluding: seenArtistIDs).prefix(maxRelatedArtists)
        )
        if !extraIDs.isEmpty {
            let extraTracksByArtist = await fetchHotSongsByArtist(ids: extraIDs, credential: credential)
            try Task.checkCancellation()
            for id in extraIDs {
                guard let outcome = extraTracksByArtist[id] else { continue }
                switch outcome {
                case .success(let tracks):
                    anySucceeded = true
                    if !tracks.isEmpty { orderedBuckets.append(tracks) }
                case .failure(let error):
                    if Self.shouldRethrowStationError(error) { throw error }
                    if firstError == nil { firstError = error }
                }
            }
        }

        var station: [NeteaseMusicSong] = []
        var seenSongs = Set<Int64>()
        var cursors = Array(repeating: 0, count: orderedBuckets.count)
        var progressed = true
        while progressed && station.count < boundedLimit {
            progressed = false
            for bucketIndex in orderedBuckets.indices {
                let bucket = orderedBuckets[bucketIndex]
                while cursors[bucketIndex] < bucket.count {
                    let song = bucket[cursors[bucketIndex]]
                    cursors[bucketIndex] += 1
                    guard song.id > 0, !song.unavailable, seenSongs.insert(song.id).inserted else { continue }
                    station.append(song)
                    progressed = true
                    break
                }
                if station.count >= boundedLimit { break }
            }
        }

        if !station.isEmpty { return station }
        if !anySucceeded, let firstError { throw firstError }
        throw NeteaseHomeActionError.emptySongs
    }

    @concurrent func fetchHotSongsByArtist(
        ids: [Int64],
        credential: NeteaseCredential?
    ) async -> [Int64: Result<[NeteaseMusicSong], Error>] {
        guard !ids.isEmpty else { return [:] }
        return await withTaskGroup(of: (Int64, Result<[NeteaseMusicSong], Error>).self) { group in
            for id in ids {
                group.addTask {
                    do {
                        let detail = try await self.artistDetail(id: id, credential: credential)
                        let valid = detail.songs.filter { $0.id > 0 && !$0.unavailable }
                        return (id, .success(valid))
                    } catch {
                        return (id, .failure(error))
                    }
                }
            }
            var result: [Int64: Result<[NeteaseMusicSong], Error>] = [:]
            for await (id, outcome) in group {
                result[id] = outcome
            }
            return result
        }
    }

    @concurrent func fetchSimilarArtistsByArtist(
        ids: [Int64],
        credential: NeteaseCredential?
    ) async -> [Int64: Result<[NeteaseArtistReference], Error>] {
        guard !ids.isEmpty else { return [:] }
        return await withTaskGroup(of: (Int64, Result<[NeteaseArtistReference], Error>).self) { group in
            for id in ids {
                group.addTask {
                    do {
                        let artists = try await self.similarArtists(id: id, credential: credential)
                        return (id, .success(artists))
                    } catch {
                        return (id, .failure(error))
                    }
                }
            }
            var result: [Int64: Result<[NeteaseArtistReference], Error>] = [:]
            for await (id, outcome) in group {
                result[id] = outcome
            }
            return result
        }
    }

    nonisolated static func interleaveArtistIDs(
        _ lists: [[Int64]],
        excluding: Set<Int64> = []
    ) -> [Int64] {
        var seen = excluding
        var result: [Int64] = []
        var cursors = Array(repeating: 0, count: lists.count)
        var progressed = true
        while progressed {
            progressed = false
            for listIndex in lists.indices {
                let list = lists[listIndex]
                while cursors[listIndex] < list.count {
                    let id = list[cursors[listIndex]]
                    cursors[listIndex] += 1
                    guard id > 0, seen.insert(id).inserted else { continue }
                    result.append(id)
                    progressed = true
                    break
                }
            }
        }
        return result
    }

    private nonisolated static func shouldRethrowStationError(_ error: Error) -> Bool {
        Task.isCancelled
            || error is CancellationError
            || (error as? URLError)?.code == .cancelled
            || error as? NeteaseAccountError == .authenticationRequired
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
