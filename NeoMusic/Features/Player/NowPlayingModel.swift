import AVFoundation
import FrontAMPlayer
import MediaPlayer
import SwiftUI
import UIKit

protocol PlaybackErrorClassifying: Error {
    var actionablePlaybackMessage: String? { get }
}

@MainActor
protocol PlaybackResourceResolving {
    var usesSynchronousLocalResolution: Bool { get }
    var supportsSingAlong: Bool { get }
    func synchronousLocalURL(for songID: String) -> URL?
    func resolveResource(for songID: String) async throws -> PlaybackResource
    func probeSingAlongAvailability(for songID: String) async -> Bool?
    func resolveSingAlongResource(for songID: String, initialVocalLevel: Float) async throws -> PlaybackResource?
}

@MainActor
protocol PlaybackOfflineSongProviding {
    func offlineSong(for songID: String) -> LibrarySongItem?
}

@MainActor
protocol PlaybackSingAlongPresenting {
    func syncSingAlongState(isEnabled: Bool, vocalLevel: Double)
    func notifySingAlongAvailabilityChanged()
    func showSingAlongFailureMessage(_ message: String)
}

@MainActor
protocol PlaybackWidgetStateObserving: AnyObject {
    func playbackStateDidChangeForWidget()
}

enum SongTransitionStyle: String, CaseIterable, Sendable {
    case autoMix
    case crossfade
}

@MainActor @Observable
final class NowPlayingModel {
    enum RepeatMode: String, Codable, Sendable { case off, all, one }

    let history = NowPlayingHistory()
    var currentEntryID: UUID? { hasCurrent ? occurrences[currentIndex].id : nil }

    var playbackHistoryVersion: NowPlayingHistory.Version {
        history.version(owner: resolvedOnlineOwnerID, generation: playbackGeneration, entry: currentEntryID)
    }

    var playbackHistory: [TrackPlaybackEvent] {
        history.visible(owner: resolvedOnlineOwnerID, generation: playbackGeneration, entry: currentEntryID)
    }

    @ObservationIgnored private var recentSongCache: (version: NowPlayingHistory.Version, songs: [LibrarySongItem])?

    var recentlyPlayedSongs: [LibrarySongItem] {
        let version = history.version(owner: resolvedOnlineOwnerID, generation: 0, entry: nil)
        if let cache = recentSongCache, cache.version == version { return cache.songs }
        var seen = Set<String>()
        let songs: [LibrarySongItem] = history.visible(owner: resolvedOnlineOwnerID, generation: 0, entry: nil)
            .reversed().compactMap { seen.insert($0.song.id).inserted ? $0.song : nil }
        recentSongCache = (version, songs)
        return songs
    }

    func clearPlaybackHistory() { history.clear(owner: resolvedOnlineOwnerID) }

    func playFromHistory(_ eventID: UUID) {
        guard let event = playbackHistory.first(where: { $0.id == eventID }) else { return }
        if hasCurrent {
            insertNext([event.song], userQueued: false)
            if !isPlaying { isPlaying = true }
            select(currentIndex + 1)
        } else {
            play([event.song], from: "历史记录", shuffled: false)
        }
    }

    struct QueueOccurrence: Identifiable, Equatable {
        let id: UUID
        var song: LibrarySongItem

        init(_ song: LibrarySongItem, id: UUID = UUID()) {
            self.id = id
            self.song = song
        }
    }

    var occurrences: [QueueOccurrence] {
        didSet {
            queueRevision &+= 1
            updateRemoteCommandAvailability()
            if occurrences.isEmpty && !applyingState {
                clearSystemNowPlayingInfo()
            }
            if !applyingState { widgetStateObserver?.playbackStateDidChangeForWidget() }
        }
    }
    var queue: [LibrarySongItem] { occurrences.map(\.song) }
    var entryIDs: [UUID] { occurrences.map(\.id) }
    private(set) var queueRevision: UInt64 = 0
    private(set) var artworkRevision: UInt64 = 0
    func bumpArtworkRevision() { artworkRevision &+= 1 }
    var playbackGeneration: UInt64 = 0
    var queueGeneration: UInt64 = 0

    struct PlaybackToken: Equatable {
        let queue: UInt64
        let playback: UInt64
        let intent: UInt64
    }

    @ObservationIgnored private var playbackIntent: UInt64 = 0
    var playbackToken: PlaybackToken {
        PlaybackToken(queue: queueGeneration, playback: playbackGeneration, intent: playbackIntent)
    }
    var currentIndex: Int {
        didSet {
            updateRemoteCommandAvailability()
            if !applyingState {
                widgetStateObserver?.playbackStateDidChangeForWidget()
                probeCurrentTrackSingAlongAvailabilityIfNeeded()
            }
        }
    }
    var originalOrder: [UUID] = []
    var applyingState = false
    var isPlaying: Bool { didSet { if !applyingState, oldValue != isPlaying { widgetStateObserver?.playbackStateDidChangeForWidget() } } }
    @ObservationIgnored var idleAnchorTimestamp: TimeInterval = ProcessInfo.processInfo.systemUptime
    var storedElapsed: Double {
        didSet {
            if storedElapsed != oldValue {
                idleAnchorTimestamp = ProcessInfo.processInfo.systemUptime
            }
        }
    }
    var elapsed: Double {
        get { timelineAnchor.elapsed() }
        set {
            let raw = newValue.isFinite ? max(0, newValue) : 0
            let target: Double
            if !updatingTime, !applyingState, let audioDur = audio?.duration, audioDur > 0 {
                target = min(audioDur, raw)
            } else {
                target = raw
            }
            if !updatingTime && !applyingState {
                recordReportingSeek(to: target)
            }
            storedElapsed = target
            if !updatingTime && !applyingState {
                lastAutoMixHandoff = nil
                audio?.seek(to: target)
                saveQueue()
                updateNowPlaying()
            }
        }
    }
    var repeatMode = RepeatMode.all {
        didSet {
            if !applyingState {
                if repeatMode != .off { stopAutomaticContinuation() }
                else if oldValue != .off { resumePreferredAutoplay() }
                if isRoamingContinuation, repeatMode == .all {
                    repeatMode = .off
                    return
                }
                prepareNext()
                if oldValue == .one, repeatMode == .off, let continuation, isRoamingContinuation {
                    replenish(continuation, false, false)
                }
            }
            updateRemoteCommandAvailability()
            saveQueue()
            if !applyingState { widgetStateObserver?.playbackStateDidChangeForWidget() }
        }
    }
    var isShuffled = false {
        didSet {
            guard !applyingState, oldValue != isShuffled, hasCurrent else { return }
            if isShuffled {
                let allIDs = entryIDs
                let activeSet = Set(allIDs)
                var merged = originalOrder.filter { activeSet.contains($0) }
                let existing = Set(merged)
                for id in allIDs where !existing.contains(id) {
                    merged.append(id)
                }
                originalOrder = merged
            }
            let start = currentIndex + 1
            let order = Dictionary(originalOrder.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { a, _ in a })
            let boundary = autoplayStartIndex
            for range in [start..<boundary, boundary..<occurrences.endIndex] where range.count > 1 {
                if isShuffled {
                    occurrences[range].shuffle()
                } else {
                    occurrences[range].sort { order[$0.id, default: Int.max] < order[$1.id, default: Int.max] }
                }
            }
            prepareNext()
            saveQueue()
        }
    }
    static let guestSourceOwnerID = "guest"

