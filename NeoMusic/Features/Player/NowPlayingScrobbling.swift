import Foundation

@MainActor
protocol PlaybackReportingObserving {
    func playbackDidStartCollection(_ collection: PlaybackCollectionReference)
    func playbackDidConfirm(song: LibrarySongItem, collection: PlaybackCollectionReference?, downloaded: Bool, quality: String?)
    func playbackDidFinish(_ event: NowPlayingModel.PlaybackReportingEvent)
    func playbackReportingDraftDidChange(_ event: NowPlayingModel.PlaybackReportingEvent?)
}

extension NowPlayingModel {
    private static let maxPlaybackRateAllowance: Double = 1.25
    private static let continuousJitterAllowance: Double = 0.6

    func noteReportingTrackLoad(
        position: Double,
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        reportingLoadPosition = max(0, position)
        reportingLoadUptime = uptime
    }

    func recordReportingSeek(
        to targetPosition: Double,
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        let rawTarget = targetPosition.isFinite ? max(0, targetPosition) : 0
        let clampedTarget: Double
        if let audioDur = audio?.duration, audioDur > 0 {
            clampedTarget = min(audioDur, rawTarget)
        } else {
            clampedTarget = rawTarget
        }
        guard var session = activeReportingSession,
              session.generation == playbackGeneration,
              session.entryID == currentEntryID else {
            reportingLoadPosition = clampedTarget
            reportingLoadUptime = uptime
            return
        }
        if session.isSegmentActive {
            accumulateContinuousDelta(
                into: &session,
                observedElapsed: max(0, liveElapsed),
                uptime: uptime
            )
        }
        session.lastObservedElapsed = clampedTarget
        session.lastSampleUptime = uptime
        session.awaitingSeekTarget = clampedTarget
        session.awaitingSeekUptime = uptime
        activeReportingSession = session
    }

    func pauseReportingSegment(uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard var session = activeReportingSession,
              session.generation == playbackGeneration,
              session.entryID == currentEntryID else { return }
        if session.isSegmentActive {
            accumulateContinuousDelta(
                into: &session,
                observedElapsed: max(0, audio?.elapsed ?? liveElapsed),
                uptime: uptime
            )
            session.isSegmentActive = false
        }
        session.lastSampleUptime = uptime
        activeReportingSession = session
        if !isPlaying { snapshotReportingDraftForBackground(uptime: uptime) }
    }

    func beginOrUpdateReportingSession(
        entry: UUID,
        currentElapsed: Double,
        isActivelyPlaying: Bool = true,
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        let observed = currentElapsed.isFinite ? max(0, currentElapsed) : 0
        if activeReportingSession?.generation == playbackGeneration,
           activeReportingSession?.entryID == entry {
            sampleActiveReportingSession(
                currentElapsed: observed,
                isActivelyPlaying: isActivelyPlaying,
                uptime: uptime
            )
            return
        }
        finishReportingSession(reason: .ui, uptime: uptime)
        let reportedSong = historySong()
        let baselineElapsed = reportingLoadPosition
        let baselineUptime = min(reportingLoadUptime, uptime)
        let isDownloaded = isPlayingDownloadedResource
        let effectiveCollection: PlaybackCollectionReference? =
            (currentEntryWasUserQueued || recommendedEntries.contains(entry)) ? nil : activeCollection
        var session = ActiveReportingSession(
            generation: playbackGeneration,
            entryID: entry,
            song: reportedSong,
            collection: effectiveCollection,
            isDownloaded: isDownloaded,
            quality: actualQuality,
            accumulatedSeconds: 0,
            lastObservedElapsed: baselineElapsed,
            lastSampleUptime: baselineUptime,
            isSegmentActive: isActivelyPlaying,
            awaitingSeekTarget: nil,
            awaitingSeekUptime: nil
        )
        if isActivelyPlaying {
            accumulateContinuousDelta(into: &session, observedElapsed: observed, uptime: uptime)
        } else {
            session.lastObservedElapsed = observed
            session.lastSampleUptime = uptime
        }
        activeReportingSession = session
        clearReportingDraftIfNeeded()
        reportingObserver?.playbackDidConfirm(song: reportedSong, collection: effectiveCollection, downloaded: isDownloaded, quality: actualQuality)
    }

