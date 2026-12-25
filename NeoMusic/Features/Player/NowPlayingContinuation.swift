import Foundation

extension NowPlayingModel {
    func toggleAutomaticContinuation() {
        if isAutomaticContinuationEnabled { stopAutomaticContinuation(); return }
        guard !recommendationsOffline(), !isRoamingContinuation, hasCurrent, let owner = recommendationOwner?(current), fetchRecommendations != nil else { return }
        pendingRecommendation = PlaybackQueueContinuation(ownerID: owner, kind: .recommendations)
        requestRecommendations()
    }

    func consumeMatchingOriginal(for songID: String) {
        guard let index = suspended.firstIndex(where: { $0.song.id == songID }) else { return }
        let consumed = suspended.remove(at: index)
        originalOrder.removeAll { $0 == consumed.id }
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
        if !suspended.isEmpty {
            occurrences.append(contentsOf: suspended)
            suspended.removeAll()
        }
        prepareNext()
        if ended { isPlaying = false }
        saveQueue()
    }

    func replenish(_ token: PlaybackQueueContinuation, _ advance: Bool, _ ended: Bool) {
        guard token.kind == .recommendations else { replenishQueue?(token, advance, ended); return }
        guard hasCurrent, recommendationOwner?(current) == token.ownerID else { stopAutomaticContinuation(); return }
        guard occurrences.count - currentIndex - 1 <= 1 else { return }
        if advance && next == nil {
            advanceAfterRecommendations = occurrences[currentIndex].id
            endedWaitingForRecommendations = endedWaitingForRecommendations || ended
        }
        requestRecommendations()
    }

    private func finishOfflineRecommendation() {
        recommendationTask = nil
        let hadPending = pendingRecommendation != nil
        if hadPending { stopAutomaticContinuation() }
        let wasPlaying = isPlaying
        if endedWaitingForRecommendations { isPlaying = false }
        advanceAfterRecommendations = nil
        endedWaitingForRecommendations = false
        if !hadPending && wasPlaying != isPlaying { saveQueue() }
    }

    private func requestRecommendations() {
        guard hasCurrent, let token = pendingRecommendation ?? continuation, recommendationTask == nil, let fetchRecommendations else { return }
        let seed = current
        recommendationTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            guard self?.recommendationsOffline() == false else {
                self?.finishOfflineRecommendation()
                return
            }
            let batch: [LibrarySongItem]?
            let wasCancelled: Bool
            do {
                batch = try await fetchRecommendations(seed)
                wasCancelled = false
            } catch {
                batch = nil
                wasCancelled = error is CancellationError
            }
            guard let self, !Task.isCancelled, (pendingRecommendation ?? continuation) == token else { return }
            recommendationTask = nil
            guard self.hasCurrent, recommendationOwner?(current) == token.ownerID else { stopAutomaticContinuation(); return }
            if batch == nil, hasRecommendationBatch {
                let shouldNotify = advanceAfterRecommendations != nil && !wasCancelled
                if endedWaitingForRecommendations { isPlaying = false }
                advanceAfterRecommendations = nil
                endedWaitingForRecommendations = false
                if shouldNotify { onRecommendationUnavailable?() }
                return
            }
            let ordinary = hasRecommendationBatch ? [] : occurrences.dropFirst(currentIndex + 1).filter {
                !userQueuedIDs.contains($0.id) && !recommendedEntries.contains($0.id)
            }
            let parked = Set(ordinary.map(\.id))
            var known = Set(occurrences.lazy.filter { !parked.contains($0.id) }.map(\.song.id))
            let additions = (batch ?? []).filter { $0.unavailabilityReason == nil && known.insert($0.id).inserted }
            guard !additions.isEmpty else {
                let shouldNotify = (pendingRecommendation != nil || advanceAfterRecommendations != nil) && !wasCancelled
                stopAutomaticContinuation()
                if shouldNotify { onRecommendationUnavailable?() }
                return
            }
            if pendingRecommendation != nil {
                continuation = token
                pendingRecommendation = nil
            }
            if !parked.isEmpty {
                suspended = ordinary
                occurrences.removeAll { parked.contains($0.id) }
            }
            hasRecommendationBatch = true
            let currentID = self.hasCurrent ? self.occurrences[self.currentIndex].id : nil
            let advance = currentID != nil && advanceAfterRecommendations == currentID
            let resume = advance && endedWaitingForRecommendations
            advanceAfterRecommendations = nil
            endedWaitingForRecommendations = false
            if repeatMode != .off { repeatMode = .off }
            appendToEnd(additions, userQueued: false, recommended: true)
            onRecommendationsQueued?()

            if resume { isPlaying = true }
            if advance { select(currentIndex + 1) }
        }
    }
}