    var savedSourceTitle: String?
    var sourceOwnerID: String?
    var sourceTitleAwaitingIdentity = false
    var sourceTitle: String? {
        get {
            if sourceTitleAwaitingIdentity { return nil }
            if hasResolvedOnlineIdentity, !Self.sourceOwner(sourceOwnerID, matches: resolvedOnlineOwnerID) { return nil }
            return savedSourceTitle
        }
        set { savedSourceTitle = newValue }
    }
    var continuation: PlaybackQueueContinuation? {
        didSet {
            if !applyingState, isRoamingContinuation, repeatMode == .all {
                repeatMode = .off
            }
            updateRemoteCommandAvailability()
        }
    }
    var userQueuedIDs: Set<UUID> = []
    @ObservationIgnored var currentEntryWasUserQueued = false
    var pendingPlay: PendingPlay?

    enum PlaybackReportingEndReason: String, Codable, Equatable, Sendable {
        case playend
        case ui
        case interrupt
    }

    struct PlaybackReportingEvent: Equatable {
        let song: LibrarySongItem
        let collection: PlaybackCollectionReference?
        let playedSeconds: Int
        let endReason: PlaybackReportingEndReason
        let isDownloaded: Bool
        var quality: String? = nil
        var completed: Bool { endReason == .playend }
    }

    @ObservationIgnored private(set) var reportingObserver: (any PlaybackReportingObserving)?
    var queueContinues: Bool { continuation != nil }
    @ObservationIgnored private(set) var continuationProvider: (any PlaybackContinuationProviding)?
    var autoplayPreferred = false {
        didSet { defaults.set(autoplayPreferred, forKey: AppDefaultsKey.autoplayEnabled) }
    }
    var autoplayMode: AutoplayMode = .similarSongs {
        didSet {
            guard oldValue != autoplayMode else { return }
            defaults.set(autoplayMode.rawValue, forKey: AppDefaultsKey.autoplayMode)
            refreshAutoplayMode()
        }
    }
    var isRecommendationsOffline: Bool {
        continuationProvider?.isRecommendationsOffline ?? LibraryNetworkAccess.isOffline
    }
    var canRequestHeartRecommendations: Bool {
        continuationProvider?.canRequestHeartRecommendations ?? true
    }
    var canAutomaticallyContinue: Bool {
        isAutomaticContinuationEnabled || (hasCurrent && !isRoamingContinuation && !isRecommendationsOffline
            && (autoplayMode != .heart || canRequestHeartRecommendations)
            && continuationProvider?.recommendationOwner(for: current) != nil)
    }
    var pendingRecommendation: PlaybackQueueContinuation? { didSet { updateRemoteCommandAvailability() } }
    var isAutomaticContinuationEnabled: Bool { pendingRecommendation != nil || continuation?.kind == .recommendations }
    var isRoamingContinuation: Bool { continuation?.isRoaming == true && !isAutomaticContinuationEnabled }
    var hasRecommendationBatch = false
    // Played recommendations become ordinary history. Only the pending suffix belongs to autoplay.
    var autoplayStartIndex: Int {
        var index = occurrences.endIndex
        while index > currentIndex + 1, recommendedEntries.contains(occurrences[index - 1].id) {
            index -= 1
        }
        return index
    }
    var recommendedEntries = Set<UUID>()
    @ObservationIgnored var recommendationTask: Task<Void, Never>?
    var advanceAfterRecommendations: UUID?
    var endedWaitingForRecommendations = false

    var pendingCollection: PlaybackCollectionReference?
    @ObservationIgnored var activeCollection: PlaybackCollectionReference?

    struct ActiveReportingSession {
        let generation: UInt64
        let entryID: UUID
        let song: LibrarySongItem
        let collection: PlaybackCollectionReference?
        let isDownloaded: Bool
        var quality: String? = nil
        var accumulatedSeconds: Double
        var lastObservedElapsed: Double
        var lastSampleUptime: TimeInterval
        var isSegmentActive: Bool
        var awaitingSeekTarget: Double?
        var awaitingSeekUptime: TimeInterval? = nil
    }

    @ObservationIgnored var activeReportingSession: ActiveReportingSession?
    @ObservationIgnored var hasPublishedReportingDraft = false
    @ObservationIgnored var reportingLoadPosition: Double = 0
    @ObservationIgnored var reportingLoadUptime: TimeInterval = ProcessInfo.processInfo.systemUptime

    struct PendingPlay: Identifiable {
        var songs: [LibrarySongItem]
        let source: String
        let shuffled: Bool
        var startingIndex: Int? = nil
        var collection: PlaybackCollectionReference? = nil
        var continuation: PlaybackQueueContinuation? = nil
        var sourceOwnerID: String? = nil
        var onStarted: (() -> Void)? = nil
        let id = UUID()

        @MainActor func belongs(to ownerID: String?, canPlayOffline: @MainActor (LibrarySongItem) -> Bool) -> Bool {
            NowPlayingModel.sourceOwner(sourceOwnerID, matches: ownerID)
                && NowPlayingModel.sourceOwner(collection?.ownerID, matches: ownerID)
                && NowPlayingModel.sourceOwner(continuation?.ownerID, matches: ownerID)
                && songs.allSatisfy { $0.onlineOwnerID == nil || $0.onlineOwnerID == ownerID || canPlayOffline($0) }
        }
    }

    static let unifiedPlaybackErrorMessage = "暂时无法播放此歌曲，请稍后重试。"
    static let defaultPlaybackRetryDelays: [Duration] = [.milliseconds(350), .milliseconds(800)]
    static let defaultPlaybackRetryStabilityDuration: TimeInterval = 3.0

    @ObservationIgnored let defaults: UserDefaults

