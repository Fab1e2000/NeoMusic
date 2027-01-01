import Foundation

@MainActor
struct SynchronousURLPlaybackResourceResolver: PlaybackResourceResolving {
    let resolveURL: (String) -> URL?
    var usesSynchronousLocalResolution: Bool { true }
    var supportsSingAlong: Bool { false }
    func synchronousLocalURL(for songID: String) -> URL? { resolveURL(songID) }
    func resolveResource(for songID: String) async throws -> PlaybackResource {
        guard let url = resolveURL(songID) else { throw CocoaError(.fileReadNoSuchFile) }
        return PlaybackResource(url: url)
    }
    func probeSingAlongAvailability(for songID: String) async -> Bool? { nil }
    func resolveSingAlongResource(for songID: String, initialVocalLevel: Float) async throws -> PlaybackResource? { nil }
}

@MainActor
struct AsyncPlaybackResourceResolver: PlaybackResourceResolving {
    let resolve: @MainActor (String) async throws -> PlaybackResource
    let probeSingAlong: (@MainActor (String) async -> Bool?)?
    let resolveSingAlong: (@MainActor (String, Float) async throws -> PlaybackResource?)?

    init(
        resolve: @escaping @MainActor (String) async throws -> PlaybackResource,
        probeSingAlong: (@MainActor (String) async -> Bool?)? = nil,
        resolveSingAlong: (@MainActor (String, Float) async throws -> PlaybackResource?)? = nil
    ) {
        self.resolve = resolve
        self.probeSingAlong = probeSingAlong
        self.resolveSingAlong = resolveSingAlong
    }

    var usesSynchronousLocalResolution: Bool { false }
    var supportsSingAlong: Bool { probeSingAlong != nil || resolveSingAlong != nil }
    func synchronousLocalURL(for songID: String) -> URL? { nil }
    func resolveResource(for songID: String) async throws -> PlaybackResource {
        try await resolve(songID)
    }
    func probeSingAlongAvailability(for songID: String) async -> Bool? {
        await probeSingAlong?(songID)
    }
    func resolveSingAlongResource(for songID: String, initialVocalLevel: Float) async throws -> PlaybackResource? {
        try await resolveSingAlong?(songID, initialVocalLevel)
    }
}

@MainActor
private struct ClosureOfflineSongProvider: PlaybackOfflineSongProviding {
    let offline: @MainActor (String) -> LibrarySongItem?

    func offlineSong(for songID: String) -> LibrarySongItem? { offline(songID) }
}

extension NowPlayingModel {
    func configurePlayback(resourceResolver: any PlaybackResourceResolving, persistenceURL: URL) {
        setResourceResolver(resourceResolver)
        self.persistenceURL = persistenceURL
        if mediaSession == nil {
            mediaSession = PlaybackMediaSession(
                play: { [weak self] in if let self, !self.isPlaying { self.togglePlayback() } },
                pause: { [weak self] in if let self, self.isPlaying { self.togglePlayback() } },
                togglePlayPause: { [weak self] in self?.togglePlayback() },
                next: { [weak self] in self?.skipForward() },
                previous: { [weak self] in self?.skipBackward() },
                seek: { [weak self] in self?.seek(to: $0, source: .remote) },
                toggleFavorite: { [weak self] in self?.toggleCurrentFavoriteFromRemote() }
            )
            updateRemoteCommandAvailability()
        }
        probeCurrentTrackSingAlongAvailabilityIfNeeded()
    }

    func configurePlayback(resolveURL: @escaping (String) -> URL?, persistenceURL: URL) {
        configurePlayback(
            resourceResolver: SynchronousURLPlaybackResourceResolver(resolveURL: resolveURL),
            persistenceURL: persistenceURL
        )
    }

    func configurePlayback(
        resolveResource: @escaping @MainActor (String) async throws -> PlaybackResource,
        probeSingAlongAvailability: (@MainActor (String) async -> Bool?)? = nil,
        resolveSingAlongResource: (@MainActor (String, Float) async throws -> PlaybackResource?)? = nil,
        persistenceURL: URL
    ) {
        configurePlayback(
            resourceResolver: AsyncPlaybackResourceResolver(
                resolve: resolveResource,
                probeSingAlong: probeSingAlongAvailability,
                resolveSingAlong: resolveSingAlongResource
            ),
            persistenceURL: persistenceURL
        )
    }

    func waitForResourceResolution() async { await resourceTask?.value }

    func configureOfflineSongs(_ provider: (any PlaybackOfflineSongProviding)?) {
        setOfflineSongProvider(provider)
        reconcileOfflineAvailability()
    }

    func configureOfflineSongs(_ resolver: @escaping @MainActor (String) -> LibrarySongItem?) {
        configureOfflineSongs(ClosureOfflineSongProvider(offline: resolver))
    }

    func reconcileOfflineAvailability() {
        let previous = queue, previousUnavailable = unavailableIDs
        let currentSongs = previous.filter { song in
            song.isOnline || (!offlineSongIDs.contains(song.id) && !previousUnavailable.contains(song.id))
        }
        reconcileAvailability(songs: currentSongs)
        if previous != queue || previousUnavailable != unavailableIDs { saveQueue() }
    }

    var hasOfflineCurrentSong: Bool { hasCurrent && (offlineSongIDs.contains(current.id) || isPlayingDownloadedResource) }

