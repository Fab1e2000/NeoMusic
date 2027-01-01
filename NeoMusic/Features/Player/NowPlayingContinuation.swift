import Foundation

enum AutoplayMode: String, CaseIterable, Codable, Sendable {
    case similarSongs, heart, personalFM, similarArtists

    var title: String {
        switch self {
        case .similarSongs: "相似歌曲"
        case .heart: "心动模式"
        case .personalFM: "私人漫游"
        case .similarArtists: "相似歌手"
        }
    }

    var explanation: String {
        switch self {
        case .similarSongs: "根据队尾和最近播放的歌曲，继续播放类似音乐。"
        case .heart: "结合你喜欢的音乐和当前歌曲进行推荐。"
        case .personalFM: "根据你的听歌喜好，探索更多音乐。"
        case .similarArtists: "继续播放风格相近的艺人的歌曲。"
        }
    }

    var queueSubtitle: String {
        switch self {
        case .similarSongs: "将继续播放类似音乐"
        case .heart: "将根据你喜欢的音乐推荐歌曲"
        case .personalFM: "将继续播放为你推荐的音乐"
        case .similarArtists: "将继续播放相似艺人的音乐"
        }
    }
}

struct AutoplayRequest {
    let mode: AutoplayMode
    let current: LibrarySongItem
    let seeds: [LibrarySongItem]
    let replacing: Bool
}

@MainActor
protocol PlaybackContinuationProviding {
    var canRequestHeartRecommendations: Bool { get }
    var isRecommendationsOffline: Bool { get }
    var supportsRecommendations: Bool { get }
    func recommendationOwner(for song: LibrarySongItem) -> String?
    func fetchRecommendations(for request: AutoplayRequest) async throws -> [LibrarySongItem]
    func didQueueRecommendations()
    func recommendationsUnavailable()
    func replenishQueue(continuation: PlaybackQueueContinuation, shouldAdvance: Bool, playbackEnded: Bool)
}

extension NowPlayingModel {
    // The button reflects intent through transient failures. Queue tokens still describe real work only.
    var autoplaySelected: Bool {
        isAutomaticContinuationEnabled || (autoplayPreferred && repeatMode == .off && canAutomaticallyContinue)
    }

    func toggleAutomaticContinuation() {
        if autoplaySelected {
            autoplayPreferred = false
            stopAutomaticContinuation()
            return
        }
        guard canAutomaticallyContinue, continuationProvider?.supportsRecommendations == true else { return }
        autoplayPreferred = true
        if repeatMode != .off { repeatMode = .off }
        resumePreferredAutoplay()
    }

    func resumePreferredAutoplay() {
        guard autoplayPreferred, !applyingState, repeatMode == .off, continuation == nil,
              pendingRecommendation == nil, canAutomaticallyContinue,
              let provider = continuationProvider, provider.supportsRecommendations,
              let owner = provider.recommendationOwner(for: current),
              !hasResolvedOnlineIdentity || resolvedOnlineOwnerID == owner else { return }
        pendingRecommendation = PlaybackQueueContinuation(ownerID: owner, kind: .recommendations, autoplayMode: autoplayMode)
        requestRecommendations()
    }

    func updateAutoplayForCurrentTrack() {
        if let token = pendingRecommendation ?? continuation, token.kind == .recommendations,
           !hasCurrent || continuationProvider?.recommendationOwner(for: current) != token.ownerID {
            stopAutomaticContinuation()
        }
        resumePreferredAutoplay()
    }

    func autoplayAvailabilityChanged() {
        if isRecommendationsOffline {
            // A roaming or Home station owns its queue independently of the global switch.
            if (pendingRecommendation ?? continuation)?.autoplayMode != nil { stopAutomaticContinuation() }
        } else {
            resumePreferredAutoplay()
        }
    }