    init(queue: [LibrarySongItem], currentIndex: Int, isPlaying: Bool = true, elapsed: Double = 1,
         defaults: UserDefaults = .standard,
         playbackRetryDelays: [Duration] = NowPlayingModel.defaultPlaybackRetryDelays,
         playbackRetryStabilityDuration: TimeInterval = NowPlayingModel.defaultPlaybackRetryStabilityDuration,
         makeAudioEngine: @escaping @MainActor () -> LocalPlaybackEngine = { LocalPlaybackEngine() }) {
        self.defaults = defaults
        let initialEntries = queue.map { QueueOccurrence($0) }
        self.occurrences = initialEntries
        self.originalOrder = initialEntries.map(\.id)
        self.currentIndex = min(max(0, currentIndex), max(0, queue.count - 1))
        self.isPlaying = isPlaying
        self.storedElapsed = elapsed
        self.playbackRetryDelays = playbackRetryDelays
        self.playbackRetryStabilityDuration = max(0, playbackRetryStabilityDuration)
        self.makeAudioEngine = makeAudioEngine
        self._autoplayPreferred = defaults.bool(forKey: AppDefaultsKey.autoplayEnabled)
        if self._autoplayPreferred { self._repeatMode = .off }
        self._autoplayMode = AutoplayMode(rawValue: defaults.string(forKey: AppDefaultsKey.autoplayMode) ?? "") ?? .similarSongs
        self._autoMixThreshold = AutoMixThreshold(rawValue: defaults.string(forKey: AppDefaultsKey.autoMixThreshold) ?? "") ?? .standard
        self._songTransitionStyle = SongTransitionStyle(rawValue: defaults.string(forKey: AppDefaultsKey.songTransitionStyle) ?? "") ?? .autoMix
        if defaults.object(forKey: AppDefaultsKey.songTransitionEnabled) != nil {
            self._isSongTransitionEnabled = defaults.bool(forKey: AppDefaultsKey.songTransitionEnabled)
        } else {
            self._isSongTransitionEnabled = defaults.bool(forKey: AppDefaultsKey.autoMixEnabled)
        }
        if defaults.object(forKey: AppDefaultsKey.crossfadeDuration) != nil {
            self._crossfadeDuration = LocalPlaybackEngine.clampedCrossfadeDuration(
                defaults.double(forKey: AppDefaultsKey.crossfadeDuration)
            )
        } else {
            self._crossfadeDuration = LocalPlaybackEngine.defaultCrossfadeDuration
        }
    }

    var hasCurrent: Bool { occurrences.indices.contains(currentIndex) }
    var current: LibrarySongItem {
        hasCurrent
            ? occurrences[currentIndex].song
            : LibrarySongItem(id: "", title: "未在播放", artist: "", album: "", albumArtist: "", trackNumber: 0, artwork: .missing)
    }
    var duration: Double {
        if let duration = audio?.duration, duration > 0 { return duration }
        return Double(max(current.duration, 1))
    }
    var timelineAnchor: PlaybackTimelineAnchor {
        if let audio, hasCurrent, loadedEntry == occurrences[currentIndex].id {
            let anchor = audio.timelineAnchor
            let effectiveRate = (isPlaying && !audio.isLoading && audio.error == nil) ? anchor.rate : 0
            return PlaybackTimelineAnchor(
                baseElapsed: anchor.baseElapsed,
                hostTimestamp: anchor.hostTimestamp,
                rate: effectiveRate,
                duration: anchor.duration
            )
        }
        return PlaybackTimelineAnchor(
            baseElapsed: storedElapsed,
            hostTimestamp: idleAnchorTimestamp,
            rate: 0,
            duration: 0
        )
    }
    var liveElapsed: Double { timelineAnchor.elapsed() }
    var isLoading: Bool { resolvingResource || retryingPlayback || (audio?.isLoading ?? false) || (audio?.isActivating ?? false) }
    var spectrumAnalyzer: ThreadSafeSpectrumAnalyzer? { audio?.spectrumAnalyzer }

    func spectrumLevels() -> [Float] { audio?.spectrumLevels() ?? Array(repeating: 0, count: 5) }
    var autoMixThreshold: AutoMixThreshold = .standard {
        didSet {
            defaults.set(autoMixThreshold.rawValue, forKey: AppDefaultsKey.autoMixThreshold)
            audio?.autoMixThreshold = autoMixThreshold
        }
    }
    var isSongTransitionEnabled: Bool = false {
        didSet {
            persistSongTransitionSettings()
            syncSongTransitionToAudio()
        }
    }
    var songTransitionStyle: SongTransitionStyle = .autoMix {
        didSet {
            persistSongTransitionSettings()
            syncSongTransitionToAudio()
        }
    }
    var crossfadeDuration: Double = LocalPlaybackEngine.defaultCrossfadeDuration {
        didSet {
            let clamped = LocalPlaybackEngine.clampedCrossfadeDuration(crossfadeDuration)
            if crossfadeDuration != clamped {
                crossfadeDuration = clamped
                return
            }
            defaults.set(clamped, forKey: AppDefaultsKey.crossfadeDuration)
            audio?.crossfadeDuration = clamped
        }
    }
    var isAutoMixEnabled: Bool {
        get { isSongTransitionEnabled && songTransitionStyle == .autoMix }
        set {
            if newValue {
                songTransitionStyle = .autoMix
                isSongTransitionEnabled = true
            } else if songTransitionStyle == .autoMix {
                isSongTransitionEnabled = false
            }
        }
    }
    var isConservativeCrossfadeEnabled: Bool {
        isSongTransitionEnabled && songTransitionStyle == .crossfade
    }

    private func persistSongTransitionSettings() {
        defaults.set(isSongTransitionEnabled, forKey: AppDefaultsKey.songTransitionEnabled)
        defaults.set(songTransitionStyle.rawValue, forKey: AppDefaultsKey.songTransitionStyle)
        defaults.set(isAutoMixEnabled, forKey: AppDefaultsKey.autoMixEnabled)
    }

    func syncSongTransitionToAudio() {
        guard let audio else { return }
        audio.autoMixThreshold = autoMixThreshold
        audio.crossfadeDuration = crossfadeDuration
        if isAutoMixEnabled {
            audio.crossfadeEnabled = false
            audio.autoMixEnabled = true
        } else if isConservativeCrossfadeEnabled {
            audio.autoMixEnabled = false
            audio.crossfadeEnabled = true
        } else {
            audio.autoMixEnabled = false
            audio.crossfadeEnabled = false
        }
    }
    var lastAutoMixHandoff: (outgoing: LibrarySongItem, timing: AutoMixHandoff, generation: UInt64)?
    var activeAutoMixDestination: (index: Int, timing: AutoMixHandoff)? {
        guard isPlaying, isAutoMixEnabled, let handoff = audio?.autoMixHandoff,
              let index = nextPlaybackIndex, occurrences.indices.contains(index),
              index != currentIndex, preparedEntry == occurrences[index].id else { return nil }
        return (index, handoff)
    }
    var presentedAutoMix: (LibrarySongItem, AutoMixHandoff)? {
        if let destination = activeAutoMixDestination { return (current, destination.timing) }
        guard isPlaying, isAutoMixEnabled, let handoff = lastAutoMixHandoff,
              handoff.generation == playbackGeneration else { return nil }
        return (handoff.outgoing, handoff.timing)
    }
    var autoMixStatus: String? { audio?.autoMixStatus }

    var isCrossfadeEnabled: Bool { isSongTransitionEnabled }
    var songTransitionAccessibilityLabel: String {
        songTransitionStyle == .crossfade ? "交叉淡化" : "AutoMix 智能衔接"
    }
    func toggleCrossfade() { isSongTransitionEnabled.toggle() }