    /// One-time, idempotent migration normalizing legacy file-path song IDs in persisted playback
    /// queues to canonical logical IDs while strictly preserving `QueueOccurrence.id` (UUID),
    /// `originalOrder`, `userQueuedIDs`, `recommendedEntries`, `currentIndex`, and elapsed progress.
    @discardableResult
    func normalizeLegacySongIDs(
        map: [String: String],
        resolveSong: @MainActor (String) -> LibrarySongItem?
    ) -> Bool {
        guard !map.isEmpty else { return false }
        var changed = false
        var updated = occurrences
        for index in updated.indices {
            let oldSong = updated[index].song
            guard let canonicalID = map[oldSong.id], canonicalID != oldSong.id else { continue }
            changed = true
            let replacement: LibrarySongItem
            if let offline = offlineSongProvider?.offlineSong(for: canonicalID) {
                replacement = offline
            } else if let known = resolveSong(canonicalID) {
                replacement = known
            } else if let owner = OnlineSongIdentity.parseOwnerAndSong(canonicalID)?.ownerID {
                if !hasResolvedOnlineIdentity {
                    let preserved = Self.retaggedSong(oldSong, canonicalID: canonicalID)
                    pendingRestoredSongs[canonicalID] = PlaybackSongSnapshot(preserved)
                    replacement = Self.unavailableOnlineSong(canonicalID)
                } else if owner == resolvedOnlineOwnerID {
                    replacement = Self.retaggedSong(oldSong, canonicalID: canonicalID)
                } else {
                    replacement = Self.unavailableOnlineSong(canonicalID)
                }
            } else {
                replacement = Self.retaggedSong(oldSong, canonicalID: canonicalID)
            }
            updated[index] = QueueOccurrence(replacement, id: updated[index].id)
            unavailableIDs.remove(oldSong.id)
            if replacement.unavailabilityReason == nil { unavailableIDs.remove(canonicalID) }
            else { unavailableIDs.insert(canonicalID) }
            offlineSongIDs.remove(oldSong.id)
            if offlineSongProvider?.offlineSong(for: canonicalID) != nil { offlineSongIDs.insert(canonicalID) }
        }
        if var pending = pendingPlay {
            let remappedPending = pending.songs.map { song -> LibrarySongItem in
                guard let canonicalID = map[song.id], canonicalID != song.id else { return song }
                return offlineSongProvider?.offlineSong(for: canonicalID)
                    ?? resolveSong(canonicalID)
                    ?? Self.retaggedSong(song, canonicalID: canonicalID)
            }
            if remappedPending != pending.songs {
                pending.songs = remappedPending
                pendingPlay = pending
            }
        }
        for (oldID, canonicalID) in map where pendingRestoredSongs[oldID] != nil {
            if let snapshot = pendingRestoredSongs.removeValue(forKey: oldID) {
                pendingRestoredSongs[canonicalID] = PlaybackSongSnapshot(Self.retaggedSong(snapshot.song, canonicalID: canonicalID))
                changed = true
            }
        }
        guard changed else { return false }
        occurrences = updated
        prepareNext()
        updateNowPlaying()
        saveQueue(immediate: true)
        return true
    }

    private static func retaggedSong(_ song: LibrarySongItem, canonicalID: String) -> LibrarySongItem {
        LibrarySongItem(
            id: canonicalID,
            title: song.title,
            artist: song.artist,
            album: song.album,
            albumArtist: song.albumArtist,
            trackNumber: song.trackNumber,
            artwork: song.artwork,
            albumDirectory: song.albumDirectory,
            discNumber: song.discNumber,
            artworkData: song.artworkData,
            artworkURL: song.artworkURL,
            artworkBackdrop: song.artworkBackdrop,
            duration: song.duration,
            isPinned: song.isPinned,
            addedOrder: song.addedOrder,
            isFavorite: song.isFavorite,
            favoriteAddedAt: song.favoriteAddedAt,
            unavailabilityReason: song.unavailabilityReason,
            onlineAlbumID: song.onlineAlbumID,
            artistReferences: song.artistReferences,
            year: song.year
        )
    }

    func reloadCurrentResource(onFailure: @escaping (String) -> Void = { _ in }) {
        guard hasCurrent else { return }
        if resolvingResource, loadedEntry != currentEntryID, current.isOnline, !hasOfflineCurrentSong {
            resolveCurrent(at: elapsed)
            return
        }
        guard loadedEntry == currentEntryID else { return }
        if current.isOnline, !hasOfflineCurrentSong {
            if isAutoMixEnabled { clearNextPreparation() }
            resolveCurrent(at: elapsed, replacing: true, onReplacementFailure: onFailure)
        } else {
            reloadPreparedNextResource()
        }
    }

    func reloadPreparedNextResource() {
        guard hasCurrent, loadedEntry == currentEntryID,
              requestedNext?.needsNetwork == true else { return }
        if let audio {
            if audio.isCrossfading || audio.autoMixHandoff != nil { return }
            let guardWindow = max(6.0, isConservativeCrossfadeEnabled ? crossfadeDuration + 2.0 : 6.0)
            if audio.duration > 0, audio.duration - audio.elapsed <= guardWindow { return }
        }
        clearNextPreparation()
        prepareNext()
    }

    func restoreOnlineIdentity(ownerID: String?) {
        guard !hasResolvedOnlineIdentity || resolvedOnlineOwnerID != ownerID else { return }
        PerformanceDiagnostics.restoration("player.identity.resolved signedIn=\(ownerID != nil) pendingMetadata=\(pendingRestoredSongs.count)")
        hasResolvedOnlineIdentity = true
        resolvedOnlineOwnerID = ownerID
        invalidateOnlinePlayback(ownerID: ownerID, persist: false)
        var updated = occurrences
        for index in updated.indices {
            let item = updated[index].song
            if let offline = offlineSongProvider?.offlineSong(for: item.id),
               offline.onlineOwnerID == nil || offline.onlineOwnerID == ownerID {
                updated[index].song = mergingFavorite(into: offline, from: pendingRestoredSongs[item.id]?.song ?? item)
                unavailableIDs.remove(item.id)
                continue
            }
            guard let owner = item.onlineOwnerID, owner == ownerID,
                  let snapshot = pendingRestoredSongs[item.id] else { continue }
            updated[index].song = snapshot.song
            if updated[index].song.unavailabilityReason == nil { unavailableIDs.remove(item.id) }
        }
        pendingRestoredSongs = [:]
        if updated != occurrences { occurrences = updated }
        updateNowPlaying()
        saveQueue()
        probeCurrentTrackSingAlongAvailabilityIfNeeded()
        resumePreferredAutoplay()
    }