    func refreshAutoplayMode() {
        guard let token = pendingRecommendation ?? continuation else { resumePreferredAutoplay(); return }
        guard token.autoplayMode != nil else { return }
        recommendationTask?.cancel()
        recommendationTask = nil
        if pendingRecommendation != nil {
            pendingRecommendation = nil
            resumePreferredAutoplay()
            if recommendationTask == nil { finishUnavailableRecommendation() }
        } else if token.autoplayMode != autoplayMode {
            requestRecommendations(replacingWith: autoplayMode)
        } else if advanceAfterRecommendations != nil {
            requestRecommendations()
        }
    }

    var autoplayReplacementIndex: Int {
        // An incoming AutoMix track is already audible even before currentIndex advances.
        guard let destination = activeAutoMixDestination else { return autoplayStartIndex }
        return max(autoplayStartIndex, destination.index + 1)
    }

    private func autoplaySeeds(owner: String, useQueueTail: Bool) -> [LibrarySongItem] {
        // Ignore the old recommendation suffix when replacing it. Subsequent batches follow playback.
        let end = useQueueTail ? autoplayReplacementIndex : currentIndex + 1
        var seen = Set<String>()
        var seeds: [LibrarySongItem] = []
        for entry in occurrences.prefix(end).reversed() {
            let song = entry.song
            guard song.unavailabilityReason == nil, continuationProvider?.recommendationOwner(for: song) == owner,
                  seen.insert(song.id).inserted else { continue }
            seeds.append(song)
            if seeds.count == 3 { break }
        }
        return seeds
    }

    func stopAutomaticContinuation() {
        guard isAutomaticContinuationEnabled else { return }
        let ended = endedWaitingForRecommendations && advanceAfterRecommendations == (hasCurrent ? occurrences[currentIndex].id : nil)
        if pendingRecommendation == nil { continuation = nil }
        pendingRecommendation = nil
        hasRecommendationBatch = false
        recommendationTask?.cancel()
        recommendationTask = nil
        advanceAfterRecommendations = nil
        endedWaitingForRecommendations = false
        let playingEntry = hasCurrent ? occurrences[currentIndex].id : nil
        if let playingEntry { recommendedEntries.remove(playingEntry) }
        let remove = recommendedEntries
        recommendedEntries.removeAll()
        if !remove.isEmpty {
            occurrences.removeAll { remove.contains($0.id) }
            originalOrder.removeAll { remove.contains($0) }
            if let playingEntry, let index = occurrences.firstIndex(where: { $0.id == playingEntry }) { currentIndex = index }
        }
        prepareNext()
        if ended { isPlaying = false }
        saveQueue()
    }

    func replenish(_ token: PlaybackQueueContinuation, _ advance: Bool, _ ended: Bool) {
        guard token.kind == .recommendations else {
            continuationProvider?.replenishQueue(continuation: token, shouldAdvance: advance, playbackEnded: ended)
            return
        }
        guard hasCurrent, continuationProvider?.recommendationOwner(for: current) == token.ownerID else { stopAutomaticContinuation(); return }
        guard occurrences.count - currentIndex - 1 <= 1 else { return }
        if advance && next == nil {
            advanceAfterRecommendations = occurrences[currentIndex].id
            endedWaitingForRecommendations = endedWaitingForRecommendations || ended
        }
        let retrySwitch = token.autoplayMode != nil && token.autoplayMode != autoplayMode
        requestRecommendations(replacingWith: retrySwitch ? autoplayMode : nil)
    }

    private func finishUnavailableRecommendation() {
        recommendationTask = nil
        if pendingRecommendation != nil { stopAutomaticContinuation(); return }
        let ended = endedWaitingForRecommendations && advanceAfterRecommendations == currentEntryID
        advanceAfterRecommendations = nil
        endedWaitingForRecommendations = false
        if ended {
            isPlaying = false
            saveQueue()
        }
    }