    var previous: LibrarySongItem? { occurrences.indices.contains(currentIndex - 1) ? occurrences[currentIndex - 1].song : nil }
    var next: LibrarySongItem? { occurrences.indices.contains(currentIndex + 1) ? occurrences[currentIndex + 1].song : nil }
    var tailContinuation: PlaybackQueueContinuation? {
        continuation ?? (repeatMode == .off ? pendingRecommendation : nil)
    }
    var canSkipForward: Bool {
        if let destination = activeAutoMixDestination {
            return occurrences.indices.contains(destination.index + 1)
                || tailContinuation != nil
                || repeatMode == .all
        }
        return hasCurrent && (next != nil || tailContinuation != nil || repeatMode == .all)
    }
    var upcoming: [LibrarySongItem] {
        guard hasCurrent else { return [] }
        return occurrences.dropFirst(currentIndex + 1).map(\.song)
    }
    var hasUserQueuedUpcoming: Bool {
        guard hasCurrent else { return false }
        return occurrences.dropFirst(currentIndex + 1).contains { userQueuedIDs.contains($0.id) }
    }

    func togglePlayback() {
        guard hasCurrent else { return }
        playbackIntent &+= 1
        isPlaying.toggle()
        AppLogger.playback.notice("action.playback.toggle playing=\(self.isPlaying) track=\(Self.diagnosticTrackTag(self.current), privacy: .public)")
        if isPlaying {
            resumePreferredAutoplay()
            if loadedEntry == occurrences[currentIndex].id, audio?.error == nil, !retryingPlayback {
                audio?.play()
            } else {
                startCurrent(at: elapsed)
            }
        } else {
            pauseReportingSegment()
            cancelPlaybackRetry()
            if resolvingResource {
                let revision = UUID()
                resourceRevision = revision
                resourceTask?.cancel()
                resourceTask = nil
                resolvingResource = false
                setLoadingSingAlong(false)
                if let audio, loadedEntry == currentEntryID {
                    let desiredSingAlong = isSingAlongEnabled
                    let entry = currentEntryID
                    Task { @MainActor [weak self] in
                        let activeSingAlong = await audio.activeResourceIsSingAlong()
                        guard let self, self.resourceRevision == revision, self.currentEntryID == entry else { return }
                        if !desiredSingAlong {
                            self.setSingAlongEnabledState(false)
                            audio.restoreFullVocalOnActiveStream()
                            self.singAlongPresenter?.syncSingAlongState(isEnabled: false, vocalLevel: self.singAlongVocalLevel)
                        } else {
                            self.setSingAlongEnabledState(activeSingAlong)
                            if activeSingAlong {
                                audio.setSingAlongVocalLevel(Float(self.singAlongVocalLevel))
                            }
                            self.singAlongPresenter?.syncSingAlongState(isEnabled: activeSingAlong, vocalLevel: self.singAlongVocalLevel)
                        }
                    }
                }
            }
            lastAutoMixHandoff = nil
            advanceAfterRecommendations = nil
            endedWaitingForRecommendations = false
            audio?.pause()
            saveQueue()
            updateNowPlaying()
        }
    }

    func retryCurrentPlayback() {
        guard hasCurrent else { errorMessage = nil; return }
        AppLogger.playback.notice("action.playback.retry track=\(Self.diagnosticTrackTag(self.current), privacy: .public)")
        playbackIntent &+= 1
        errorMessage = nil
        isPlaying = true
        let safePosition: Double = (duration > 2 && elapsed >= duration - 1.5) ? 0 : max(0, elapsed)
        startCurrent(at: safePosition)
    }

    func skipForward() {
        if let destination = activeAutoMixDestination {
            playbackIntent &+= 1
            AppLogger.playback.notice("action.playback.skip dir=forward automix=true")
            let nextIndex = destination.index + 1
            if occurrences.indices.contains(nextIndex) {
                select(nextIndex)
                if let continuation { replenish(continuation, false, false) }
            } else if let tailContinuation {
                let incomingElapsed = destination.timing.incomingTimeline.elapsed()
                let limit = destination.timing.incomingTimeline.duration
                let position = limit > 0 ? min(limit, max(0, incomingElapsed)) : max(0, incomingElapsed)
                select(destination.index, at: position)
                replenish(tailContinuation, true, false)
            } else if repeatMode == .all, hasCurrent {
                select(0)
            }
            return
        }
        playbackIntent &+= 1
        guard canSkipForward else { return }
        AppLogger.playback.notice("action.playback.skip dir=forward")
        guard next != nil else {
            if let tailContinuation { replenish(tailContinuation, true, false); return }
            if repeatMode == .all && hasCurrent { select(0) }
            return
        }
        select(currentIndex + 1)
        if let continuation { replenish(continuation, false, false) }
    }

    func skipBackward() {
        if let destination = activeAutoMixDestination {
            playbackIntent &+= 1
            let restartIncoming = destination.timing.incomingTimeline.elapsed() > 3
            AppLogger.playback.notice("action.playback.skip dir=backward automix=true restart=\(restartIncoming)")
            if restartIncoming {
                select(destination.index, at: 0)
            } else {
                select(currentIndex, at: 0)
            }
            return
        }
        playbackIntent &+= 1
        AppLogger.playback.notice("action.playback.skip dir=backward restart=\(self.liveElapsed > 3)")
        if liveElapsed > 3 {
            seek(to: 0, source: .previous)
            return
        }
        let targetIndex: Int? = if occurrences.indices.contains(currentIndex - 1) {
            currentIndex - 1
        } else if repeatMode == .all, !queueContinues, occurrences.count > 1 {
            occurrences.count - 1
        } else {
            nil
        }
        guard let targetIndex, occurrences.indices.contains(targetIndex) else {
            seek(to: 0, source: .previous)
            return
        }
        history.returnToPrevious(generation: playbackGeneration, entry: currentEntryID,
            targetEntry: occurrences[targetIndex].id, owner: resolvedOnlineOwnerID)
        select(targetIndex)
    }

    func select(_ index: Int, at position: Double = 0, singAlongFallbackToOriginalOnFailure: Bool = false) {
        guard occurrences.indices.contains(index) else { return }
        AppLogger.playback.notice("action.playback.select index=\(index) track=\(Self.diagnosticTrackTag(self.occurrences[index].song), privacy: .public)")
        finishReportingSession(reason: .ui)
        if position == 0, index != currentIndex, hasCurrent,
           loadedEntry == occurrences[currentIndex].id, preparedEntry == occurrences[index].id,
           activeAutoMixDestination == nil,
           audio?.advancePrepared() == true {
            return
        }
        let selectedEntry = occurrences[index].id
        currentIndex = index
        currentEntryWasUserQueued = userQueuedIDs.remove(selectedEntry) != nil
        playbackGeneration &+= 1
        history.carryRecording(for: selectedEntry, to: playbackGeneration)
        lastAutoMixHandoff = nil
        updatingTime = true; elapsed = position; updatingTime = false
        startCurrent(at: position, singAlongFallbackToOriginalOnFailure: singAlongFallbackToOriginalOnFailure)
        updateAutoplayForCurrentTrack()
        if let continuation { replenish(continuation, false, false) }
    }