    func invalidateOnlinePlayback(ownerID: String?, persist: Bool = true) {
        if hasResolvedOnlineIdentity {
            resolvedOnlineOwnerID = ownerID
            pendingRestoredSongs = pendingRestoredSongs.filter { $0.value.onlineOwnerID == ownerID }
        }
        clearSingAlongStateOnAccountChange()
        let interruptedPlayback = isPlaying || resolvingResource
        if hasResolvedOnlineIdentity || !sourceTitleAwaitingIdentity {
            discardSourceTitle(unlessOwnedBy: ownerID)
            sourceTitleAwaitingIdentity = false
        }
        if let activeOwner = activeReportingSession?.song.onlineOwnerID, activeOwner != ownerID {
            finishReportingSession(reason: .interrupt)
        }
        if let owner = pendingCollection?.ownerID, owner != ownerID { pendingCollection = nil }
        if let owner = activeCollection?.ownerID, owner != ownerID { activeCollection = nil }
        if pendingPlay?.belongs(to: ownerID, canPlayOffline: canPlayOffline) == false { pendingPlay = nil }
        if let owner = pendingRecommendation?.ownerID, owner != ownerID { stopAutomaticContinuation() }
        if let owner = continuation?.ownerID, owner != ownerID { stopAutomaticContinuation(); continuation = nil }
        let retryOffline = hasCurrent && resolvingResource && offlineSongProvider?.offlineSong(for: current.id) != nil
            && (ownerID == nil || current.onlineOwnerID != ownerID)
        if hasCurrent, current.isOnline, offlineSongProvider?.offlineSong(for: current.id) == nil,
           ownerID == nil || current.onlineOwnerID != ownerID {
            resourceRevision = UUID()
            resourceTask?.cancel(); resourceTask = nil; resolvingResource = false
        }
        clearNextPreparation()
        for index in occurrences.indices where occurrences[index].song.id.hasPrefix("netease:") {
            let id = occurrences[index].song.id
            if let ownerID, id.hasPrefix("netease:\(ownerID):") {
                if let offline = offlineSongProvider?.offlineSong(for: id) {
                    occurrences[index].song = mergingFavorite(into: offline, from: occurrences[index].song)
                    unavailableIDs.remove(id)
                    offlineSongIDs.insert(id)
                }
                continue
            }
            offlineSongIDs.remove(id)
            occurrences[index].song = Self.unavailableOnlineSong(id)
            unavailableIDs.insert(id)
        }
        if hasCurrent, unavailableIDs.contains(current.id), current.id.hasPrefix("netease:") {
            cancelPlaybackRetry()
            audio?.stop(); loadedEntry = nil; isPlaying = false; actualQuality = nil; loadedResourceFileExtension = nil
            if interruptedPlayback { errorMessage = "请登录原账号后重试" }
        }
        updateNowPlaying()
        if retryOffline { resolveCurrent(at: elapsed) }
        else { prepareNext() }
        if persist { saveQueue() }
    }

    func discardSourceTitle(unlessOwnedBy ownerID: String?) {
        if !Self.sourceOwner(sourceOwnerID, matches: ownerID) {
            savedSourceTitle = nil
            self.sourceOwnerID = nil
        }
    }

    static func blocksPlayback(_ song: LibrarySongItem) -> Bool {
        guard let reason = song.unavailabilityReason else { return false }
        return reason != "暂无完整音源"
    }

    static func unavailableOnlineSong(_ id: String) -> LibrarySongItem {
        LibrarySongItem(id: id, title: "在线歌曲不可用", artist: "登录原账号后可用", album: "", albumArtist: "", trackNumber: 0,
                        artwork: .missing, unavailabilityReason: "请登录原账号后重试")
    }

    func cancelPlaybackRetry(resetCount: Bool = true) {
        playbackRetryTask?.cancel()
        playbackRetryTask = nil
        retryingPlayback = false
        playbackRetryConfirmedAt = nil
        playbackRetryConfirmedElapsed = nil
        if resetCount { playbackRetryCount = 0 }
    }

    private func resetPlaybackRetryIfStabilized(at currentElapsed: Double, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard playbackRetryCount > 0 else { return }
        if playbackRetryStabilityDuration <= 0 {
            playbackRetryCount = 0
            playbackRetryConfirmedAt = nil
            playbackRetryConfirmedElapsed = nil
            return
        }
        guard let confirmedAt = playbackRetryConfirmedAt,
              let confirmedElapsed = playbackRetryConfirmedElapsed else { return }
        let sustainedTime = now - confirmedAt
        let advancedAudio = currentElapsed - confirmedElapsed
        if sustainedTime >= playbackRetryStabilityDuration || advancedAudio >= playbackRetryStabilityDuration {
            playbackRetryCount = 0
            playbackRetryConfirmedAt = nil
            playbackRetryConfirmedElapsed = nil
        }
    }

    static func actionablePlaybackErrorMessage(for error: Error) -> String? {
        if let classified = error as? PlaybackErrorClassifying {
            return classified.actionablePlaybackMessage
        }
        if let cocoa = error as? CocoaError,
           cocoa.code == .fileReadNoSuchFile || cocoa.code == .fileNoSuchFile {
            return "文件已移除或不可用"
        }
        if let urlError = error as? URLError, urlError.code == .userAuthenticationRequired {
            return "请登录网易云音乐。"
        }
        return nil
    }

    static func actionableEngineErrorMessage(for message: String) -> String? {
        message == "音乐文件不可用" ? "文件已移除或不可用" : nil
    }

    static func diagnosticTrackTag(_ song: LibrarySongItem) -> String {
        if let parsed = OnlineSongIdentity.parseOwnerAndSong(song.id), parsed.songID > 0 {
            return "online song_id=\(parsed.songID)"
        }
        if let colon = song.id.lastIndex(of: ":"),
           let songID = Int64(song.id[song.id.index(after: colon)...]),
           songID > 0 {
            return "guest song_id=\(songID)"
        }
        return "local"
    }

    func applySingAlongInteraction(trackID: String, isEnabled: Bool, vocalLevel: Double) {
        guard hasCurrent else { return }
        let clamped = vocalLevel.isFinite ? min(max(vocalLevel, 0), 1) : singAlongVocalLevel
        if current.id != trackID {
            guard let destination = activeAutoMixDestination,
                  occurrences[destination.index].song.id == trackID else { return }
            let incomingElapsed = destination.timing.incomingTimeline.elapsed()
            let limit = destination.timing.incomingTimeline.duration
            let position = limit > 0 ? min(limit, max(0, incomingElapsed)) : max(0, incomingElapsed)
            setSingAlongVocalLevelState(clamped)
            setSingAlongEnabledState(isEnabled)
            setLoadingSingAlong(isEnabled)
            select(destination.index, at: position, singAlongFallbackToOriginalOnFailure: isEnabled)
            return
        }
        setSingAlongVocalLevelState(clamped)

        if isSingAlongEnabled && isEnabled {
            // 情形 A：仅拖动滑块调节人声比例，严禁重新拉流。
            audio?.setSingAlongVocalLevel(Float(clamped))
            return
        }

        if !isSingAlongEnabled && isEnabled {
            // 情形 B：开启跟唱，清空预加载并热替换为 4 声道流（沿用记忆/当前音量，淡出后切换再淡入）。
            setSingAlongEnabledState(true)
            audio?.setSingAlongVocalLevel(Float(clamped))
            clearNextPreparation()
            setLoadingSingAlong(true)
            resolveCurrent(at: elapsed, replacing: true, fadesTransition: true, singAlongFallbackToOriginalOnFailure: true)
            return
        }

        if isSingAlongEnabled && !isEnabled {
            // 情形 C：手动关闭跟唱，保留记忆的人声比例；先平滑将当前 4 声道人声拉回 100%（无损原曲缓冲期间立刻恢复原唱），
            // 等原曲就绪后再无缝交叉淡化切换，避免弱网/大无损加载期间长期停留在伴奏状态。
            setSingAlongEnabledState(false)
            setLoadingSingAlong(false)
            clearNextPreparation()
            audio?.restoreFullVocalOnActiveStream()
            resolveCurrent(at: elapsed, replacing: true, fadesTransition: true) { [weak self] _ in
                self?.audio?.restoreFullVocalOnActiveStream()
            }
            return
        }
    }

