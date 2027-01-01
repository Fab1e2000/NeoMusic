import Foundation

extension NowPlayingModel {
    func saveQueue(immediate: Bool = false) {
        guard !applyingState, !queueRestorationFailed, let persistenceURL else { return }
        lastSavedPlaybackTime = Date()
        queuePersistenceDebounceTask?.cancel()
        queuePersistenceDebounceTask = nil
        if !immediate {
            queuePersistenceDebounceTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.queuePersistenceDebounceTask = nil
                self.commitQueueSave(to: persistenceURL)
            }
            return
        }
        commitQueueSave(to: persistenceURL)
    }

    private func commitQueueSave(to persistenceURL: URL) {
        guard !applyingState, !queueRestorationFailed else { return }
        if cachedQueueContent?.revision != queueRevision {
            var seen = Set<String>()
            let allEntries = occurrences
            let metadata = allEntries.compactMap { entry -> PlaybackSongSnapshot? in
                let song = entry.song
                guard seen.insert(song.id).inserted else { return nil }
                return !hasResolvedOnlineIdentity ? pendingRestoredSongs[song.id] ?? PlaybackSongSnapshot(song) : PlaybackSongSnapshot(song)
            }
            cachedQueueContent = (queueRevision, UUID(), allEntries.map(\.id), allEntries.map(\.song.id), metadata)
        }
        guard let content = cachedQueueContent else { return }
        let state = SavedQueue(
            ids: content.ids, index: currentIndex, elapsed: liveElapsed,
            repeatMode: repeatMode, shuffled: isShuffled, source: savedSourceTitle, sourceOwnerID: sourceOwnerID,
            sourceIsLocal: savedSourceTitle != nil && sourceOwnerID == nil ? true : nil,
            entryIDs: content.entries, originalOrder: originalOrder, userQueuedIDs: userQueuedIDs,
            suspendedCount: 0, hasRecommendationBatch: hasRecommendationBatch,
            recommendedEntries: recommendedEntries, crossfadeEnabled: false,
            songs: content.songs, continuation: continuation
        )
        let persistence = queuePersistence
        persistenceQueue.enqueue { [weak self] in
            do {
                try await persistence.save(state, contentID: content.id, to: persistenceURL)
                if self?.persistenceURL == persistenceURL { self?.queuePersistenceError = nil }
            } catch {
                AppLogger.failure(AppLogger.playback, "queue.persist.failed", error: error)
                if self?.persistenceURL == persistenceURL {
                    self?.queuePersistenceError = "播放状态保存失败：" + error.localizedDescription
                }
            }
        }
    }

    func flushQueuePersistence() async {
        flushDebouncedQueueSave()
        await persistenceQueue.flush()
    }

    private func flushDebouncedQueueSave() {
        if queuePersistenceDebounceTask != nil, let persistenceURL {
            queuePersistenceDebounceTask?.cancel()
            queuePersistenceDebounceTask = nil
            commitQueueSave(to: persistenceURL)
        }
    }

    func saveQueueForBackground() {
        guard persistenceURL != nil else { return }
        persistenceQueue.saveInBackground(named: "Save playback queue") {
            saveQueue(immediate: true)
            flushDebouncedQueueSave()
        }
    }

    @discardableResult
    func restoreQueue(songs: [LibrarySongItem], restoredState: Result<SavedQueue?, Error>? = nil) -> Bool {
        var songsByID: [String: LibrarySongItem]?
        return restoreQueue(songForID: { id in
            if songsByID == nil {
                songsByID = Dictionary(songs.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            }
            return songsByID?[id]
        }, restoredState: restoredState)
    }

    @discardableResult
    func restoreQueue(songForID: (String) -> LibrarySongItem?,
                      restoredState: Result<SavedQueue?, Error>? = nil) -> Bool {
        guard let persistenceURL else { return true }
        resourceRevision = UUID(); resourceTask?.cancel(); clearNextPreparation(); resourceTask = nil; resolvingResource = false
        do {
            let saved: SavedQueue?
            if let restoredState { saved = try restoredState.get() }
            else { saved = try PlaybackQueuePersistence.load(from: persistenceURL) }
            queueRestorationFailed = false
            guard let state = saved else {
                PerformanceDiagnostics.restoration("queue.restore.empty")
                return true
            }
            pendingRecommendation = nil
            recommendationTask?.cancel()
            recommendationTask = nil
            advanceAfterRecommendations = nil
            endedWaitingForRecommendations = false
            let snapshots = Dictionary((state.songs ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            pendingRestoredSongs = [:]
            offlineSongIDs = []
            let restoredSongs = state.ids.map { id -> LibrarySongItem in
                if let offline = offlineSongProvider?.offlineSong(for: id) {
                    offlineSongIDs.insert(id)
                    if !hasResolvedOnlineIdentity, snapshots[id]?.onlineOwnerID != nil {
                        pendingRestoredSongs[id] = snapshots[id]
                    }
                    let snapshotSong = snapshots[id]?.song
                    return mergingFavorite(into: offline.retainingArtwork(from: snapshotSong), from: snapshotSong)
                }
                let metadata = songForID(id).map { mergingFavorite(into: $0, from: snapshots[id]?.song) } ?? snapshots[id]?.song
                guard let owner = metadata?.onlineOwnerID ?? snapshots[id]?.onlineOwnerID else {
                    return metadata ?? .unavailable(id)
                }
                if !hasResolvedOnlineIdentity {
                    if let metadata { pendingRestoredSongs[id] = PlaybackSongSnapshot(metadata) }
                    return Self.unavailableOnlineSong(id)
                }
                guard owner == resolvedOnlineOwnerID else { return Self.unavailableOnlineSong(id) }
                return metadata ?? .unavailable(id)
            }
            applyingState = true
            defer { applyingState = false }
            configuringAudio = true
            audio?.stop()
            configuringAudio = false
            let restored: [QueueOccurrence]
            if let ids = state.entryIDs, ids.count == restoredSongs.count, Set(ids).count == ids.count {
                restored = zip(restoredSongs, ids).map { QueueOccurrence($0.0, id: $0.1) }
            } else {
                restored = restoredSongs.map { QueueOccurrence($0) }
            }
            let count = min(max(0, state.suspendedCount ?? 0), max(0, restored.count - 1))
            occurrences = Array(restored.dropLast(count))
            hasRecommendationBatch = state.hasRecommendationBatch ?? false
            originalOrder = state.originalOrder ?? entryIDs
            userQueuedIDs = state.userQueuedIDs ?? []
            currentEntryWasUserQueued = false
            currentIndex = min(max(0, state.index), max(0, occurrences.count - 1))
            syncSongTransitionToAudio()
            isShuffled = state.shuffled
            savedSourceTitle = state.source
            recommendedEntries = state.recommendedEntries ?? []
            // Older queues kept the original tracks at the end of the saved payload.
            if count > 0 || !recommendedEntries.isEmpty {
                let future = occurrences.dropFirst(currentIndex + 1)
                let ordinary = future.filter { !recommendedEntries.contains($0.id) }
                let autoplay = future.filter { recommendedEntries.contains($0.id) }
                occurrences = Array(occurrences.prefix(currentIndex + 1)) + ordinary + restored.suffix(count) + autoplay
            }
            sourceOwnerID = state.sourceOwnerID
            if state.source != nil, sourceOwnerID == nil, state.sourceIsLocal != true {
                sourceOwnerID = state.continuation.flatMap { $0.kind == nil ? $0.ownerID : nil } ?? restored.lazy
                    .filter { !self.userQueuedIDs.contains($0.id) && !self.recommendedEntries.contains($0.id) }
                    .compactMap { OnlineSongIdentity.snapshotOwnerID($0.song.id) }.first
            }
            sourceTitleAwaitingIdentity = !hasResolvedOnlineIdentity && sourceOwnerID != nil
            if hasResolvedOnlineIdentity { discardSourceTitle(unlessOwnedBy: resolvedOnlineOwnerID) }
            continuation = state.continuation
            var strippedContinuation = false
            // Global intent wins over a delayed queue save. Migrate only explicit ∞ queues,
            // never the independent Home heart station.
            let savedPreference = defaults.object(forKey: AppDefaultsKey.autoplayEnabled) as? Bool
            let wasAutoplay = state.continuation?.autoplayMode != nil
            if let savedPreference {
                if autoplayPreferred != savedPreference { autoplayPreferred = savedPreference }
            } else if wasAutoplay {
                autoplayPreferred = true
            }
            if wasAutoplay && !autoplayPreferred {
                stopAutomaticContinuation()
                strippedContinuation = true
            }
            if hasResolvedOnlineIdentity, continuation?.ownerID != resolvedOnlineOwnerID {
                if isAutomaticContinuationEnabled {
                    stopAutomaticContinuation()
                    strippedContinuation = true
                }
                if continuation != nil {
                    continuation = nil
                    strippedContinuation = true
                }
            }
            repeatMode = isRoamingContinuation && state.repeatMode == .all ? .off : state.repeatMode
            isPlaying = false
            elapsed = state.elapsed.isFinite ? max(0, state.elapsed) : 0
            noteReportingTrackLoad(position: elapsed)
            unavailableIDs = Set(occurrences.lazy.map(\.song).filter { $0.unavailabilityReason != nil }.map(\.id))
            errorMessage = nil
            updateNowPlaying()
            loadedEntry = nil
            preparedEntry = nil
            applyingState = false
            if strippedContinuation { saveQueue() }
            autoplayAvailabilityChanged()
            PerformanceDiagnostics.restoration("queue.restore.success count=\(occurrences.count) snapshots=\(snapshots.count) current=\(hasCurrent) resume=\(elapsed > 0)")
            return true
        } catch {
            queueRestorationFailed = true
            PerformanceDiagnostics.restoration("queue.restore.failed")
            return false
        }
    }

    func updateArtwork(_ replacements: [String: LibrarySongItem]) {
        guard !replacements.isEmpty else { return }
        if artworkQueueIndex?.revision != queueRevision {
            artworkQueueIndex = (queueRevision, Dictionary(grouping: occurrences.indices, by: { occurrences[$0].song.id }))
        }
        let targetIndex = nowPlayingTarget?.index
        let targetSongID = nowPlayingTarget?.song.id
        var changed = false
        var queueChanged = false
        var targetChanged = false
        var historyArtwork: [String: (song: LibrarySongItem, isOffline: Bool)] = [:]
        for (id, incoming) in replacements {
            let queueIndices = artworkQueueIndex?.indices[id]
            let inHistory = history.containsSongID(id)
            guard queueIndices != nil || inHistory else { continue }
            let offline = offlineSongProvider?.offlineSong(for: id)
            var replacement = incoming
            if let offline {
                let file: URL?
                if let url = offline.artworkURL { file = url }
                else if case .file(let url) = offline.artwork { file = url }
                else { file = nil }
                if let file, file.isFileURL, FileManager.default.fileExists(atPath: file.path) {
                    replacement = offline
                }
            }
            if let indices = queueIndices, let first = indices.first, occurrences.indices.contains(first) {
                if offline != nil || occurrences[first].song.onlineOwnerID == nil
                    || (hasResolvedOnlineIdentity && occurrences[first].song.onlineOwnerID == resolvedOnlineOwnerID) {
                    for index in indices where occurrences.indices.contains(index) {
                        let entryUpdated = occurrences[index].song.publishArtwork(from: replacement)
                        if index == targetIndex || id == targetSongID {
                            targetChanged = entryUpdated || targetChanged
                        } else if entryUpdated {
                            queueChanged = true
                            changed = true
                        }
                    }
                }
            }
            if inHistory {
                historyArtwork[id] = (replacement, offline != nil)
            }
        }
        if !historyArtwork.isEmpty {
            changed = history.updateArtwork(hasResolvedIdentity: hasResolvedOnlineIdentity, owner: resolvedOnlineOwnerID,
                                            lookup: { historyArtwork[$0] }) || changed
        }
        if changed || targetChanged {
            bumpArtworkRevision()
            cachedQueueContent = nil
            widgetStateObserver?.playbackStateDidChangeForWidget()
        }
        if targetChanged {
            updateNowPlaying()
        } else if queueChanged {
            refreshAdjacentArtworkPreload()
        }
    }

    func mergingFavorite(into item: LibrarySongItem, from previous: LibrarySongItem?) -> LibrarySongItem {
        guard let previous, previous.id == item.id, previous.unavailabilityReason == nil,
              item.unavailabilityReason == nil,
              previous.isFavorite != item.isFavorite || previous.favoriteAddedAt != item.favoriteAddedAt,
              favoriteService?.shouldRetainSavedFavorite(for: item) == true else { return item }
        var updated = item
        updated.isFavorite = previous.isFavorite
        updated.favoriteAddedAt = previous.favoriteAddedAt
        return updated
    }

    func reconcileAvailability(songs: some Sequence<LibrarySongItem>) {
        reconcileAvailability(candidates: { _ in songs })
    }

    func reconcileAvailability(songForID: (String) -> LibrarySongItem?) {
        reconcileAvailability(candidates: { ids in ids.compactMap(songForID) })
    }

    private func reconcileAvailability<Candidates: Sequence>(
        candidates: (Set<String>) -> Candidates
    ) where Candidates.Element == LibrarySongItem {
        guard !occurrences.isEmpty else {
            if !offlineSongIDs.isEmpty { offlineSongIDs = [] }
            if !unavailableIDs.isEmpty { unavailableIDs = [] }
            return
        }
        let queueIDs = Set(occurrences.map(\.song.id))
        var offline: [String: LibrarySongItem] = [:]
        offline.reserveCapacity(queueIDs.count)
        for id in queueIDs {
            if let resolved = offlineSongProvider?.offlineSong(for: id) {
                if let owner = resolved.onlineOwnerID, !(hasResolvedOnlineIdentity && owner == resolvedOnlineOwnerID) {
                    continue
                }
                offline[id] = resolved
            }
        }
        let nextOfflineIDs = Set(offline.keys)
        let currentBecameAvailableOffline = hasCurrent && !offlineSongIDs.contains(current.id)
            && nextOfflineIDs.contains(current.id)
        let currentLostOfflineBacking = hasCurrent && offlineSongIDs.contains(current.id)
            && !nextOfflineIDs.contains(current.id)
        if offlineSongIDs != nextOfflineIDs {
            offlineSongIDs = nextOfflineIDs
        }

        var refreshed: [String: LibrarySongItem] = [:]
        refreshed.reserveCapacity(queueIDs.count)
        for song in candidates(queueIDs) where queueIDs.contains(song.id) {
            if let owner = song.onlineOwnerID, !(hasResolvedOnlineIdentity && owner == resolvedOnlineOwnerID) {
                continue
            }
            if refreshed[song.id] == nil { refreshed[song.id] = song }
        }

        let previousCurrent = hasCurrent ? occurrences[currentIndex].song : nil
        let previousCurrentUnavailable = previousCurrent.map { unavailableIDs.contains($0.id) } ?? false
        var updated: [QueueOccurrence]?
        var ids = Set(refreshed.keys)
        ids.formUnion(offline.keys)
        var unavailable: Set<String> = []
        for index in occurrences.indices {
            let song = occurrences[index].song
            let next: LibrarySongItem
            if let downloaded = offline[song.id] {
                var merged = downloaded.retainingArtwork(from: song)
                if merged.artworkURL == nil, merged.artworkData == nil, merged.artwork == .missing,
                   song.artwork.loadID != nil {
                    merged.artwork = song.artwork
                }
                next = mergingFavorite(into: merged, from: song)
            } else if let owner = song.onlineOwnerID, !hasResolvedOnlineIdentity || owner != resolvedOnlineOwnerID {
                next = Self.unavailableOnlineSong(song.id)
            } else {
                next = refreshed[song.id].map { mergingFavorite(into: $0.retainingArtwork(from: song), from: song) } ?? song
            }
            if next != song {
                if updated == nil { updated = occurrences }
                updated?[index].song = next
            }
            if next.onlineOwnerID != nil && hasResolvedOnlineIdentity && next.onlineOwnerID == resolvedOnlineOwnerID && !Self.blocksPlayback(next) {
                ids.insert(next.id)
            } else if !ids.contains(next.id) || Self.blocksPlayback(next) {
                unavailable.insert(next.id)
            }
        }
        let queueChanged = updated != nil
        if let updated { occurrences = updated }
        if hasCurrent, unavailableIDs.contains(current.id), !unavailable.contains(current.id) { errorMessage = nil }
        if unavailable != unavailableIDs { unavailableIDs = unavailable }
        var playbackInterrupted = false
        if hasCurrent && unavailableIDs.contains(current.id) {
            let interruptedPlayback = isPlaying || resolvingResource || retryingPlayback
            playbackInterrupted = interruptedPlayback
            cancelPlaybackRetry()
            resourceRevision = UUID(); resourceTask?.cancel(); clearNextPreparation()
            resourceTask = nil; resolvingResource = false
            audio?.stop(); loadedEntry = nil; isPlaying = false; actualQuality = nil
            if interruptedPlayback {
                errorMessage = current.unavailabilityReason ?? (current.isOnline ? "在线歌曲当前不可用，请重试" : "当前文件已移除")
            }
        }
        if currentBecameAvailableOffline, loadedEntry == currentEntryID, audio?.isStreamingNetwork == true {
            resolveCurrent(at: elapsed, replacing: true, requiringDownloadedFile: true)
        } else if currentLostOfflineBacking, loadedEntry == currentEntryID, isPlayingDownloadedResource,
                  !unavailableIDs.contains(current.id) {
            isPlayingDownloadedResource = false
            if current.isOnline, hasResolvedOnlineIdentity, current.onlineOwnerID == resolvedOnlineOwnerID,
               !LibraryNetworkAccess.isOffline {
                resolveCurrent(at: elapsed, replacing: true)
            } else {
                let interrupted = isPlaying || resolvingResource || retryingPlayback
                playbackInterrupted = interrupted || playbackInterrupted
                cancelPlaybackRetry()
                resourceRevision = UUID(); resourceTask?.cancel(); clearNextPreparation()
                resourceTask = nil; resolvingResource = false
                audio?.stop(); loadedEntry = nil; isPlaying = false; actualQuality = nil
                if interrupted {
                    errorMessage = current.isOnline ? "已移除本地下载文件，请联网播放" : "当前文件已移除"
                }
            }
        }
        let nextCurrent = hasCurrent ? occurrences[currentIndex].song : nil
        let nextCurrentUnavailable = nextCurrent.map { unavailableIDs.contains($0.id) } ?? false
        let currentChanged = playbackInterrupted
            || (queueChanged && (
                previousCurrent?.id != nextCurrent?.id
                || previousCurrent?.title != nextCurrent?.title
                || previousCurrent?.artist != nextCurrent?.artist
                || previousCurrent?.album != nextCurrent?.album
                || previousCurrent?.artworkURL != nextCurrent?.artworkURL
                || previousCurrent?.artworkData != nextCurrent?.artworkData
                || previousCurrent?.duration != nextCurrent?.duration
            ))
            || previousCurrentUnavailable != nextCurrentUnavailable
        if currentChanged { updateNowPlaying() } else { refreshRemoteFavoriteState() }
        if resourceResolver?.usesSynchronousLocalResolution == false { prepareNext() }
    }

    func shutdownPlayback() {
        finishReportingSession(reason: .interrupt)
        cancelPlaybackRetry()
        pendingRecommendation = nil
        recommendationTask?.cancel(); recommendationTask = nil
        pendingCollection = nil
        activeCollection = nil
        pendingPlay = nil
        queuePersistenceDebounceTask?.cancel(); queuePersistenceDebounceTask = nil
        bufferingPublishTask?.cancel(); bufferingPublishTask = nil
        lastPublishedPlaybackRate = nil; lastPublishedEntryID = nil
        resourceRevision = UUID(); resourceTask?.cancel(); clearNextPreparation(); resourceTask = nil; resolvingResource = false
        audio?.onStateChange = nil
        audio?.onTimeChange = nil
        audio?.onAdvanced = nil
        audio?.onAdvancedResource = nil
        audio?.onFinished = nil
        audio?.shutdown(); audio = nil; mediaSession?.shutdown(); mediaSession = nil
        loadedEntry = nil; preparedEntry = nil; isPlaying = false
    }
}