    func reorderUpcoming(indices: [Int], fromOffsets: IndexSet, toOffset: Int) {
        guard indices.allSatisfy({ occurrences.indices.contains($0) && $0 != currentIndex }),
              Set(indices).count == indices.count, fromOffsets.allSatisfy({ indices.indices.contains($0) }),
              toOffset >= 0, toOffset <= indices.count else { return }
        var moved = indices.map { occurrences[$0] }
        moved.move(fromOffsets: fromOffsets, toOffset: toOffset)
        // A drag cannot change which entries will be removed when autoplay is turned off.
        if !recommendedEntries.isEmpty {
            let boundary = autoplayStartIndex
            guard zip(indices, moved).allSatisfy({ ($0 >= boundary) == recommendedEntries.contains($1.id) }) else { return }
        }
        var reordered = occurrences
        for (slot, entry) in zip(indices, moved) { reordered[slot] = entry }
        occurrences = reordered
        if !isShuffled { originalOrder = entryIDs }
        prepareNext(); saveQueue()
    }

    func removeQueueEntry(at index: Int) {
        guard occurrences.indices.contains(index), index != currentIndex else { return }
        let entry = occurrences.remove(at: index).id
        recommendedEntries.remove(entry)
        if index < currentIndex { currentIndex -= 1 }
        originalOrder.removeAll { $0 == entry }; userQueuedIDs.remove(entry)
        prepareNext(); saveQueue()
    }

    func clearQueue() {
        AppLogger.playback.notice("action.playback.clear_queue")
        finishReportingSession(reason: .interrupt)
        pendingPlay = nil
        stopAutomaticContinuation()
        continuation = nil
        pendingCollection = nil
        activeCollection = nil
        cancelPlaybackRetry()
        resourceRevision = UUID()
        resourceTask?.cancel()
        resourceTask = nil
        resolvingResource = false
        clearNextPreparation()
        configuringAudio = true
        audio?.stop()
        configuringAudio = false
        loadedEntry = nil
        preparedEntry = nil
        actualQuality = nil
        isPlayingDownloadedResource = false
        loadedAudioFileURL = nil
        errorMessage = nil
        lastAutoMixHandoff = nil
        applyingState = true
        originalOrder = []
        userQueuedIDs = []
        currentEntryWasUserQueued = false
        recommendedEntries = []
        unavailableIDs = []
        offlineSongIDs = []
        occurrences = []
        currentIndex = 0
        storedElapsed = 0
        isPlaying = false
        savedSourceTitle = nil
        sourceOwnerID = nil
        sourceTitleAwaitingIdentity = false
        applyingState = false
        queueGeneration &+= 1
        playbackGeneration &+= 1
        clearSystemNowPlayingInfo()
        updateRemoteCommandAvailability()
        widgetStateObserver?.playbackStateDidChangeForWidget()
        saveQueue()
    }

    func canPlayOffline(_ song: LibrarySongItem) -> Bool {
        if song.isOnline || song.displaySource.isCatalogGuest { return offlineSongProvider?.offlineSong(for: song.id) != nil }
        return song.unavailabilityReason == nil
    }

    func requestPlay(_ songs: [LibrarySongItem], from source: String, shuffled: Bool,
                     collection: PlaybackCollectionReference? = nil,
                     continuation: PlaybackQueueContinuation? = nil, sourceOwnerID: String? = nil, givesFeedback: Bool = true,
                     onStarted: (() -> Void)? = nil) {
        requestPlay(PendingPlay(songs: songs, source: source, shuffled: shuffled, collection: collection,
                                continuation: continuation, sourceOwnerID: sourceOwnerID, onStarted: onStarted), givesFeedback: givesFeedback)
    }

    func requestPlay(_ songs: [LibrarySongItem], startingAt index: Int, from source: String,
                     collection: PlaybackCollectionReference? = nil,
                     continuation: PlaybackQueueContinuation? = nil, sourceOwnerID: String? = nil, givesFeedback: Bool = true,
                     onStarted: (() -> Void)? = nil) {
        guard songs.indices.contains(index) else { return }
        requestPlay(PendingPlay(songs: songs, source: source, shuffled: false, startingIndex: index,
                                collection: collection, continuation: continuation, sourceOwnerID: sourceOwnerID, onStarted: onStarted),
                    givesFeedback: givesFeedback)
    }

    func requestSimilarStation(_ songs: [LibrarySongItem], seedID: Int64, currentSongID: Int64?,
                               from source: String, continuation: PlaybackQueueContinuation,
                               requestedAt token: PlaybackToken, onStarted: @escaping () -> Void) {
        guard playbackToken == token else { return }
        if hasCurrent && currentSongID == seedID {
            let similar = songs.filter { $0.onlineSongID != seedID }
            guard !similar.isEmpty else { return }
            requestPlay(PendingPlay(songs: [current] + similar, source: source, shuffled: false, startingIndex: 1,
                                    continuation: continuation, onStarted: onStarted), givesFeedback: false)
            return
        }
        requestPlay(PendingPlay(songs: songs, source: source, shuffled: false, continuation: continuation,
                                onStarted: onStarted), givesFeedback: false)
    }

    private func requestPlay(_ request: PendingPlay, givesFeedback: Bool) {
        guard !request.songs.isEmpty else { return }
        playbackIntent &+= 1
        var selection = request
        if LibraryNetworkAccess.isOffline {
            let indices = request.songs.indices.filter { canPlayOffline(request.songs[$0]) }
            if indices.isEmpty || request.startingIndex.map({ !indices.contains($0) }) == true {
                _ = LibraryNetworkAccess.allowOnlineAction()
                return
            }
            selection.startingIndex = request.startingIndex.flatMap { indices.firstIndex(of: $0) }
            selection.songs = indices.map { request.songs[$0] }
        }
        selection.sourceOwnerID = playbackOwner(for: selection.songs, collection: selection.collection,
                                                    continuation: selection.continuation, explicitOwner: selection.sourceOwnerID)
        guard !hasResolvedOnlineIdentity || selection.belongs(to: resolvedOnlineOwnerID, canPlayOffline: canPlayOffline) else { return }
        if givesFeedback { LibraryHaptics.impact() }
        if hasUserQueuedUpcoming { pendingPlay = selection }
        else { start(selection) }
    }

    func confirmPendingPlay() {
        guard let pending = pendingPlay else { return }
        pendingPlay = nil
        start(pending)
    }

    @discardableResult
    func playSuggestedCollection(
        _ songs: [LibrarySongItem],
        from source: String,
        shuffled: Bool = false,
        collection: PlaybackCollectionReference,
        continuation: PlaybackQueueContinuation? = nil,
        sourceOwnerID: String? = nil
    ) -> Bool {
        var candidateSongs = songs
        if LibraryNetworkAccess.isOffline {
            candidateSongs = songs.filter { canPlayOffline($0) }
        }
        guard !candidateSongs.isEmpty else { return false }
        let resolvedOwner = playbackOwner(
            for: candidateSongs,
            collection: collection,
            continuation: continuation,
            explicitOwner: sourceOwnerID
        )
        if hasResolvedOnlineIdentity {
            let probe = PendingPlay(
                songs: candidateSongs,
                source: source,
                shuffled: shuffled,
                collection: collection,
                continuation: continuation,
                sourceOwnerID: resolvedOwner
            )
            guard probe.belongs(to: resolvedOnlineOwnerID, canPlayOffline: canPlayOffline) else {
                return false
            }
        }
        playbackIntent &+= 1
        play(
            candidateSongs,
            from: source,
            shuffled: shuffled,
            collection: collection,
            continuation: continuation,
            sourceOwnerID: resolvedOwner
        )
        return true
    }