    func sampleActiveReportingSession(
        currentElapsed: Double,
        isActivelyPlaying: Bool,
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        guard var session = activeReportingSession,
              session.generation == playbackGeneration,
              session.entryID == currentEntryID else { return }
        let observed = currentElapsed.isFinite ? max(0, currentElapsed) : 0

        if let seekTarget = session.awaitingSeekTarget {
            let nearTarget = abs(observed - seekTarget) <= 2.0
            let clampedAtEnd: Bool = {
                if let audioDur = audio?.duration, audioDur > 0, seekTarget >= audioDur {
                    return observed >= max(0, audioDur - 1.0)
                }
                return false
            }()
            let settledByTimeout = isActivelyPlaying
                && session.awaitingSeekUptime.map { uptime - $0 >= 1.5 } == true
            guard nearTarget || clampedAtEnd || settledByTimeout else { return }
            session.awaitingSeekTarget = nil
            session.awaitingSeekUptime = nil
            session.lastObservedElapsed = nearTarget ? seekTarget : observed
            session.lastSampleUptime = nearTarget ? min(session.lastSampleUptime, uptime) : uptime
        }

        if isActivelyPlaying {
            clearReportingDraftIfNeeded()
            if session.isSegmentActive {
                accumulateContinuousDelta(into: &session, observedElapsed: observed, uptime: uptime)
            } else {
                session.isSegmentActive = true
                session.lastObservedElapsed = observed
                session.lastSampleUptime = uptime
            }
        } else {
            if session.isSegmentActive {
                accumulateContinuousDelta(into: &session, observedElapsed: observed, uptime: uptime)
                session.isSegmentActive = false
            }
            session.lastObservedElapsed = observed
            session.lastSampleUptime = uptime
        }
        activeReportingSession = session
        if !isActivelyPlaying && !isPlaying { snapshotReportingDraftForBackground(uptime: uptime) }
    }

    func snapshotReportingDraftForBackground(
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        guard !isPlaying else {
            clearReportingDraftIfNeeded()
            return
        }
        guard var session = activeReportingSession else {
            clearReportingDraftIfNeeded()
            return
        }
        let matchesCurrent = session.generation == playbackGeneration && session.entryID == currentEntryID
        if matchesCurrent, session.isSegmentActive, session.awaitingSeekTarget == nil {
            accumulateContinuousDelta(
                into: &session,
                observedElapsed: max(0, audio?.elapsed ?? liveElapsed),
                uptime: uptime
            )
            session.isSegmentActive = false
            activeReportingSession = session
        }
        let trackDuration = max(session.song.duration, matchesCurrent ? Int(duration.rounded()) : 0)
        let raw = Int(max(0, session.accumulatedSeconds).rounded(.towardZero))
        let playedSeconds = trackDuration > 0 ? min(raw, trackDuration) : raw
        guard playedSeconds >= 3 else {
            clearReportingDraftIfNeeded()
            return
        }
        guard !hasPublishedReportingDraft else { return }
        hasPublishedReportingDraft = true
        reportingObserver?.playbackReportingDraftDidChange(PlaybackReportingEvent(
            song: session.song,
            collection: session.collection,
            playedSeconds: playedSeconds,
            endReason: .interrupt,
            isDownloaded: session.isDownloaded,
            quality: session.quality
        ))
    }

    func finishReportingSession(
        reason: PlaybackReportingEndReason,
        finalElapsed: Double? = nil,
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        clearReportingDraftIfNeeded()
        guard var session = activeReportingSession else { return }
        activeReportingSession = nil
        let matchesCurrent = session.generation == playbackGeneration && session.entryID == currentEntryID
        if matchesCurrent, session.isSegmentActive, session.awaitingSeekTarget == nil {
            accumulateContinuousDelta(
                into: &session,
                observedElapsed: max(0, finalElapsed ?? liveElapsed),
                uptime: uptime
            )
        }
        let trackDuration = max(session.song.duration, matchesCurrent ? Int(duration.rounded()) : 0)
        let accumulated = max(0, session.accumulatedSeconds)
        let completed = reason == .playend
        let playedSeconds: Int
        if completed {
            let raw = max(1, Int(accumulated.rounded()))
            playedSeconds = trackDuration > 0 ? min(raw, trackDuration) : raw
        } else {
            let raw = Int(accumulated.rounded(.towardZero))
            playedSeconds = trackDuration > 0 ? min(raw, trackDuration) : raw
        }
        guard completed || playedSeconds >= 3 else { return }
        reportingObserver?.playbackDidFinish(PlaybackReportingEvent(
            song: session.song,
            collection: session.collection,
            playedSeconds: playedSeconds,
            endReason: reason,
            isDownloaded: session.isDownloaded,
            quality: session.quality
        ))
    }

    private func clearReportingDraftIfNeeded() {
        guard hasPublishedReportingDraft else { return }
        hasPublishedReportingDraft = false
        reportingObserver?.playbackReportingDraftDidChange(nil)
    }

    private func accumulateContinuousDelta(
        into session: inout ActiveReportingSession,
        observedElapsed: Double,
        uptime: TimeInterval
    ) {
        let trackDelta = observedElapsed - session.lastObservedElapsed
        let wallDelta = max(0, uptime - session.lastSampleUptime)
        let maxPlausibleAdvance = wallDelta * Self.maxPlaybackRateAllowance + Self.continuousJitterAllowance
        if trackDelta > 0 && trackDelta <= maxPlausibleAdvance {
            session.accumulatedSeconds += trackDelta
        }
        session.lastObservedElapsed = observedElapsed
        session.lastSampleUptime = uptime
    }
}