    private func autoplayRequest(for token: PlaybackQueueContinuation, replacement: AutoplayMode?) -> AutoplayRequest {
        let mode = replacement ?? token.autoplayMode ?? .heart
        let seeds = mode == .similarSongs || mode == .similarArtists
            ? autoplaySeeds(owner: token.ownerID, useQueueTail: pendingRecommendation != nil || replacement != nil) : []
        return AutoplayRequest(mode: mode, current: current, seeds: seeds, replacing: replacement != nil)
    }

    private func requestRecommendations(replacingWith replacement: AutoplayMode? = nil) {
        guard hasCurrent, let token = pendingRecommendation ?? continuation, recommendationTask == nil,
              let provider = continuationProvider, provider.supportsRecommendations else { return }
        let request = autoplayRequest(for: token, replacement: replacement)
        recommendationTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            guard self?.isRecommendationsOffline == false else {
                self?.finishUnavailableRecommendation()
                if replacement != nil { self?.continuationProvider?.recommendationsUnavailable() }
                return
            }
            let batch: [LibrarySongItem]?
            let wasCancelled: Bool
            do {
                do {
                    batch = try await provider.fetchRecommendations(for: request)
                } catch let error as URLError where error.code != .cancelled && token.autoplayMode != nil {
                    // One delayed retry per request. Queue replacement, repeat and manual off cancel this task.
                    try await Task.sleep(for: .seconds(3))
                    guard let self, self.hasCurrent, !self.isRecommendationsOffline,
                          (self.pendingRecommendation ?? self.continuation) == token,
                          self.continuationProvider?.recommendationOwner(for: self.current) == token.ownerID else { throw CancellationError() }
                    batch = try await provider.fetchRecommendations(for: self.autoplayRequest(for: token, replacement: replacement))
                }
                wasCancelled = false
            } catch {
                batch = nil
                wasCancelled = error is CancellationError
            }
            guard let self, !Task.isCancelled, (pendingRecommendation ?? continuation) == token else { return }
            recommendationTask = nil
            guard self.hasCurrent, continuationProvider?.recommendationOwner(for: current) == token.ownerID else { stopAutomaticContinuation(); return }
            // Re-evaluate the boundary after awaiting the network. Playback or manual inserts may have moved it.
            let keepCount = replacement == nil ? occurrences.count : autoplayReplacementIndex
            var known = Set(occurrences.prefix(keepCount).map(\.song.id))
            let additions = (batch ?? []).filter { $0.unavailabilityReason == nil && known.insert($0.id).inserted }
            if additions.isEmpty, replacement != nil || (batch == nil && hasRecommendationBatch) {
                let shouldNotify = (replacement != nil || advanceAfterRecommendations != nil) && !wasCancelled
                finishUnavailableRecommendation()
                if shouldNotify { continuationProvider?.recommendationsUnavailable() }
                return
            }
            guard !additions.isEmpty else {
                let shouldNotify = (pendingRecommendation != nil || advanceAfterRecommendations != nil) && !wasCancelled
                stopAutomaticContinuation()
                if shouldNotify { continuationProvider?.recommendationsUnavailable() }
                return
            }
            if let replacement {
                continuation = PlaybackQueueContinuation(ownerID: token.ownerID, kind: .recommendations,
                                                         autoplayMode: replacement)
            } else if pendingRecommendation != nil {
                continuation = token
                pendingRecommendation = nil
            }
            hasRecommendationBatch = true
            let currentID = self.hasCurrent ? self.occurrences[self.currentIndex].id : nil
            let advance = currentID != nil && advanceAfterRecommendations == currentID
            let resume = advance && endedWaitingForRecommendations
            advanceAfterRecommendations = nil
            endedWaitingForRecommendations = false
            if repeatMode != .off { repeatMode = .off }
            appendToEnd(additions, userQueued: false, recommendationsFrom: keepCount)
            continuationProvider?.didQueueRecommendations()

            if resume { isPlaying = true }
            if advance { select(currentIndex + 1) }
        }
    }
}