    private func start(_ pending: PendingPlay) {
        guard !hasResolvedOnlineIdentity || pending.belongs(to: resolvedOnlineOwnerID, canPlayOffline: canPlayOffline) else { return }
        if let index = pending.startingIndex {
            play(pending.songs, startingAt: index, from: pending.source, collection: pending.collection, continuation: pending.continuation,
                 sourceOwnerID: pending.sourceOwnerID)
        } else {
            play(pending.songs, from: pending.source, shuffled: pending.shuffled, collection: pending.collection, continuation: pending.continuation,
                 sourceOwnerID: pending.sourceOwnerID)
        }
        pending.onStarted?()
    }

    static func sourceOwner(_ sourceOwnerID: String?, matches ownerID: String?) -> Bool {
        sourceOwnerID == nil || sourceOwnerID == (ownerID ?? guestSourceOwnerID)
    }

    private func playbackOwner(for songs: [LibrarySongItem], collection: PlaybackCollectionReference?,
                               continuation: PlaybackQueueContinuation?, explicitOwner: String?) -> String? {
        explicitOwner ?? collection?.ownerID ?? continuation?.ownerID ?? songs.lazy.compactMap { song in
            guard let owner = song.onlineOwnerID else { return nil }
            if self.hasResolvedOnlineIdentity, owner != self.resolvedOnlineOwnerID, self.canPlayOffline(song) { return nil }
            return owner
        }.first
    }

    func play(_ songs: [LibrarySongItem], from source: String, shuffled: Bool,
              collection: PlaybackCollectionReference? = nil, continuation: PlaybackQueueContinuation? = nil,
              sourceOwnerID: String? = nil) {
        guard !songs.isEmpty else { return }
        finishReportingSession(reason: .ui)
        pendingPlay = nil
        stopAutomaticContinuation()
        pendingCollection = collection
        activeCollection = collection
        queueRestorationFailed = false
        pendingRestoredSongs = [:]
        userQueuedIDs = []
        currentEntryWasUserQueued = false
        applyingState = true
        let original = songs.map { QueueOccurrence($0) }
        occurrences = shuffled ? original.shuffled() : original
        originalOrder = original.map(\.id)
        currentIndex = 0
        elapsed = 0
        isShuffled = shuffled
        applyingState = false
        queueGeneration &+= 1
        playbackGeneration &+= 1
        isPlaying = true
        self.sourceOwnerID = playbackOwner(for: songs, collection: collection, continuation: continuation, explicitOwner: sourceOwnerID)
        savedSourceTitle = source
        sourceTitleAwaitingIdentity = false
        startQueue(continuation: continuation)
    }

    func play(_ songs: [LibrarySongItem], startingAt index: Int, from source: String,
              collection: PlaybackCollectionReference? = nil, continuation: PlaybackQueueContinuation? = nil,
              sourceOwnerID: String? = nil) {
        guard songs.indices.contains(index) else { return }
        finishReportingSession(reason: .ui)
        pendingPlay = nil
        stopAutomaticContinuation()
        pendingCollection = collection
        activeCollection = collection
        queueRestorationFailed = false
        pendingRestoredSongs = [:]
        userQueuedIDs = []
        currentEntryWasUserQueued = false
        applyingState = true
        occurrences = songs.map { QueueOccurrence($0) }
        originalOrder = entryIDs
        isShuffled = false
        currentIndex = index
        elapsed = 0
        applyingState = false
        queueGeneration &+= 1
        playbackGeneration &+= 1
        isPlaying = true
        self.sourceOwnerID = playbackOwner(for: songs, collection: collection, continuation: continuation, explicitOwner: sourceOwnerID)
        savedSourceTitle = source
        sourceTitleAwaitingIdentity = false
        startQueue(continuation: continuation)
    }

    private func startQueue(continuation: PlaybackQueueContinuation?) {
        AppLogger.playback.notice("action.playback.start count=\(self.occurrences.count) index=\(self.currentIndex) shuffled=\(self.isShuffled) track=\(Self.diagnosticTrackTag(self.current), privacy: .public)")
        self.continuation = continuation
        if continuation?.kind == .recommendations {
            hasRecommendationBatch = true
            recommendedEntries = Set(entryIDs)
            repeatMode = .off
        }
        startCurrent()
        resumePreferredAutoplay()
    }

    func insertNext(_ songs: [LibrarySongItem], userQueued: Bool = true) {
        guard !songs.isEmpty else { return }
        queueRestorationFailed = false
        let additions = songs.map { QueueOccurrence($0) }
        let ids = additions.map(\.id)
        let activeDestination = activeAutoMixDestination
        let anchorIndex: Int? = if let destination = activeDestination {
            destination.index
        } else if hasCurrent {
            currentIndex
        } else {
            nil
        }
        let anchorEntry = anchorIndex.map { occurrences[$0].id }
        let position = anchorIndex.map { min($0 + 1, occurrences.count) } ?? occurrences.count
        occurrences.insert(contentsOf: additions, at: position)
        if activeDestination != nil, position <= currentIndex {
            currentIndex += additions.count
        }
        if let anchorEntry, let originalAnchorIndex = originalOrder.firstIndex(of: anchorEntry) {
            originalOrder.insert(contentsOf: ids, at: originalAnchorIndex + 1)
        } else {
            originalOrder.insert(contentsOf: ids, at: min(position, originalOrder.count))
        }
        if userQueued { userQueuedIDs.formUnion(ids) }
        if activeDestination == nil {
            prepareNext()
        } else {
            updateNowPlaying()
        }
        saveQueue()
    }

    func appendLater(_ songs: [LibrarySongItem]) {
        appendToEnd(songs, userQueued: true)
    }

    func appendContinuing(_ songs: [LibrarySongItem]) {
        appendToEnd(songs, userQueued: false)
    }