    // A shared probe may outlive its caller. Stop waiting without joining an uncooperative resolver.
    static func inheritedAccompaniment(
        timeout: Duration = .seconds(8),
        resolve: @escaping @MainActor () async throws -> PlaybackResource?
    ) async throws -> PlaybackResource? {
        let (results, continuation) = AsyncThrowingStream<PlaybackResource?, Error>.makeStream()
        let lookup = Task { @MainActor in
            do { continuation.yield(try await resolve()) }
            catch { continuation.finish(throwing: error) }
        }
        let timer = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            continuation.finish(throwing: URLError(.timedOut))
        }
        defer {
            timer.cancel()
            lookup.cancel()
            continuation.finish()
        }
        var iterator = results.makeAsyncIterator()
        let result = try await iterator.next()
        try Task.checkCancellation()
        return result ?? nil
    }

    func resolveCurrent(at position: Double, replacing: Bool = false, requiringDownloadedFile: Bool = false,
                        resetRetries: Bool = true,
                        fadesTransition: Bool = false,
                        singAlongFallbackToOriginalOnFailure: Bool = false,
                        onReplacementFailure: ((String) -> Void)? = nil) {
        guard hasCurrent, let resolver = resourceResolver, !resolver.usesSynchronousLocalResolution else { return }
        let trackTag = Self.diagnosticTrackTag(current)
        let isSeamlessDownloadSwap = replacing && requiringDownloadedFile
        if isSeamlessDownloadSwap && isSingAlongEnabled { return }
        AppLogger.playback.notice("player.resource.request track=\(trackTag, privacy: .public) replacing=\(replacing) resume=\(position > 0) target=\(Int(position))")
        cancelPlaybackRetry(resetCount: resetRetries)
        if !isSeamlessDownloadSwap {
            clearNextPreparation()
        }
        if offlineSongProvider?.offlineSong(for: current.id) == nil, let owner = current.onlineOwnerID,
           (hasResolvedOnlineIdentity ? owner != resolvedOnlineOwnerID : unavailableIDs.contains(current.id)) {
            resourceRevision = UUID()
            resourceTask?.cancel(); resourceTask = nil; resolvingResource = false
            setLoadingSingAlong(false)
            configuringAudio = true
            audio?.stop(); loadedEntry = nil; preparedEntry = nil
            configuringAudio = false
            isPlaying = false; actualQuality = nil; loadedResourceFileExtension = nil
            errorMessage = "请登录原账号后重试"
            updateNowPlaying(); saveQueue()
            return
        }
        resourceTask?.cancel()
        let revision = UUID(), entry = occurrences[currentIndex].id, songID = current.id
        let requestedSingAlong = isSingAlongEnabled && !requiringDownloadedFile
        let requestedVocalLevel = Float(singAlongVocalLevel)
        resourceRevision = revision
        let intent = isPlaying
        if !replacing {
            configuringAudio = true
            audio?.stop(); loadedEntry = nil; preparedEntry = nil
            configuringAudio = false
            let clamped = max(0, position)
            noteReportingTrackLoad(position: clamped)
            updatingTime = true; elapsed = clamped; updatingTime = false
            isPlaying = intent
            actualQuality = nil
            loadedResourceFileExtension = nil
            updateNowPlaying()
        }
        resolvingResource = true; errorMessage = nil
        let swapGate = PlaybackSwapGate()
        let abortSingAlongEnableToOriginal: @MainActor (Bool) -> Void = { [weak self] showToast in
            guard let self else { return }
            self.resolvingResource = false
            self.resourceTask = nil
            self.setSingAlongEnabledState(false)
            self.setLoadingSingAlong(false)
            self.audio?.restoreFullVocalOnActiveStream()
            self.singAlongPresenter?.syncSingAlongState(isEnabled: false, vocalLevel: self.singAlongVocalLevel)
            if showToast {
                self.singAlongPresenter?.showSingAlongFailureMessage("跟唱伴奏加载失败，继续播放原曲")
            }
            self.syncTransport()
        }
        let singAlongTimeoutTask: Task<Void, Never>? = (requestedSingAlong && singAlongFallbackToOriginalOnFailure) ? Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(8))
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.resourceRevision == revision,
                  self.resolvingResource, swapGate.tryTimeout() else { return }
            self.resourceRevision = UUID()
            self.resourceTask?.cancel()
            abortSingAlongEnableToOriginal(true)
        } : nil
        resourceTask = Task { [weak self] in
            defer { singAlongTimeoutTask?.cancel() }
            var attemptSingAlong = requestedSingAlong
            while true {
                do {
                    var resource: PlaybackResource?
                    if attemptSingAlong, let self, resolver.supportsSingAlong {
                        do {
                            let accompaniment = if singAlongFallbackToOriginalOnFailure {
                                try await resolver.resolveSingAlongResource(for: songID, initialVocalLevel: requestedVocalLevel)
                            } else {
                                try await Self.inheritedAccompaniment {
                                    try await resolver.resolveSingAlongResource(for: songID, initialVocalLevel: requestedVocalLevel)
                                }
                            }
                            if var singAlongRes = accompaniment {
                                try Task.checkCancellation()
                                guard self.resourceRevision == revision, self.hasCurrent,
                                      self.occurrences[self.currentIndex].id == entry else { return }
                                if singAlongRes.isValid {
                                    singAlongRes.disablesAutoMix = true
                                    self.markSingAlongAvailability(trackID: songID, available: true)
                                    resource = singAlongRes
                                } else {
                                    throw URLError(.resourceUnavailable)
                                }
                            } else {
                                try Task.checkCancellation()
                                guard self.resourceRevision == revision, self.hasCurrent,
                                      self.occurrences[self.currentIndex].id == entry else { return }
                                self.markSingAlongAvailability(trackID: songID, available: false)
                                self.singAlongPresenter?.notifySingAlongAvailabilityChanged()
                                if singAlongFallbackToOriginalOnFailure {
                                    abortSingAlongEnableToOriginal(true)
                                    return
                                }
                                self.setSingAlongEnabledState(false)
                                self.setLoadingSingAlong(false)
                                self.singAlongPresenter?.syncSingAlongState(isEnabled: false, vocalLevel: self.singAlongVocalLevel)
                                attemptSingAlong = false
                            }
                        } catch is CancellationError where Task.isCancelled || self.resourceRevision != revision {
                            throw CancellationError()
                        } catch {
                            guard self.resourceRevision == revision, !Task.isCancelled else { return }
                            if singAlongFallbackToOriginalOnFailure {
                                abortSingAlongEnableToOriginal(true)
                                return
                            }
                            self.setSingAlongEnabledState(false)
                            self.setLoadingSingAlong(false)
                            self.singAlongPresenter?.syncSingAlongState(isEnabled: false, vocalLevel: self.singAlongVocalLevel)
                            self.singAlongPresenter?.showSingAlongFailureMessage("跟唱伴奏加载失败，继续播放原曲")
                            attemptSingAlong = false
                        }
                    }

                    guard let self else { return }
                    var resolved = if let resource {
                        resource
                    } else {
                        try await resolver.resolveResource(for: songID)
                    }
                    resolved.songID = songID
                    resolved.entryID = entry
                    try Task.checkCancellation()
                    guard self.resourceRevision == revision, self.hasCurrent,
                          self.occurrences[self.currentIndex].id == entry else { return }
                    if !resolved.isValid || (requiringDownloadedFile && !resolved.url.isFileURL) {
                        throw URLError(.resourceUnavailable)
                    }
                    let autoplay = self.isPlaying
                    let resume = self.elapsed
                    if resolved.isSingAlong {
                        resolved.channelMix = .fourChannelSingAlong(initialVocalLevel: Float(self.singAlongVocalLevel))
                    }
                    if replacing {
                        let replacementQuality = resolved.quality
                        let replacementURL = resolved.url
                        let replacementFileExtension = resolved.fileExtension
                        let replacementIsDownloaded = resolved.isDownloaded
                        try await self.ensureAudioEngine().replaceResource(resolved, onSwapped: {
                            if self.resourceRevision == revision, self.currentEntryID == entry {
                                self.actualQuality = replacementQuality
                                self.isPlayingDownloadedResource = replacementIsDownloaded
                                self.loadedResourceURL = replacementURL
                                self.loadedResourceFileExtension = replacementFileExtension
                                self.loadedAudioFileURL = replacementURL.isFileURL ? replacementURL : nil
                            }
                        }, fadesTransition: fadesTransition, swapGate: swapGate, shouldResume: { self.isPlaying })
                        guard self.resourceRevision == revision, !Task.isCancelled else { return }
                    } else {
                        self.configuringAudio = true
                        self.loadedEntry = entry
                        self.loadedResourceURL = resolved.url
                        self.loadedResourceFileExtension = resolved.fileExtension
                        self.loadedAudioFileURL = resolved.url.isFileURL ? resolved.url : nil
                        self.isPlayingDownloadedResource = resolved.isDownloaded
                        self.noteReportingTrackLoad(position: resume)
                        self.ensureAudioEngine().load(resource: resolved, position: resume, autoplay: autoplay)
                        self.configuringAudio = false
                    }
                    AppLogger.playback.notice("player.resource.ready track=\(trackTag, privacy: .public) replacing=\(replacing) resume=\(resume > 0)")
                    self.resolvingResource = false
                    self.setLoadingSingAlong(false)
                    self.actualQuality = resolved.quality
                    self.isPlayingDownloadedResource = resolved.isDownloaded
                    self.loadedResourceFileExtension = resolved.fileExtension
                    self.loadedAudioFileURL = resolved.url.isFileURL ? resolved.url : nil
                    self.resourceTask = nil
                    self.syncTransport(); self.saveQueue()
                    self.probeCurrentTrackSingAlongAvailabilityIfNeeded()
                    return
                } catch is CancellationError {
                    guard let self, self.resourceRevision == revision else { return }
                    if fadesTransition, let audio = self.audio {
                        if requestedSingAlong {
                            let enabled = await audio.activeResourceIsSingAlong()
                            guard self.resourceRevision == revision, self.currentEntryID == entry else { return }
                            self.setSingAlongEnabledState(enabled)
                            if enabled {
                                audio.setSingAlongVocalLevel(Float(self.singAlongVocalLevel))
                            }
                            self.singAlongPresenter?.syncSingAlongState(isEnabled: enabled, vocalLevel: self.singAlongVocalLevel)
                        } else {
                            // User explicitly requested exiting sing-along: never roll UI back to ON
                            // or re-attenuate vocals if replacement was unexpectedly cancelled.
                            self.setSingAlongEnabledState(false)
                            audio.restoreFullVocalOnActiveStream()
                            self.singAlongPresenter?.syncSingAlongState(isEnabled: false, vocalLevel: self.singAlongVocalLevel)
                        }
                    }
                    self.resolvingResource = false; self.setLoadingSingAlong(false); self.resourceTask = nil
                    self.syncTransport()
                    return
                } catch {
                    guard let self, self.resourceRevision == revision, !Task.isCancelled else { return }
                    if attemptSingAlong, singAlongFallbackToOriginalOnFailure, !swapGate.isCommitted {
                        abortSingAlongEnableToOriginal(true)
                        return
                    }
                    let playbackError = self.audio?.error
                    let actionableMessage: String? = if let playbackError {
                        Self.actionableEngineErrorMessage(for: playbackError)
                    } else {
                        Self.actionablePlaybackErrorMessage(for: error)
                    }
                    if actionableMessage == nil, !swapGate.isCommitted,
                       self.playbackRetryCount < self.playbackRetryDelays.count {
                        let delay = self.playbackRetryDelays[self.playbackRetryCount]
                        self.playbackRetryCount += 1
                        AppLogger.playback.notice("player.resource.retry attempt=\(self.playbackRetryCount)")
                        do {
                            try await Task.sleep(for: delay)
                        } catch {
                            guard self.resourceRevision == revision else { return }
                            self.resolvingResource = false; self.setLoadingSingAlong(false); self.resourceTask = nil
                            self.syncTransport()
                            return
                        }
                        guard self.resourceRevision == revision, !Task.isCancelled, self.hasCurrent,
                              self.occurrences[self.currentIndex].id == entry else { return }
                        continue
                    }
                    AppLogger.playback.error("player.resource.failed track=\(trackTag, privacy: .public) code=\((error as NSError).code)")
                    self.resolvingResource = false; self.setLoadingSingAlong(false); self.resourceTask = nil
                    if !replacing { self.isPlaying = false; self.loadedEntry = nil }
                    if swapGate.isCommitted {
                        let failedPosition = self.elapsed
                        self.configuringAudio = true
                        self.audio?.stop()
                        self.loadedEntry = nil
                        self.actualQuality = nil
                        self.loadedResourceFileExtension = nil
                        self.storedElapsed = failedPosition
                        self.isPlaying = false
                        self.configuringAudio = false
                    }
                    if isSeamlessDownloadSwap, !swapGate.isCommitted, playbackError == nil {
                        AppLogger.playback.notice("player.resource.hot_swap_skipped track=\(trackTag, privacy: .public)")
                        self.syncTransport()
                        return
                    }
                    if let onReplacementFailure, !swapGate.isCommitted, playbackError == nil {
                        onReplacementFailure(actionableMessage ?? "请稍后重试。")
                    } else {
                        self.errorMessage = actionableMessage ?? Self.unifiedPlaybackErrorMessage
                    }
                    self.updateNowPlaying(); self.saveQueue()
                    return
                }
            }
        }
    }

    func ensureAudioEngine() -> LocalPlaybackEngine {
        if let audio { return audio }
        let engine = makeAudioEngine()
        audio = engine
        syncSongTransitionToAudio()
        engine.onStateChange = { [weak self] in self?.syncTransport() }
        engine.onTimeChange = { [weak self] in self?.syncTransport(publishNowPlaying: false) }
        engine.onAdvancedResource = { [weak self] advancedResource, handoff, outgoingElapsed in
            self?.handleEngineAdvanced(resource: advancedResource, handoff: handoff, outgoingElapsed: outgoingElapsed)
        }
        engine.onFinished = { [weak self] in
            guard let self else { return }
            self.finishReportingSession(reason: .playend)
            if self.repeatMode == .one {
                self.playbackGeneration &+= 1
                self.isPlaying = true
                self.startCurrent()
            } else if self.occurrences.indices.contains(self.currentIndex + 1) {
                self.isPlaying = true
                self.select(self.currentIndex + 1)
                if let continuation = self.continuation { self.replenish(continuation, false, false) }
            } else if let continuation = self.tailContinuation {
                self.isPlaying = true
                self.replenish(continuation, true, true)
            } else if let index = self.nextPlaybackIndex {
                self.isPlaying = true
                self.select(index)
            } else {
                self.syncTransport()
            }
        }
        return engine
    }

    func handleEngineAdvanced(resource advancedResource: PlaybackResource?, handoff: AutoMixHandoff?, outgoingElapsed: Double? = nil) {
        let intendedNextIndex = nextPlaybackIndex.flatMap { occurrences.indices.contains($0) ? $0 : nil }
        let intendedNextEntry = intendedNextIndex.map { occurrences[$0].id }
        let promotedEntry: UUID?
        if let resourceEntry = advancedResource?.entryID {
            let matchesPrepared = preparedEntry == resourceEntry
            let matchesIntended = intendedNextEntry == resourceEntry
            guard matchesPrepared || matchesIntended else {
                finishReportingSession(reason: .playend, finalElapsed: outgoingElapsed)
                preparedEntry = nil
                requestedNext = nil
                if let intendedNextIndex {
                    isPlaying = true
                    select(intendedNextIndex)
                } else {
                    configuringAudio = true
                    audio?.stop()
                    configuringAudio = false
                    loadedEntry = nil
                    isPlaying = false
                    actualQuality = nil
                    loadedResourceFileExtension = nil
                    updateNowPlaying()
                    saveQueue()
                }
                return
            }
            promotedEntry = resourceEntry
        } else {
            promotedEntry = preparedEntry
        }
        guard let entry = promotedEntry,
              let index = occurrences.firstIndex(where: { $0.id == entry }) else { return }
        if resolvingResource {
            resourceRevision = UUID()
            resourceTask?.cancel()
            resourceTask = nil
            resolvingResource = false
        }
        finishReportingSession(reason: .playend, finalElapsed: outgoingElapsed)
        let outgoing = current
        let metadata = preparedResourceMetadata
        preparedEntry = nil
        requestedNext = nil
        currentIndex = index
        currentEntryWasUserQueued = userQueuedIDs.remove(entry) != nil
        playbackGeneration &+= 1
        lastAutoMixHandoff = handoff.map { (outgoing, $0, playbackGeneration) }
        history.carryRecording(for: entry, to: playbackGeneration)
        // The overlap was counted on the outgoing timeline. Skip the incoming intro offset.
        noteReportingTrackLoad(position: audio?.elapsed ?? 0)
        loadedEntry = entry
        let promotedURL = advancedResource?.url ?? metadata?.url
        loadedResourceURL = promotedURL
        loadedResourceFileExtension = advancedResource?.fileExtension
        loadedAudioFileURL = promotedURL?.isFileURL == true ? promotedURL : nil
        actualQuality = advancedResource?.quality ?? metadata?.quality
        isPlayingDownloadedResource = advancedResource?.isDownloaded ?? metadata?.isDownloaded ?? false
        let promotedIsSingAlong = advancedResource?.isSingAlong ?? metadata?.isSingAlong ?? false
        if promotedIsSingAlong {
            markSingAlongAvailability(trackID: current.id, available: true)
        } else if isSingAlongEnabled {
            setSingAlongEnabledState(false)
            setLoadingSingAlong(false)
            singAlongPresenter?.syncSingAlongState(isEnabled: false, vocalLevel: singAlongVocalLevel)
            singAlongPresenter?.notifySingAlongAvailabilityChanged()
        }
        cancelPlaybackRetry()
        errorMessage = nil
        syncTransport()
        if resourceResolver?.usesSynchronousLocalResolution == true { prepareNext() }
        saveQueue()
        probeCurrentTrackSingAlongAvailabilityIfNeeded()
        updateAutoplayForCurrentTrack()
        if let continuation { replenish(continuation, false, false) }
    }

    var nextPlaybackIndex: Int? {
        guard hasCurrent else { return nil }
        if repeatMode == .one { return currentIndex }
        if occurrences.indices.contains(currentIndex + 1) { return currentIndex + 1 }
        if queueContinues { return nil }
        return repeatMode == .all && !occurrences.isEmpty ? 0 : nil
    }

    func clearNextPreparation() {
        nextResourceTask?.cancel()
        nextResourceTask = nil
        requestedNext = nil
        if preparedEntry != nil {
            preparedEntry = nil
            audio?.prepareNext(url: nil)
        }
    }

    static func isConsecutiveAlbumPair(_ current: LibrarySongItem, _ next: LibrarySongItem) -> Bool {
        guard current.id != next.id else { return false }
        guard current.trackNumber > 0, next.trackNumber == current.trackNumber + 1 else { return false }
        guard current.discNumber == next.discNumber else { return false }
        let currentAlbum = current.album.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextAlbum = next.album.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !currentAlbum.isEmpty, !nextAlbum.isEmpty,
              !LibraryMetadataPlaceholder.isMissing(currentAlbum),
              !LibraryMetadataPlaceholder.isMissing(nextAlbum) else { return false }
        if let a = current.onlineAlbumID, let b = next.onlineAlbumID {
            return a > 0 && a == b
        }
        if current.onlineAlbumID != nil || next.onlineAlbumID != nil {
            return false
        }
        return !current.albumID.isEmpty && current.albumID == next.albumID
    }

    func prepareNext() {
        guard !applyingState, !configuringAudio, let audio, let resolver = resourceResolver else { return }
        let next = nextPlaybackIndex.flatMap { occurrences.indices.contains($0) ? $0 : nil }
        if resolver.usesSynchronousLocalResolution {
            let nextEntry = next.map { occurrences[$0].id }
            preparedEntry = nextEntry
            let nextSong = next.map { occurrences[$0].song }
            let nextURL = nextSong.flatMap { resolver.synchronousLocalURL(for: $0.id) }
            let consecutive = nextSong.map { hasCurrent && Self.isConsecutiveAlbumPair(current, $0) } ?? false
            let disablesAutoMix = repeatMode == .one || (hasCurrent && nextEntry == currentEntryID)
            preparedResourceMetadata = nextURL.map { ($0, nil, false, false) }
            audio.prepareNext(url: nextURL, songID: nextSong?.id, entryID: nextEntry,
                              prefersGaplessTransition: consecutive,
                              disablesAutoMix: disablesAutoMix)
            return
        }
        guard !resolvingResource else { return }
        guard hasCurrent, loadedEntry == currentEntryID, let next,
              !unavailableIDs.contains(occurrences[next].song.id), !Self.blocksPlayback(occurrences[next].song) else {
            clearNextPreparation()
            return
        }
        let song = occurrences[next].song
        let consecutiveAlbumPair = Self.isConsecutiveAlbumPair(current, song)
        let disablesAutoMix = repeatMode == .one || occurrences[next].id == currentEntryID
        let wantsSingAlong = isSingAlongEnabled && resolver.supportsSingAlong
        let targetVocalLevel = Float(singAlongVocalLevel)
        let needsNetwork = (song.isOnline && offlineSongProvider?.offlineSong(for: song.id) == nil) || (wantsSingAlong && !LibraryNetworkAccess.isOffline)
        if needsNetwork {
            let songOwned = !song.isOnline || (hasResolvedOnlineIdentity && song.onlineOwnerID == resolvedOnlineOwnerID)
            guard songOwned,
                  !LibraryNetworkAccess.isOffline,
                  audio.error == nil, !(audio.isPlaying && audio.isLoading && !audio.isCrossfading) else {
                clearNextPreparation()
                return
            }
        }
        let target = PreloadTarget(entry: occurrences[next].id, songID: song.id, needsNetwork: needsNetwork)
        guard requestedNext != target else { return }
        clearNextPreparation()
        guard !needsNetwork || (audio.isPlaybackConfirmed && audio.canPreloadNetwork) else { return }
        requestedNext = target
        nextResourceTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            var resolved: PlaybackResource?
            if wantsSingAlong, resolver.supportsSingAlong {
                do {
                    let accompaniment = try await Self.inheritedAccompaniment {
                        try await resolver.resolveSingAlongResource(for: target.songID, initialVocalLevel: targetVocalLevel)
                    }
                    guard !Task.isCancelled else { return }
                    if let singAlongRes = accompaniment, singAlongRes.isValid {
                        resolved = singAlongRes
                        self?.markSingAlongAvailability(trackID: target.songID, available: true)
                    } else {
                        // 下一首无伴奏：此时当前歌曲仍在播放，严禁提前关闭当前 UI。
                        self?.markSingAlongAvailability(trackID: target.songID, available: false)
                    }
                } catch {
                    // 伴奏预加载失败时回退常规原曲，不提前中断当前跟唱。
                }
            }
            guard !Task.isCancelled else { return }
            if resolved == nil {
                resolved = try? await resolver.resolveResource(for: target.songID)
            }
            guard !Task.isCancelled, let self, self.requestedNext == target else { return }
            self.nextResourceTask = nil
            guard var resource = resolved, resource.isValid else { return }
            resource.songID = target.songID
            resource.entryID = target.entry
            resource.prefersGaplessTransition = consecutiveAlbumPair
            resource.disablesAutoMix = disablesAutoMix || resource.isSingAlong
            self.preparedEntry = target.entry
            self.preparedResourceMetadata = (resource.url, resource.quality, resource.isDownloaded, resource.isSingAlong)
            audio.prepareNext(resource: resource)
        }
    }

    func syncTransport(publishNowPlaying: Bool = true) {
        guard !configuringAudio, let audio else { return }
        if resolvingResource, !hasCurrent || loadedEntry != occurrences[currentIndex].id { return }
        if let error = audio.error {
            handleEnginePlaybackError(error, audio: audio)
            return
        }
        let stopped = isPlaying && !audio.isPlaying && !audio.isActivating
        if abs(storedElapsed - audio.elapsed) > 0.0001 {
            updatingTime = true
            elapsed = audio.elapsed
            updatingTime = false
        }
        if !audio.isActivating, isPlaying != audio.isPlaying { isPlaying = audio.isPlaying }
        let activelyAdvancing = audio.isPlaybackConfirmed && audio.isPlaying && !audio.isLoading && !resolvingResource
        if audio.isPlaybackConfirmed, !audio.isLoading, !resolvingResource, hasCurrent,
           let loadedEntry, loadedEntry == currentEntryID {
            if playbackRetryCount > 0 {
                let now = ProcessInfo.processInfo.systemUptime
                if playbackRetryConfirmedAt == nil {
                    if playbackRetryStabilityDuration <= 0 {
                        playbackRetryCount = 0
                    } else {
                        playbackRetryConfirmedAt = now
                        playbackRetryConfirmedElapsed = audio.elapsed
                    }
                } else {
                    resetPlaybackRetryIfStabilized(at: audio.elapsed, now: now)
                }
            }
            history.record(historySong(), generation: playbackGeneration,
                           entry: loadedEntry, owner: resolvedOnlineOwnerID)
            beginOrUpdateReportingSession(
                entry: loadedEntry,
                currentElapsed: audio.elapsed,
                isActivelyPlaying: activelyAdvancing
            )
            if recommendedEntries.contains(loadedEntry) {
                recommendedEntries.remove(loadedEntry)
                saveQueue()
            }
        } else {
            playbackRetryConfirmedAt = nil
            playbackRetryConfirmedElapsed = nil
            sampleActiveReportingSession(currentElapsed: audio.elapsed, isActivelyPlaying: activelyAdvancing)
        }
        if audio.isPlaybackConfirmed, let collection = pendingCollection {
            pendingCollection = nil
            if collection.ownerID == nil || collection.ownerID == resolvedOnlineOwnerID {
                reportingObserver?.playbackDidStartCollection(collection)
            }
        }
        if resourceResolver?.usesSynchronousLocalResolution == false { prepareNext() }
        if Date().timeIntervalSince(lastSavedPlaybackTime) >= 5 || stopped { saveQueue() }
        let target = nowPlayingTarget
        let rate = target?.timeline.rate ?? timelineAnchor.rate
        let rateChanged = lastPublishedPlaybackRate.map { last in
            (rate == 0) != (last == 0) || abs(rate - last) > 0.08
        } ?? true
        let entryChanged = target?.entryID != lastPublishedEntryID
        if publishNowPlaying || rateChanged || entryChanged { updateNowPlaying() }
    }

    private func handleEnginePlaybackError(_ error: String, audio: LocalPlaybackEngine) {
        pauseReportingSegment()
        let rawResumePosition = max(0, audio.elapsed)
        resetPlaybackRetryIfStabilized(at: rawResumePosition)
        playbackRetryConfirmedAt = nil
        playbackRetryConfirmedElapsed = nil
        let resumePosition: Double = (audio.duration > 2 && rawResumePosition >= audio.duration - 1.5)
            ? max(0, audio.duration - 2.0)
            : rawResumePosition
        if abs(storedElapsed - resumePosition) > 0.0001 {
            updatingTime = true
            elapsed = resumePosition
            updatingTime = false
        }
        let shouldResume = isPlaying
        let actionable = Self.actionableEngineErrorMessage(for: error)
        if actionable == nil, hasCurrent, playbackRetryCount < playbackRetryDelays.count {
            let delay = playbackRetryDelays[playbackRetryCount]
            playbackRetryCount += 1
            let entry = occurrences[currentIndex].id
            let generation = playbackGeneration
            AppLogger.playback.notice("player.engine.retry attempt=\(self.playbackRetryCount)")
            configuringAudio = true
            audio.stop()
            loadedEntry = nil
            configuringAudio = false
            isPlaying = shouldResume
            errorMessage = nil
            retryingPlayback = true
            playbackRetryTask?.cancel()
            playbackRetryTask = Task { [weak self] in
                do { try await Task.sleep(for: delay) } catch { return }
                guard !Task.isCancelled, let self,
                      self.hasCurrent,
                      self.occurrences[self.currentIndex].id == entry,
                      self.playbackGeneration == generation else { return }
                self.playbackRetryTask = nil
                self.retryingPlayback = false
                self.startCurrent(at: self.storedElapsed, resetRetries: false)
            }
            updateNowPlaying()
            return
        }
        cancelPlaybackRetry(resetCount: false)
        isPlaying = false
        errorMessage = actionable ?? Self.unifiedPlaybackErrorMessage
        saveQueue()
        updateNowPlaying()
    }

    func historySong() -> LibrarySongItem {
        current
    }

    func seek(to position: Double, source: LocalPlaybackEngine.SeekSource) {
        guard position.isFinite else { return }
        if let destination = activeAutoMixDestination {
            let limit = destination.timing.incomingTimeline.duration
            let target = limit > 0 ? min(limit, max(0, position)) : max(0, position)
            select(destination.index, at: target)
            if bufferingPublishTask != nil { updateNowPlaying(allowBufferingGrace: false) }
            return
        }
        lastAutoMixHandoff = nil
        let raw = max(0, position)
        let target: Double
        if let audioDur = audio?.duration, audioDur > 0 {
            target = min(audioDur, raw)
        } else {
            target = raw
        }
        AppLogger.playback.notice("action.playback.seek target=\(Int(target))")
        recordReportingSeek(to: target)
        storedElapsed = target
        audio?.seek(to: target, source: source)
        saveQueue(); updateNowPlaying()
    }

    func startCurrent(at position: Double = 0, singAlongFallbackToOriginalOnFailure: Bool = false) {
        startCurrent(
            at: position,
            resetRetries: true,
            singAlongFallbackToOriginalOnFailure: singAlongFallbackToOriginalOnFailure
        )
    }

    func startCurrent(at position: Double, resetRetries: Bool, singAlongFallbackToOriginalOnFailure: Bool = false) {
        cancelPlaybackRetry(resetCount: resetRetries)
        guard let resolver = resourceResolver else { return }
        if !resolver.usesSynchronousLocalResolution {
            resolveCurrent(
                at: position,
                resetRetries: resetRetries,
                singAlongFallbackToOriginalOnFailure: singAlongFallbackToOriginalOnFailure
            )
            return
        }
        let autoplay = isPlaying
        configuringAudio = true
        defer { configuringAudio = false; syncTransport(); saveQueue() }
        guard hasCurrent, let url = resolver.synchronousLocalURL(for: current.id) else {
            audio?.stop(); loadedEntry = nil; isPlaying = false; loadedResourceFileExtension = nil
            errorMessage = "文件已移除或不可用"; updateNowPlaying(); return
        }
        errorMessage = nil
        let currentEntry = occurrences[currentIndex].id
        loadedEntry = currentEntry
        loadedResourceURL = url
        loadedResourceFileExtension = nil
        loadedAudioFileURL = url.isFileURL ? url : nil
        isPlayingDownloadedResource = false
        noteReportingTrackLoad(position: max(0, position))
        let next = nextPlaybackIndex.flatMap { occurrences.indices.contains($0) ? $0 : nil }
        let nextEntry = next.map { occurrences[$0].id }
        let nextSong = next.map { occurrences[$0].song }
        preparedEntry = nextEntry
        let nextURL = nextSong.flatMap { resolver.synchronousLocalURL(for: $0.id) }
        let consecutiveAlbumPair = nextSong.map { Self.isConsecutiveAlbumPair(current, $0) } ?? false
        let disablesAutoMix = repeatMode == .one || nextEntry == currentEntryID
        preparedResourceMetadata = nextURL.map { ($0, nil, false, false) }
        ensureAudioEngine().load(
            url: url,
            nextURL: nextURL,
            songID: current.id,
            nextSongID: nextSong?.id,
            entryID: currentEntry,
            nextEntryID: nextEntry,
            nextPrefersGaplessTransition: consecutiveAlbumPair,
            nextDisablesAutoMix: disablesAutoMix,
            position: position,
            autoplay: autoplay
        )
    }
}
