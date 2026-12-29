import Foundation

extension NeteaseMusicStore {
    func applyMonitoredNetworkPath(isOffline offline: Bool, isCellular cellular: Bool?) {
        updateOfflineStatus(offline)
        guard !offline, let cellular else {
            pendingNetworkTypeTask?.cancel()
            pendingNetworkTypeTask = nil
            pendingNetworkIsCellular = nil
            return
        }
        isImmediateCellular = cellular
        if !hasResolvedInitialNetworkType {
            updateNetworkType(isCellular: cellular)
            return
        }
        if cellular == isCellular {
            pendingNetworkTypeTask?.cancel()
            pendingNetworkTypeTask = nil
            pendingNetworkIsCellular = nil
            return
        }
        if pendingNetworkIsCellular == cellular, pendingNetworkTypeTask != nil { return }
        pendingNetworkTypeTask?.cancel()
        pendingNetworkIsCellular = cellular
        guard networkTypeDebounce > .zero else {
            updateNetworkType(isCellular: cellular)
            return
        }
        let delay = networkTypeDebounce
        pendingNetworkTypeTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self,
                  !self.isOffline,
                  self.pendingNetworkIsCellular == cellular else { return }
            self.updateNetworkType(isCellular: cellular)
        }
    }

    func stream(songID: Int64) async throws -> NeteaseMusicStream {
        let quality = playbackQuality
        return try await run { [client] in try await client.stream(id: songID, quality: quality, credential: $0) }
    }

    func cachedAccompanimentURL(owner: Int64, songID: Int64) -> URL? {
        streamCache.cachedAccompanimentURL(owner: owner, songID: songID)
    }

    func invalidateAccompanimentProbes(reason error: Error = AccompanimentProbeInvalidationError.qualityChanged) {
        accompanimentCache.removeAll()
        let pending = accompanimentProbeTasks.values
        accompanimentProbeTasks.removeAll()
        for entry in pending {
            entry.cancelAll(with: error)
        }
    }

    func probeAccompaniment(songID: Int64) async throws -> NeteaseMusicStream? {
        for attempt in 0..<3 {
            do {
                return try await probeAccompanimentOnce(songID: songID)
            } catch AccompanimentProbeInvalidationError.qualityChanged {
                try Task.checkCancellation()
                guard attempt < 2 else { throw URLError(.cancelled) }
                continue
            }
        }
        throw URLError(.cancelled)
    }

    private func probeAccompanimentOnce(songID: Int64) async throws -> NeteaseMusicStream? {
        try Task.checkCancellation()
        if isOffline {
            if let owner = userID, let local = cachedAccompanimentURL(owner: owner, songID: songID) {
                return NeteaseMusicStream(
                    url: local,
                    expiresAt: .distantFuture,
                    quality: playbackQuality,
                    fileExtension: local.pathExtension,
                    isAccompaniment: true
                )
            }
            throw URLError(.notConnectedToInternet)
        }
        let quality = playbackQuality
        let key = AccompanimentCacheKey(songID: songID, quality: quality)
        if let cached = accompanimentCache[songID] {
            switch cached {
            case .unavailable:
                return nil
            case .available(let stream) where stream.expiresAt > Date():
                return stream
            case .available:
                accompanimentCache.removeValue(forKey: songID)
            }
        }
        let revision = generation
        let inFlight: AccompanimentProbeInFlight
        if let existing = accompanimentProbeTasks[key], !existing.isCompleted {
            inFlight = existing
        } else {
            let created = AccompanimentProbeInFlight()
            accompanimentProbeTasks[key] = created
            let task = Task<Void, Never> { @MainActor [weak self, weak created] in
                guard let created else { return }
                guard let self else {
                    created.finish(.failure(CancellationError()))
                    return
                }
                do {
                    let result = try await self.run { [client] credential in
                        try await client.accompanimentStream(id: songID, quality: quality, credential: credential)
                    }
                    if self.generation == revision {
                        if self.accompanimentProbeTasks[key] === created {
                            self.accompanimentProbeTasks.removeValue(forKey: key)
                        }
                        if !created.isCompleted, self.playbackQuality == quality {
                            self.accompanimentCache[songID] = result.map(AccompanimentProbeResult.available) ?? .unavailable
                        }
                    }
                    created.finish(.success(result))
                } catch {
                    if self.generation == revision, self.accompanimentProbeTasks[key] === created {
                        self.accompanimentProbeTasks.removeValue(forKey: key)
                    }
                    created.finish(.failure(error))
                }
            }
            created.task = task
            inFlight = created
        }

        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    if inFlight.waiters.isEmpty, !inFlight.isCompleted {
                        inFlight.cancelAll()
                        if self.generation == revision, self.accompanimentProbeTasks[key] === inFlight {
                            self.accompanimentProbeTasks.removeValue(forKey: key)
                        }
                    }
                    return
                }
                if inFlight.isCompleted {
                    if self.playbackQuality == quality, let cached = self.accompanimentCache[songID] {
                        switch cached {
                        case .available(let stream): continuation.resume(returning: stream)
                        case .unavailable: continuation.resume(returning: nil)
                        }
                    } else {
                        continuation.resume(throwing: AccompanimentProbeInvalidationError.qualityChanged)
                    }
                    return
                }
                inFlight.waiters[waiterID] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self, weak inFlight] in
                guard let inFlight else { return }
                if inFlight.cancelWaiter(waiterID),
                   let self,
                   self.generation == revision,
                   self.accompanimentProbeTasks[key] === inFlight {
                    self.accompanimentProbeTasks.removeValue(forKey: key)
                }
            }
        }
    }

    func cachedStreamURL(owner: Int64, songID: Int64, stream: NeteaseMusicStream) -> URL? {
        streamCache.cachedFileURL(owner: owner, songID: songID, stream: stream)
    }

    func streamCacheConfiguration(owner: Int64, songID: Int64, stream: NeteaseMusicStream) -> OnlineStreamCachePlan {
        streamCache.makeStreamCacheConfiguration(owner: owner, songID: songID, stream: stream, isCellular: isImmediateCellular)
    }

    func autoMixSource(owner: Int64, songID: Int64, stream: NeteaseMusicStream) -> AutoMixRemoteSource? {
        guard NeteaseAutoMixFiles.supports(stream) else { return nil }
        let revision = generation
        let access = autoMixFiles.sessionAccess
        return AutoMixRemoteSource(version: stream.contentVersion) { [weak self] gate in
            guard let self else { throw CancellationError() }
            return try await self.acquireAutoMixFile(owner: owner, songID: songID, stream: stream,
                                                     revision: revision, access: access, gate: gate)
        }
    }

    private func acquireAutoMixFile(owner: Int64, songID: Int64, stream: NeteaseMusicStream, revision: UUID,
                                    access: AutoMixFileAccess, gate: AutoMixTransferGate) async throws -> AutoMixFileLease {
        guard userID == owner, sessionScope.isCurrent(revision) else { throw CancellationError() }
        return try await run { [self] credential in
            do {
                return try await autoMixFiles.acquire(owner: owner, songID: songID, stream: stream,
                                                      access: access, gate: gate)
            } catch let error where Self.isExpiredAutoMixURL(error) {
                guard let version = stream.contentVersion, await gate.isAllowed,
                      sessionScope.isCurrent(revision), !Task.isCancelled else { throw error }
                let renewed = try await client.stream(id: songID, quality: stream.quality, credential: credential)
                guard renewed.contentVersion == version, sessionScope.isCurrent(revision) else { throw error }
                return try await autoMixFiles.acquire(owner: owner, songID: songID, stream: renewed,
                                                      access: access, gate: gate)
            }
        }
    }

    private static func isExpiredAutoMixURL(_ error: any Error) -> Bool {
        guard let failure = error as? NeteaseAutoMixFileError else { return false }
        return failure == .expired
    }

    func lyrics(songID: Int64) async throws -> NeteaseMusicLyrics {
        try Task.checkCancellation()
        guard let userID else { throw NeteaseAccountError.authenticationRequired }
        if let cached = lyricCache[songID] { return cached }
        let offline = isOffline
        let scope = String(userID), key = "lyrics:\(songID)"
        let (lyrics, needsSave) = try await run { [pages, client] credential in
            let cached = try? await pages.load(NeteaseMusicLyrics.self, scope: scope, key: key)
            try Task.checkCancellation()
            let hasCurrentTiming = cached?.timingVersion == NeteaseMusicLyrics.currentTimingVersion
            if let cached, offline || hasCurrentTiming { return (cached, false) }
            do {
                let fresh = try await client.lyrics(id: songID, credential: credential)
                if fresh.original.isEmpty, let cached { return (cached, false) }
                return (fresh, true)
            } catch NeteaseAccountError.authenticationRequired {
                throw NeteaseAccountError.authenticationRequired
            } catch {
                try Task.checkCancellation()
                guard let cached else { throw error }
                return (cached, false)
            }
        }
        lyricCache[songID] = lyrics
        if needsSave { save(lyrics, key: key) }
        return lyrics
    }

    func requestArtwork(_ urls: [URL]) { artworkLoader.request(urls) }
    func cachedArtworkURL(for remote: URL) -> URL? { cachedArtworkURL(remote) }
    func cachedArtworkURL(_ remote: URL) -> URL? { artworkLoader.cachedURL(remote) }
    func cachedArtworkFile(_ remote: URL) async -> URL? { await artworkLoader.cachedFile(remote) }
    func resolveArtworkFile(_ remote: URL, cachedOnly: Bool = false) async -> URL? {
        await artworkLoader.resolveFile(remote, cachedOnly: cachedOnly)
    }

    func artwork(_ remote: URL) async throws -> URL {
        if let cached = cachedArtworkURL(remote) { return cached }
        guard remote.scheme == "https", let userID else { throw NeteaseAccountError.authenticationRequired }
        let revision = generation
        let file = try await run { [artworkCache] _ in
            try await artworkCache.imageURL(for: remote, scope: String(userID))
        }
        try Task.checkCancellation()
        guard revision == generation else { throw CancellationError() }
        PerformanceDiagnostics.event("ArtworkReady"); onArtworkChange?([remote])
        return file
    }

    func prepareEditingTracks(_ id: Int64) async throws {
        try await restorePlaylist(id: id)
        if details[id]?.trackIDs == nil {
            guard await load(id: id, mode: .refresh), details[id]?.trackIDs != nil else {
                throw PlaylistWriteFailure.message("请联网载入一次歌单后再编辑。")
            }
        }
    }

    func confirmedEditingOrder(_ id: Int64) async throws -> [Int64] {
        guard let owner = userID else { throw NeteaseAccountError.authenticationRequired }
        let revision = generation
        let existing = details[id]
        let detail = try await run { [client] credential in
            try await client.detail(id: id, credential: credential,
                trackLimit: max(existing?.nextOffset ?? 0, NeteasePlaylistDetail.initialPageSize),
                prefetched: existing?.songs ?? [])
        }
        guard revision == generation, !Task.isCancelled else { throw CancellationError() }
        guard detail.playlist.id == id, detail.playlist.isManageable(by: owner),
              let ids = detail.trackIDs, ids.count == detail.playlist.trackCount else {
            throw PlaylistWriteFailure.message("无法确认歌单的编辑权限或完整曲序，请刷新后再试。")
        }
        apply(detail)
        onChange?()
        return ids
    }

    func fullTrackIDs(_ id: Int64) -> [Int64]? { details[id]?.trackIDs }

    func createAccountPlaylist(name: String, isPublic: Bool, creatorName: String) async throws -> Int64 {
        guard let owner = userID else { throw NeteaseAccountError.authenticationRequired }
        guard !isOffline else { throw PlaylistWriteFailure.message("新建网易云歌单需要联网。") }
        let revision = generation
        let id: Int64
        do {
            id = try await run { [client] in try await client.createPlaylist(name: name, isPublic: isPublic, credential: $0) }
        } catch {
            guard revision == generation, !Task.isCancelled else { throw CancellationError() }
            switch error {
            case NeteaseAccountError.http(500...599), NeteaseAccountError.http(408),
                 NeteaseAccountError.network, NeteaseAccountError.invalidResponse, NeteaseAccountError.emptyResponse,
                 is URLError, is DecodingError:
                _ = await refreshPlaylists(userID: owner, revision: revision)
                guard generation == revision, !Task.isCancelled else { throw CancellationError() }
                throw PlaylistWriteFailure.creationUnconfirmed
            default: throw error
            }
        }
        guard generation == revision, !Task.isCancelled else { throw CancellationError() }
        let item = NeteaseMusicPlaylist(id: id, title: name, creator: creatorName, creatorID: owner,
            artworkURL: nil, trackCount: 0, isFavorites: false, createTime: Date(),
            privacy: isPublic ? 0 : 10, specialType: 0)
        listWriteRevision = UUID()
        playlists.removeAll { $0.id == id }
        playlists.insert(item, at: 0)
        apply(.init(playlist: item, songs: [], addedTimes: [:], trackIDs: [], loadedTrackCount: 0))
        saveSummary()
        onChange?()
        AppLogger.library.notice("action.playlist.create.ok playlist_id=\(id) public=\(isPublic)")
        return id
    }

    func changeAccountPlaylist(_ id: Int64, change: NeteasePlaylistChange) async throws {
        guard let owner = userID, playlists.contains(where: { $0.id == id && $0.isManageable(by: owner) }) else {
            throw NeteaseAccountError.authenticationRequired
        }
        guard !isOffline else { throw PlaylistWriteFailure.message("这项歌单修改需要联网。") }
        let revision = generation
        guard writingPlaylistIDs.insert(id).inserted else { throw PlaylistWriteFailure.message("这张歌单正在保存，请稍后重试。") }
        defer { if revision == generation { writingPlaylistIDs.remove(id) } }
        if let pending = detailTasks[id] { _ = await pending.value }
        guard revision == generation, !Task.isCancelled else { throw CancellationError() }
        try await restorePlaylist(id: id)
        guard revision == generation, !Task.isCancelled else { throw CancellationError() }
        let existing = details[id]
        let prefetchedSongs = Self.prefetchedSongs(for: change, existing: existing, storeSongs: songs)
        do {
            let detail = try await run { [client] in
                try await client.write(change, id: id, owner: owner, credential: $0,
                                       cachedDetail: existing, prefetchedSongs: prefetchedSongs)
            }
            guard revision == generation, !Task.isCancelled else { throw CancellationError() }
            if let detail {
                if let index = playlists.firstIndex(where: { $0.id == id }) { playlists[index] = detail.playlist }
                apply(detail)
                if detail.hasInitialPage {
                    detailDates[id] = Date()
                } else {
                    detailDates.removeValue(forKey: id)
                }
            } else {
                playlists.removeAll { $0.id == id }
                details[id] = nil
                playlistTracks[id] = nil
                morePlaylistIDs.remove(id)
            }
            listWriteRevision = UUID()
            saveSummary()
            onChange?()
            AppLogger.library.notice("action.playlist.edit.ok playlist_id=\(id) kind=\(change.diagnosticKind, privacy: .public)")
        } catch {
            AppLogger.failure(AppLogger.library, "action.playlist.edit.fail", error: error)
            guard revision == generation, !Task.isCancelled else { throw CancellationError() }
            if let fresh = try? await run({ [client] in
                try await client.detail(id: id, credential: $0,
                                        trackLimit: max(NeteasePlaylistDetail.initialPageSize, existing?.nextOffset ?? 0),
                                        prefetched: existing?.songs ?? [])
            }), generation == revision {
                apply(fresh)
                if let index = playlists.firstIndex(where: { $0.id == id }) { playlists[index] = fresh.playlist }
                listWriteRevision = UUID()
                saveSummary()
                onChange?()
            }
            throw error
        }
    }

    private static func prefetchedSongs(for change: NeteasePlaylistChange,
                                        existing: NeteasePlaylistDetail?,
                                        storeSongs: [Int64: NeteaseMusicSong]) -> [NeteaseMusicSong] {
        guard case .tracks(let trackChange) = change else { return [] }
        let referencedIDs: [Int64] = switch trackChange {
        case .prepend(let ids): ids
        case .edit(_, let desired): desired
        case .remove: []
        }
        var seen = Set(existing?.songs.map(\.id) ?? [])
        var resolved: [NeteaseMusicSong] = []
        for songID in referencedIDs where seen.insert(songID).inserted {
            if let song = storeSongs[songID] { resolved.append(song) }
        }
        return resolved
    }

    func recordPlaybackStart(ownerID: String, songID: Int64, sourceID: Int64?) {
        guard !isOffline, songID > 0, let userID, String(userID) == ownerID, let credential else { return }
        enqueuePlaybackReport(ownerID: ownerID, credential: credential) { [client] activeCredential in
            try await client.reportPlaybackStart(songID: songID, sourceID: sourceID, credential: activeCredential)
        }
    }

    func recordPlaybackDuration(
        ownerID: String,
        songID: Int64,
        sourceID: Int64?,
        sourceType: NeteasePlaybackReportSource = .list,
        seconds: Int,
        endReason: NeteasePlaybackReportEndReason = .playend,
        downloaded: Bool = false,
        recordedAt: Date = Date()
    ) {
        guard songID > 0, seconds > 0, let userID, String(userID) == ownerID, credential != nil else { return }
        let entry = NeteasePendingPlaybackReport(
            id: UUID(),
            ownerID: userID,
            songID: songID,
            sourceID: sourceID,
            sourceType: sourceType,
            seconds: seconds,
            endReason: endReason,
            downloaded: downloaded,
            wifi: !isCellular,
            recordedAt: recordedAt
        )
        playbackReports.append(entry, now: recordedAt)
        if !isOffline {
            flushPendingPlaybackReports(now: recordedAt)
        }
    }

    func savePlaybackReportDraft(
        ownerID: String,
        songID: Int64,
        sourceID: Int64?,
        sourceType: NeteasePlaybackReportSource,
        seconds: Int,
        downloaded: Bool,
        recordedAt: Date = Date()
    ) {
        guard songID > 0, seconds > 0, let userID, String(userID) == ownerID, credential != nil else { return }
        let draft = NeteasePendingPlaybackReport(
            id: UUID(),
            ownerID: userID,
            songID: songID,
            sourceID: sourceID,
            sourceType: sourceType,
            seconds: seconds,
            endReason: .interrupt,
            downloaded: downloaded,
            wifi: !isCellular,
            recordedAt: recordedAt
        )
        playbackReports.saveDraft(draft, ownerID: userID, now: recordedAt)
    }

    func clearPlaybackReportDraft() {
        guard let userID else { return }
        playbackReports.saveDraft(nil, ownerID: userID)
    }

    func flushPendingPlaybackReports(promoteDraft: Bool = false, now: Date = Date()) {
        guard !isOffline, let userID, let credential else { return }
        let revision = generation
        let previous = playbackReportChain
        let task = sessionScope.task { [self] in
            await previous?.value
            guard !Task.isCancelled, generation == revision, !isOffline,
                  self.userID == userID, self.credential == credential else { return }
            let entries = playbackReports.loadForFlush(ownerID: userID, promoteDraft: promoteDraft, now: now)
            for entry in entries {
                guard !Task.isCancelled, generation == revision, !isOffline,
                      self.userID == userID, self.credential == credential else { break }
                do {
                    try await client.reportPlaybackDuration(
                        songID: entry.songID,
                        sourceID: entry.sourceID,
                        sourceType: entry.sourceType,
                        seconds: entry.seconds,
                        endReason: entry.endReason,
                        downloaded: entry.downloaded,
                        wifi: entry.wifi,
                        credential: credential
                    )
                    playbackReports.remove(id: entry.id, ownerID: userID)
                } catch {
                    AppLogger.failure(AppLogger.playback, "netease.playback.report", error: error)
                    if Self.shouldDropFailedPlaybackReport(after: error) {
                        playbackReports.remove(id: entry.id, ownerID: userID)
                        continue
                    }
                    break
                }
            }
        }
        playbackReportChain = task
    }

    func flushPendingPlaybackReportsBeforeLogout(whileCurrent: @escaping @MainActor () -> Bool) async {
        guard !isOffline, let userID, let credential else { return }
        let entries = playbackReports.loadForFlush(ownerID: userID, promoteDraft: true)
        guard !entries.isEmpty else { return }
        if let pending = playbackReportChain {
            await pending.value
        }
        guard whileCurrent(), !Task.isCancelled, !isOffline else { return }
        let remaining = playbackReports.loadForFlush(ownerID: userID, promoteDraft: false)
        for entry in remaining {
            guard whileCurrent(), !Task.isCancelled, !isOffline else { break }
            do {
                try await client.reportPlaybackDuration(
                    songID: entry.songID,
                    sourceID: entry.sourceID,
                    sourceType: entry.sourceType,
                    seconds: entry.seconds,
                    endReason: entry.endReason,
                    downloaded: entry.downloaded,
                    wifi: entry.wifi,
                    credential: credential
                )
                playbackReports.remove(id: entry.id, ownerID: userID)
            } catch {
                AppLogger.failure(AppLogger.playback, "netease.playback.report", error: error)
                if Self.shouldDropFailedPlaybackReport(after: error) {
                    playbackReports.remove(id: entry.id, ownerID: userID)
                    continue
                }
                break
            }
        }
    }

    private static func shouldDropFailedPlaybackReport(after error: Error) -> Bool {
        switch error {
        case NeteaseAccountError.server(let code):
            return (400..<500).contains(code) && code != 401 && code != 405 && code != 408 && code != 429
        case NeteaseAccountError.http(let status):
            return (400..<500).contains(status) && status != 401 && status != 405 && status != 408 && status != 429
        case let webError as NeteaseWebResponseError:
            return (400..<500).contains(webError.code) && webError.code != 401 && webError.code != 405 && webError.code != 408 && webError.code != 429
        default:
            return false
        }
    }

    private func enqueuePlaybackReport(ownerID: String,
                                       credential: NeteaseCredential,
                                       operation: @escaping @Sendable (NeteaseCredential) async throws -> Void) {
        let revision = generation
        let previous = playbackReportChain
        let task = sessionScope.task { [self] in
            await previous?.value
            guard !Task.isCancelled, generation == revision, !isOffline,
                  userID.map(String.init) == ownerID, self.credential == credential else { return }
            do {
                try await operation(credential)
            } catch {
                AppLogger.failure(AppLogger.playback, "netease.playback.report", error: error)
            }
        }
        playbackReportChain = task
    }
}