    func appendToEnd(_ songs: [LibrarySongItem], userQueued: Bool, recommendationsFrom start: Int? = nil) {
        guard !songs.isEmpty else { return }
        let previousNextEntry = nextPlaybackIndex.flatMap { occurrences.indices.contains($0) ? occurrences[$0].id : nil }
        queueRestorationFailed = false
        let additions = songs.map { QueueOccurrence($0) }
        let ids = additions.map(\.id)
        let position = start ?? (userQueued ? autoplayReplacementIndex : occurrences.endIndex)
        let end = start == nil ? position : occurrences.endIndex
        if end > position {
            let removed = Set(occurrences[position..<end].map(\.id))
            recommendedEntries.subtract(removed)
            originalOrder.removeAll { removed.contains($0) }
        }
        if position < occurrences.endIndex, let anchor = originalOrder.firstIndex(of: occurrences[position].id) {
            originalOrder.insert(contentsOf: ids, at: anchor)
        } else {
            originalOrder.append(contentsOf: ids)
        }
        if start != nil { recommendedEntries.formUnion(ids) }
        occurrences.replaceSubrange(position..<end, with: additions)
        if userQueued { userQueuedIDs.formUnion(ids) }
        let currentNextEntry = nextPlaybackIndex.flatMap { occurrences.indices.contains($0) ? occurrences[$0].id : nil }
        if start != nil || currentNextEntry != previousNextEntry { prepareNext() }
        saveQueue()
    }

    func cycleRepeat() {
        if isRoamingContinuation {
            repeatMode = repeatMode == .one ? .off : .one
            return
        }
        repeatMode = switch repeatMode {
        case .off: .all
        case .all: .one
        case .one: .off
        }
    }

    var audio: LocalPlaybackEngine?
    @ObservationIgnored let makeAudioEngine: @MainActor () -> LocalPlaybackEngine
    var hasAudioEngine: Bool { audio != nil }
    @ObservationIgnored var mediaSession: PlaybackMediaSession?
    @ObservationIgnored var lastPublishedPlaybackRate: Double?
    @ObservationIgnored var lastPublishedEntryID: UUID?
    @ObservationIgnored var bufferingPublishTask: Task<Void, Never>?
    @ObservationIgnored var bufferingPublishGracePeriod: Duration = .milliseconds(400)
    var loadedEntry: UUID? {
        didSet {
            loadedResourceURL = nil
            loadedResourceFileExtension = nil
            loadedAudioFileURL = nil
            isPlayingDownloadedResource = false
        }
    }
    @ObservationIgnored var loadedResourceURL: URL? {
        didSet {
            guard loadedResourceURL != oldValue else { return }
            updateLoadedResourceFormatName()
        }
    }
    @ObservationIgnored var loadedResourceFileExtension: String? {
        didSet {
            guard loadedResourceFileExtension != oldValue else { return }
            updateLoadedResourceFormatName()
        }
    }
    private func updateLoadedResourceFormatName() {
        loadedResourceFormatName = loadedResourceURL.flatMap(AudioFileQualitySpec.losslessFormatName(for:))
            ?? AudioFileQualitySpec.losslessFormatName(forExtension: loadedResourceFileExtension)
    }
    private(set) var loadedResourceFormatName: String?
    var loadedAudioFileURL: URL? {
        didSet {
            guard loadedAudioFileURL != oldValue else { return }
            loadedAudioFileSpec = loadedAudioFileURL.flatMap(AudioFileQualitySpec.inspect(url:))
        }
    }
    private(set) var loadedAudioFileSpec: AudioFileQualitySpec?
    var isPlayingDownloadedResource = false
    func displaysDownloadedQuality(fileExists: Bool = false) -> Bool {
        if loadedEntry != nil || loadedAudioFileURL != nil { return isPlayingDownloadedResource }
        return hasOfflineCurrentSong || fileExists
    }

    var loadedAudioFileFormat: String? {
        guard let ext = loadedAudioFileURL?.pathExtension.lowercased(),
              ["mp3", "wav", "flac", "aac", "alac", "aiff", "aif", "m4a"].contains(ext) else { return nil }
        return ext == "aif" ? "AIFF" : ext.uppercased()
    }
    @ObservationIgnored var preparedEntry: UUID? {
        didSet {
            preparedResourceMetadata = nil
            if let entry = preparedEntry, isAutoMixEnabled,
               let song = occurrences.first(where: { $0.id == entry })?.song {
                probePreparedTrackSingAlongAvailabilityIfNeeded(for: song.id)
            }
        }
    }
    @ObservationIgnored var preparedResourceMetadata: (url: URL, quality: String?, isDownloaded: Bool, isSingAlong: Bool)?
    @ObservationIgnored var configuringAudio = false
    @ObservationIgnored var lastSavedPlaybackTime = Date.distantPast
    @ObservationIgnored private(set) var resourceResolver: (any PlaybackResourceResolving)?

    private(set) var isSingAlongEnabled = false
    private(set) var singAlongVocalLevel: Double = PlayerSingAlong.defaultVocalLevel
    private(set) var isLoadingSingAlong = false
    private(set) var singAlongAvailableTrackIDs: Set<String> = []
    private(set) var singAlongUnavailableTrackIDs: Set<String> = []

    @ObservationIgnored private(set) var singAlongPresenter: (any PlaybackSingAlongPresenting)?
    @ObservationIgnored private var singAlongProbeTask: Task<Void, Never>?
    @ObservationIgnored private var singAlongProbingTrackID: String?
    @ObservationIgnored private var singAlongPreparedProbeTask: Task<Void, Never>?
    @ObservationIgnored private var singAlongPreparedProbingTrackID: String?

    func configureServices(
        offlineSongs: (any PlaybackOfflineSongProviding)?,
        continuation: (any PlaybackContinuationProviding)?,
        reporting: (any PlaybackReportingObserving)?
    ) {
        offlineSongProvider = offlineSongs
        continuationProvider = continuation
        reportingObserver = reporting
        if offlineSongs != nil {
            reconcileOfflineAvailability()
        }
    }

    func configureContinuation(_ provider: (any PlaybackContinuationProviding)?) {
        continuationProvider = provider
    }

    func configureReporting(_ observer: (any PlaybackReportingObserving)?) {
        reportingObserver = observer
    }

    func configureFavorites(_ service: (any PlaybackFavoriteServing)?) {
        favoriteService = service
        refreshRemoteFavoriteState()
    }

    func configureSingAlongPresentation(_ presenter: (any PlaybackSingAlongPresenting)?) {
        singAlongPresenter = presenter
    }

    func setWidgetStateObserver(_ observer: (any PlaybackWidgetStateObserving)?) {
        widgetStateObserver = observer
    }

    func isSingAlongAvailable(for trackID: String) -> Bool {
        singAlongAvailableTrackIDs.contains(trackID)
    }

    func markSingAlongAvailability(trackID: String, available: Bool) {
        let changed: Bool
        if available {
            let removed = singAlongUnavailableTrackIDs.remove(trackID) != nil
            let inserted = singAlongAvailableTrackIDs.insert(trackID).inserted
            changed = removed || inserted
        } else {
            let removed = singAlongAvailableTrackIDs.remove(trackID) != nil
            let inserted = singAlongUnavailableTrackIDs.insert(trackID).inserted
            changed = removed || inserted
        }
        let matchesActive = (hasCurrent && current.id == trackID)
            || activeAutoMixDestination.map { occurrences[$0.index].song.id == trackID } == true
        if changed, matchesActive {
            singAlongPresenter?.notifySingAlongAvailabilityChanged()
        }
    }

    func setSingAlongEnabledState(_ enabled: Bool) {
        isSingAlongEnabled = enabled
    }

    func setSingAlongVocalLevelState(_ level: Double) {
        let clamped = level.isFinite ? min(max(level, 0), 1) : PlayerSingAlong.defaultVocalLevel
        singAlongVocalLevel = clamped
    }

    func setLoadingSingAlong(_ loading: Bool) {
        isLoadingSingAlong = loading
    }

    func clearSingAlongStateOnAccountChange() {
        singAlongProbeTask?.cancel()
        singAlongProbeTask = nil
        singAlongProbingTrackID = nil
        singAlongPreparedProbeTask?.cancel()
        singAlongPreparedProbeTask = nil
        singAlongPreparedProbingTrackID = nil
        singAlongAvailableTrackIDs.removeAll()
        singAlongUnavailableTrackIDs.removeAll()
        isLoadingSingAlong = false
        if isSingAlongEnabled {
            isSingAlongEnabled = false
            singAlongPresenter?.syncSingAlongState(isEnabled: false, vocalLevel: singAlongVocalLevel)
        }
        singAlongPresenter?.notifySingAlongAvailabilityChanged()
    }

    func probePreparedTrackSingAlongAvailabilityIfNeeded(for trackID: String) {
        guard let resolver = resourceResolver, resolver.supportsSingAlong else { return }
        if singAlongAvailableTrackIDs.contains(trackID) || singAlongUnavailableTrackIDs.contains(trackID) {
            return
        }
        if singAlongPreparedProbingTrackID == trackID, singAlongPreparedProbeTask != nil {
            return
        }
        singAlongPreparedProbeTask?.cancel()
        singAlongPreparedProbingTrackID = trackID
        let owner = resolvedOnlineOwnerID
        singAlongPreparedProbeTask = Task { @MainActor [weak self] in
            let result = await resolver.probeSingAlongAvailability(for: trackID)
            guard !Task.isCancelled, let self, self.singAlongPreparedProbingTrackID == trackID else { return }
            self.singAlongPreparedProbeTask = nil
            self.singAlongPreparedProbingTrackID = nil
            guard self.resolvedOnlineOwnerID == owner else { return }
            guard let result else { return }
            self.markSingAlongAvailability(trackID: trackID, available: result)
        }
    }

    func probeCurrentTrackSingAlongAvailabilityIfNeeded() {
        guard hasCurrent, let resolver = resourceResolver, resolver.supportsSingAlong else { return }
        let trackID = current.id
        if singAlongAvailableTrackIDs.contains(trackID) || singAlongUnavailableTrackIDs.contains(trackID) {
            return
        }
        if singAlongProbingTrackID == trackID, singAlongProbeTask != nil {
            return
        }
        singAlongProbeTask?.cancel()
        singAlongProbingTrackID = trackID
        let owner = resolvedOnlineOwnerID
        singAlongProbeTask = Task { @MainActor [weak self] in
            let result = await resolver.probeSingAlongAvailability(for: trackID)
            guard !Task.isCancelled, let self, self.singAlongProbingTrackID == trackID else { return }
            self.singAlongProbeTask = nil
            self.singAlongProbingTrackID = nil
            guard self.resolvedOnlineOwnerID == owner else { return }
            guard let result else { return }
            self.markSingAlongAvailability(trackID: trackID, available: result)
        }
    }
    @ObservationIgnored private(set) var offlineSongProvider: (any PlaybackOfflineSongProviding)?
    var offlineSongIDs: Set<String> = []
    @ObservationIgnored var resourceTask: Task<Void, Never>?

    func setResourceResolver(_ resolver: (any PlaybackResourceResolving)?) {
        resourceResolver = resolver
    }

    func setOfflineSongProvider(_ provider: (any PlaybackOfflineSongProviding)?) {
        offlineSongProvider = provider
    }

    struct PreloadTarget: Equatable {
        let entry: UUID
        let songID: String
        let needsNetwork: Bool
    }

    @ObservationIgnored var requestedNext: PreloadTarget?
    @ObservationIgnored var nextResourceTask: Task<Void, Never>?
    @ObservationIgnored var resourceRevision = UUID()
    var resolvingResource = false
    var retryingPlayback = false
    @ObservationIgnored var playbackRetryTask: Task<Void, Never>?
    @ObservationIgnored var playbackRetryCount = 0
    @ObservationIgnored var playbackRetryConfirmedAt: TimeInterval?
    @ObservationIgnored var playbackRetryConfirmedElapsed: Double?
    @ObservationIgnored let playbackRetryDelays: [Duration]
    @ObservationIgnored let playbackRetryStabilityDuration: TimeInterval
    var actualQuality: String?
    @ObservationIgnored var persistenceURL: URL?
    @ObservationIgnored let queuePersistence = PlaybackQueuePersistence()
    @ObservationIgnored let persistenceQueue = BackgroundTaskPersistenceQueue()
    @ObservationIgnored var queuePersistenceDebounceTask: Task<Void, Never>?
    @ObservationIgnored var updatingTime = false
    var errorMessage: String?
    var queuePersistenceError: String?
    var unavailableIDs: Set<String> = []
    @ObservationIgnored var hasResolvedOnlineIdentity = false {
        didSet { cachedQueueContent = nil }
    }
    var resolvedOnlineOwnerID: String?
    @ObservationIgnored var queueRestorationFailed = false
    @ObservationIgnored var pendingRestoredSongs: [String: PlaybackSongSnapshot] = [:] {
        didSet { cachedQueueContent = nil }
    }
    @ObservationIgnored var cachedQueueContent: (revision: UInt64, id: UUID, entries: [UUID], ids: [String], songs: [PlaybackSongSnapshot])?
    @ObservationIgnored var artworkQueueIndex: (revision: UInt64, indices: [String: [Int]])?

    struct SavedQueue: Codable, Sendable {
        var snapshotID: UUID? = nil
        var ids: [String]
        var index: Int
        var elapsed: Double
        var repeatMode: RepeatMode
        var shuffled: Bool
        var source: String?
        var sourceOwnerID: String? = nil
        var sourceIsLocal: Bool? = nil
        var entryIDs: [UUID]? = nil
        var originalOrder: [UUID]? = nil
        var userQueuedIDs: Set<UUID>? = nil
        var suspendedCount: Int? = nil
        var hasRecommendationBatch: Bool? = nil
        var recommendedEntries: Set<UUID>? = nil
        var crossfadeEnabled: Bool? = nil
        var songs: [PlaybackSongSnapshot]? = nil
        var continuation: PlaybackQueueContinuation? = nil
    }

    @ObservationIgnored private(set) var favoriteService: (any PlaybackFavoriteServing)?
    @ObservationIgnored private(set) weak var widgetStateObserver: (any PlaybackWidgetStateObserving)?
}

extension NowPlayingModel: FrontAMTrackPlayback {
    var currentSongID: String? { hasCurrent ? current.id : nil }
    var playbackSourceTitle: String? { sourceTitle }
    var playbackSpectrum: (any FrontAMSpectrumSource)? { spectrumAnalyzer }
}
