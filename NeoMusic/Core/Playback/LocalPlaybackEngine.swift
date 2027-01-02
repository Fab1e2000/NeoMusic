import AVFoundation
import Observation

extension Notification.Name {
    static let neomusicLocalAudioFilesInvalidated = Notification.Name("NeoMusic.localAudioFilesInvalidated")
}

enum PlaybackChannelMix: Equatable, Sendable {
    case standard
    case fourChannelSingAlong(initialVocalLevel: Float)
}

struct PlaybackResource: Sendable {
    let url: URL
    var expiresAt: Date? = nil
    var quality: String? = nil
    var songID: String? = nil
    var entryID: UUID? = nil
    var autoMixSource: AutoMixRemoteSource? = nil
    var streamCache: OnlineStreamCachePlan? = nil
    var prefersGaplessTransition: Bool = false
    var disablesAutoMix: Bool = false
    var isDownloaded: Bool = false
    var channelMix: PlaybackChannelMix = .standard
    var fileExtension: String? = nil

    var isSingAlong: Bool {
        if case .fourChannelSingAlong = channelMix { return true }
        return false
    }

    var isValid: Bool { expiresAt.map { $0 > Date() } ?? true }
}

@MainActor @Observable final class LocalPlaybackEngine {
    private(set) var isPlaying = false
    private(set) var isActivating = false
    private(set) var isLoading = false
    private(set) var isStreamingNetwork = false
    private(set) var duration: Double = 0
    private(set) var error: String?
    private(set) var isCrossfading = false
    private(set) var timelineAnchor: PlaybackTimelineAnchor = .zero

    var elapsed: Double {
        timelineAnchor.elapsed()
    }

    private(set) var autoMixStatus: String?
    private(set) var autoMixHandoff: AutoMixHandoff?
    var autoMixThreshold: AutoMixThreshold = .standard {
        didSet {
            guard autoMixThreshold != oldValue else { return }
            let value = autoMixThreshold
            enqueueBackend { $0.setAutoMixThreshold(value) }
        }
    }

    var autoMixEnabled = false {
        didSet {
            guard autoMixEnabled != oldValue else { return }
            let enabled = autoMixEnabled
            autoMixHandoff = nil
            let seq = nextSequence()
            enqueueBackend { $0.setAutoMixEnabled(enabled, sequence: seq) }
        }
    }

    nonisolated static let defaultCrossfadeDuration: Double = 4
    nonisolated static let crossfadeDurationRange: ClosedRange<Double> = 1...12

    nonisolated static func clampedCrossfadeDuration(_ value: Double) -> Double {
        guard value.isFinite else { return defaultCrossfadeDuration }
        return min(max(value.rounded(), crossfadeDurationRange.lowerBound), crossfadeDurationRange.upperBound)
    }

    var crossfadeEnabled = false {
        didSet {
            guard oldValue != crossfadeEnabled else { return }
            if !crossfadeEnabled { isCrossfading = false }
            let enabled = crossfadeEnabled
            let seq = commandSequence
            enqueueBackend { backend in
                backend.setCrossfadeEnabled(enabled, sequence: seq)
            }
        }
    }

    var crossfadeDuration: Double = LocalPlaybackEngine.defaultCrossfadeDuration {
        didSet {
            let clamped = Self.clampedCrossfadeDuration(crossfadeDuration)
            if crossfadeDuration != clamped {
                crossfadeDuration = clamped
                return
            }
            guard oldValue != clamped else { return }
            let seq = commandSequence
            enqueueBackend { backend in
                backend.setCrossfadeDuration(clamped, sequence: seq)
            }
        }
    }

    /// 实时调节跟唱人声音量（0...1），不递增打断型序号、不清空待执行 Seek。
    func setSingAlongVocalLevel(_ level: Float) {
        let clamped = level.isFinite ? min(max(level, 0), 1) : 1.0
        vocalCommandSequence &+= 1
        let seq = vocalCommandSequence
        let backend = self.backend
        Task { @PlaybackAudioActor in
            backend.setSingAlongVocalLevel(clamped, vocalSequence: seq)
        }
    }

    /// 关闭跟唱时立刻在当前 4 声道流恢复 100% 原唱人声，不覆盖后续跟唱默认/记忆值。
    func restoreFullVocalOnActiveStream() {
        vocalCommandSequence &+= 1
        let seq = vocalCommandSequence
        let backend = self.backend
        Task { @PlaybackAudioActor in
            backend.restoreFullVocalOnActiveStream(vocalSequence: seq)
        }
    }

    @ObservationIgnored private let backend: PlaybackAudioBackend
    // Only adjacent seeks may share a queue slot. Other commands seal the
    // preceding slot so a later drag cannot move ahead of a pause or handoff.
    @MainActor private final class PendingSeek {
        let generation: Int
        var target: Double
        var sequence: UInt64

        init(generation: Int, target: Double, sequence: UInt64) {
            self.generation = generation
            self.target = target
            self.sequence = sequence
        }
    }
    @ObservationIgnored private var pendingSeek: PendingSeek?
    @ObservationIgnored private var backendReadyTask: Task<Void, Never>?
    @ObservationIgnored private var notifications: [NSObjectProtocol] = []
    @ObservationIgnored private let activateSession: @Sendable () async throws -> Bool
    @ObservationIgnored private let usesDefaultSessionActivation: Bool
    @ObservationIgnored private(set) var activation: Task<Void, Never>?
    @ObservationIgnored private var playRequested = false
    @ObservationIgnored private(set) var isPlaybackConfirmed = false
    @ObservationIgnored private(set) var canPreloadNetwork = false
    @ObservationIgnored private var reportsActivationFailure = true
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var commandSequence: UInt64 = 0
    @ObservationIgnored private var transportSequence: UInt64 = 0
    @ObservationIgnored private var hasLoadedItem = false
    @ObservationIgnored private var preparedResource: PlaybackResource?
    @ObservationIgnored private var preparationSequence: UInt64 = 0
    @ObservationIgnored private var resumeAfterInterruption = false
    @ObservationIgnored private var interrupted = false
    @ObservationIgnored private var awaitingClockCatchUp = false
    @ObservationIgnored private var catchUpResumeTask: Task<Void, Never>?
    @ObservationIgnored private var routeSwitchResyncTask: Task<Void, Never>?
    @ObservationIgnored private var vocalCommandSequence: UInt64 = 0
    @ObservationIgnored var onAdvanced: ((AutoMixHandoff?) -> Void)?
    @ObservationIgnored var onAdvancedResource: ((PlaybackResource?, AutoMixHandoff?, Double) -> Void)?
    @ObservationIgnored var onFinished: (() -> Void)?
    @ObservationIgnored var onStateChange: (() -> Void)?
    @ObservationIgnored var onTimeChange: (() -> Void)?
    enum SeekSource: String, Sendable { case interaction, remote, previous, load, restore, resource }

    private struct WeakEngineRef {
        weak var engine: LocalPlaybackEngine?
    }
    private static var activeEngines: [WeakEngineRef] = []

    private static func registerEngine(_ engine: LocalPlaybackEngine) {
        activeEngines.removeAll { $0.engine == nil || $0.engine === engine }
        activeEngines.append(WeakEngineRef(engine: engine))
    }

    private static func unregisterEngine(_ engine: LocalPlaybackEngine) {
        activeEngines.removeAll { $0.engine == nil || $0.engine === engine }
    }

    private static func hasProtectedPlaybackSession() -> Bool {
        activeEngines.removeAll { $0.engine == nil }
        return activeEngines.contains {
            guard let engine = $0.engine else { return false }
            return engine.playRequested || engine.isPlaying || engine.isActivating || engine.resumeAfterInterruption
        }
    }

    init(backend: PlaybackAudioBackend = PlaybackAudioBackend(), activateSession: (@Sendable () async throws -> Bool)? = nil) {
        self.usesDefaultSessionActivation = activateSession == nil
        self.activateSession = activateSession ?? LocalPlaybackEngine.activateAudioSession
        self.backend = backend
        Self.registerEngine(self)
        self.backendReadyTask = Task { @PlaybackAudioActor [weak self, backend] in
            backend.bootstrap(
                onSnapshot: { [weak self] snapshot in
                    Task { @MainActor [weak self] in
                        self?.apply(snapshot: snapshot)
                    }
                },
                onAdvanced: { [weak self] previousGeneration, nextGeneration, snapshot in
                    Task { @MainActor [weak self] in
                        self?.handleBackendAdvanced(previousGeneration: previousGeneration, nextGeneration: nextGeneration, snapshot: snapshot)
                    }
                },
                onFinished: { [weak self] backendGeneration, snapshot in
                    Task { @MainActor [weak self] in
                        self?.handleBackendFinished(backendGeneration: backendGeneration, snapshot: snapshot)
                    }
                }
            )
        }

        let session = AVAudioSession.sharedInstance()
        if #available(iOS 27.0, *) {
            notifications.append(NotificationCenter.default.addObserver(forName: AVAudioSession.didBecomeInactiveNotification, object: session, queue: .main) { [weak self] note in
                guard let context = note.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext,
                      context.source == .system else { return }
                MainActor.assumeIsolated {
                    self?.handleInterruption(began: true)
                }
            })
            notifications.append(NotificationCenter.default.addObserver(forName: AVAudioSession.resumptionRecommendationNotification, object: session, queue: .main) { [weak self] note in
                guard let context = note.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext else { return }
                MainActor.assumeIsolated {
                    self?.handleInterruption(began: false, shouldResume: context.recommendation == .shouldResume)
                }
            })
        } else {
            notifications.append(NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
                guard let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
                let options = AVAudioSession.InterruptionOptions(
                    rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                )
                MainActor.assumeIsolated {
                    switch type {
                    case .began:
                        self?.handleInterruption(began: true)
                    case .ended:
                        self?.handleInterruption(began: false, shouldResume: options.contains(.shouldResume))
                    @unknown default:
                        break
                    }
                }
            })
        }
        notifications.append(NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self, weak backend] note in
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
            let currentRouteOutputs = AVAudioSession.sharedInstance().currentRoute.outputs
            let outputs = currentRouteOutputs.map { $0.portType.rawValue }.joined(separator: ",")
            AppLogger.playback.notice("route.change reason=\(reason) outputs=\(outputs, privacy: .public)")
            guard reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else {
                let previousOutputs = (note.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription)?
                    .outputs.map { "\($0.portType.rawValue):\($0.uid)" } ?? []
                let currentOutputs = currentRouteOutputs.map { "\($0.portType.rawValue):\($0.uid)" }
                let outputPortChanged = !previousOutputs.isEmpty && previousOutputs != currentOutputs
                let isExplicitDeviceSwitch = reason == AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue
                    || reason == AVAudioSession.RouteChangeReason.override.rawValue
                if outputPortChanged || isExplicitDeviceSwitch {
                    // Speaker <-> Headphones switch: freeze lyric extrapolation immediately on MainActor
                    // so the highlight never races ahead while hardware output re-initializes.
                    Task { @MainActor [weak self] in
                        self?.holdClockForRouteSwitch()
                    }
                }
                return
            }
            PlaybackAudioSessionCoordinator.invalidatePlaybackSession()
            backend?.suppressPlaybackForUnavailableRoute()
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.pause()
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.pause()
                }
            }
        })
        notifications.append(NotificationCenter.default.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleMediaServicesWereReset()
            }
        })
        notifications.append(NotificationCenter.default.addObserver(forName: .neomusicLocalAudioFilesInvalidated, object: nil, queue: .main) { [weak self] note in
            guard let urls = note.object as? [URL] else { return }
            MainActor.assumeIsolated {
                self?.invalidateLocalFiles(urls)
            }
        })
    }

    private func nextSequence() -> UInt64 {
        commandSequence &+= 1
        return commandSequence
    }

    private func nextTransportSequence() -> UInt64 {
        let seq = nextSequence()
        transportSequence = seq
        return seq
    }

    private func enqueueBackend(_ operation: @escaping @PlaybackAudioActor @Sendable (PlaybackAudioBackend) -> Void) {
        pendingSeek = nil
        let previous = backendReadyTask
        let backend = self.backend
        backendReadyTask = Task { @PlaybackAudioActor in
            await previous?.value
            operation(backend)
        }
    }

    private func holdClockForRouteSwitch(resyncDelay: Duration = .milliseconds(250)) {
        guard hasLoadedItem, isPlaying, !isLoading, error == nil else { return }
        cancelCatchUpResume()
        cancelRouteSwitchResync()
        let held = timelineAnchor.elapsed()
        awaitingClockCatchUp = true
        updateAnchor(baseElapsed: held, rate: 0, duration: duration)
        onTimeChange?()
        scheduleRouteSwitchResync(generation: generation, delay: resyncDelay)
    }

    func holdClockForRouteSwitchForTesting(resyncDelay: Duration = .milliseconds(120)) {
        holdClockForRouteSwitch(resyncDelay: resyncDelay)
    }

    private func cancelRouteSwitchResync() {
        routeSwitchResyncTask?.cancel()
        routeSwitchResyncTask = nil
    }

    private func scheduleRouteSwitchResync(generation: Int, delay: Duration) {
        cancelRouteSwitchResync()
        let backend = self.backend
        routeSwitchResyncTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled,
                  self.generation == generation,
                  self.awaitingClockCatchUp,
                  self.catchUpResumeTask == nil,
                  self.playRequested, self.isPlaying, !self.isLoading, self.error == nil else { return }
            self.routeSwitchResyncTask = nil
            Task { @PlaybackAudioActor in
                backend.publishTransportSnapshot(generation: generation)
            }
        }
    }

    private func cancelCatchUpResume() {
        catchUpResumeTask?.cancel()
        catchUpResumeTask = nil
    }

    private func scheduleCatchUpResume(heldElapsed: Double, audioNow: Double, rate: Double, generation: Int) {
        cancelCatchUpResume()
        cancelRouteSwitchResync()
        guard rate > 0, heldElapsed > audioNow else { return }
        let waitSeconds = min(2.0, max(0.015, (heldElapsed - audioNow) / rate))
        catchUpResumeTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(Int((waitSeconds * 1000).rounded())))
            } catch {
                return
            }
            guard let self, !Task.isCancelled,
                  self.generation == generation,
                  self.awaitingClockCatchUp,
                  self.playRequested, self.isPlaying, !self.isLoading, self.error == nil else { return }
            self.catchUpResumeTask = nil
            self.awaitingClockCatchUp = false
            AppLogger.playback.notice("clock.catchup.resume position=\(heldElapsed) prev=\(audioNow) ms=\(waitSeconds * 1000) rate=\(rate)")
            self.updateAnchor(baseElapsed: heldElapsed, rate: rate, duration: self.duration)
            self.onTimeChange?()
        }
    }

    private func updateAnchor(baseElapsed: Double, rate: Double, duration: Double? = nil, hostTimestamp: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let resolvedDuration = duration ?? self.duration
        if resolvedDuration != self.duration {
            self.duration = resolvedDuration
        }
        let next = PlaybackTimelineAnchor(
            baseElapsed: max(0, baseElapsed),
            hostTimestamp: hostTimestamp,
            rate: rate,
            duration: resolvedDuration
        )
        if next != timelineAnchor {
            timelineAnchor = next
        }
    }

    private func apply(snapshot: PlaybackBackendSnapshot) {
        guard snapshot.generation == generation else { return }
        if snapshot.sequence < commandSequence { return }

        let previousDuration = duration
        let previouslyConfirmed = isPlaybackConfirmed
        let previousLoading = isLoading
        let previousCrossfading = isCrossfading
        let previousAutoMixHandoff = autoMixHandoff
        let previousError = error

        isLoading = snapshot.isLoading
        isStreamingNetwork = snapshot.isStreamingNetwork
        canPreloadNetwork = snapshot.canPreloadNetwork
        if let failed = snapshot.failedNextURL, preparedResource?.url == failed {
            preparedResource = nil
        }
        isCrossfading = snapshot.isCrossfading
        autoMixStatus = snapshot.autoMixStatus
        autoMixHandoff = isPlaying && autoMixEnabled ? snapshot.autoMixHandoff : nil
        if let newDuration = snapshot.duration, newDuration.isFinite {
            duration = max(0, newDuration)
        }
        if let failure = snapshot.error {
            error = failure
            isPlaying = false
            playRequested = false
            cancelActivation()
        }
        let rawElapsed = snapshot.elapsed ?? timelineAnchor.elapsed(at: snapshot.hostTimestamp)
        let rate: Double = playRequested && isPlaying && !isLoading && error == nil ? snapshot.playbackRate : 0
        isPlaybackConfirmed = rate > 0
        let predicted = timelineAnchor.elapsed(at: snapshot.hostTimestamp)
        let diffMs = (rawElapsed - predicted) * 1000
        if !previousLoading, !isLoading, playRequested, isPlaying,
           (diffMs > 250 || diffMs < -2000 || (!awaitingClockCatchUp && diffMs < -20)) {
            AppLogger.playback.notice("clock.jump prev=\(predicted) next=\(rawElapsed) diff_ms=\(diffMs) seq=\(snapshot.sequence) rate=\(rate) catchup=\(self.awaitingClockCatchUp)")
        }

        var resolvedElapsed: Double
        var effectiveRate = rate
        var anchorTimestamp = snapshot.hostTimestamp
        let now = ProcessInfo.processInfo.systemUptime
        let allowCatchUpHold = playRequested && isPlaying && !previousLoading && !isLoading && error == nil
        if awaitingClockCatchUp && allowCatchUpHold {
            let held = timelineAnchor.baseElapsed
            if rawElapsed >= held {
                cancelCatchUpResume()
                resolvedElapsed = rawElapsed
                if rate > 0 {
                    cancelRouteSwitchResync()
                    awaitingClockCatchUp = false
                }
            } else if held - rawElapsed > 2.0 {
                cancelCatchUpResume()
                cancelRouteSwitchResync()
                awaitingClockCatchUp = false
                resolvedElapsed = rawElapsed
            } else if rate > 0 {
                let audioNow = rawElapsed + max(0, now - snapshot.hostTimestamp) * rate
                if audioNow >= held {
                    cancelCatchUpResume()
                    cancelRouteSwitchResync()
                    awaitingClockCatchUp = false
                    resolvedElapsed = duration > 0 ? min(audioNow, duration) : audioNow
                    anchorTimestamp = now
                } else {
                    // Keep the word highlight rock-steady until audio catches back up,
                    // then resume automatically instead of waiting for the 5s backend heartbeat.
                    resolvedElapsed = held
                    effectiveRate = 0
                    scheduleCatchUpResume(heldElapsed: held, audioNow: audioNow, rate: rate, generation: generation)
                }
            } else {
                cancelCatchUpResume()
                resolvedElapsed = held
                effectiveRate = 0
            }
        } else if allowCatchUpHold, timelineAnchor.rate > 0, rawElapsed < predicted,
                  (predicted - rawElapsed) > 0.04, (predicted - rawElapsed) <= 1.0 {
            let audioNow = rate > 0 ? rawElapsed + max(0, now - snapshot.hostTimestamp) * rate : rawElapsed
            if rate > 0, audioNow >= predicted {
                cancelCatchUpResume()
                cancelRouteSwitchResync()
                awaitingClockCatchUp = false
                resolvedElapsed = duration > 0 ? min(audioNow, duration) : audioNow
                anchorTimestamp = now
            } else {
                // Sudden backward clock dip during continuous playback (e.g., Speaker <-> Bluetooth switch):
                // hold steady at the current presented position instead of snapping the highlight backward.
                awaitingClockCatchUp = true
                resolvedElapsed = predicted
                effectiveRate = 0
                if rate > 0 {
                    scheduleCatchUpResume(heldElapsed: predicted, audioNow: audioNow, rate: rate, generation: generation)
                } else {
                    cancelCatchUpResume()
                }
            }
        } else {
            cancelCatchUpResume()
            cancelRouteSwitchResync()
            awaitingClockCatchUp = false
            resolvedElapsed = if rate == 0, !previousLoading, !isLoading,
                                 timelineAnchor.rate == 0,
                                 abs(rawElapsed - timelineAnchor.baseElapsed) < 0.05 {
                timelineAnchor.baseElapsed
            } else {
                rawElapsed
            }
        }
        updateAnchor(
            baseElapsed: resolvedElapsed,
            rate: effectiveRate,
            duration: duration,
            hostTimestamp: anchorTimestamp
        )

        let autoMixHandoffChanged = (previousAutoMixHandoff == nil) != (autoMixHandoff == nil)
            || previousAutoMixHandoff?.startedAt != autoMixHandoff?.startedAt
        if previousDuration != duration || previousLoading != isLoading || previousCrossfading != isCrossfading
            || previouslyConfirmed != isPlaybackConfirmed || autoMixHandoffChanged || previousError != error {
            onStateChange?()
        } else {
            onTimeChange?()
        }
    }

    func setAutoMixHandoffForTesting(_ handoff: AutoMixHandoff?) {
        autoMixHandoff = handoff
        onStateChange?()
    }

    var currentGenerationForTesting: Int { generation }

    func applySnapshotForTesting(_ snapshot: PlaybackBackendSnapshot) {
        apply(snapshot: snapshot)
    }

    private func handleBackendAdvanced(previousGeneration: Int, nextGeneration: Int, snapshot: PlaybackBackendSnapshot) {
        guard previousGeneration == generation else { return }
        generation = nextGeneration
        autoMixHandoff = nil
        cancelCatchUpResume()
        cancelRouteSwitchResync()
        awaitingClockCatchUp = false
        if snapshot.sequence < preparationSequence {
            let shouldAdvance = playRequested
            stop()
            if shouldAdvance { onFinished?() }
            return
        }
        preparedResource = nil
        canPreloadNetwork = snapshot.canPreloadNetwork
        isCrossfading = false
        isLoading = snapshot.isLoading
        isStreamingNetwork = snapshot.isStreamingNetwork
        duration = snapshot.duration ?? 0
        if let failure = snapshot.error, snapshot.sequence >= commandSequence {
            error = failure
            isPlaying = false
            playRequested = false
        }
        let resolvedElapsed = snapshot.elapsed ?? 0
        let rate = snapshot.sequence >= commandSequence && playRequested && isPlaying && !isLoading && error == nil ? snapshot.playbackRate : 0
        isPlaybackConfirmed = rate > 0
        let handoff = rate > 0 && autoMixEnabled ? snapshot.autoMixHandoff : nil
        let outgoingElapsed = timelineAnchor.elapsed(at: snapshot.hostTimestamp)
        updateAnchor(baseElapsed: resolvedElapsed, rate: rate, duration: duration, hostTimestamp: snapshot.hostTimestamp)
        let transportSequenceBeforeAdvance = transportSequence
        onAdvancedResource?(snapshot.advancedResource, handoff, outgoingElapsed)
        onAdvanced?(handoff)
        if snapshot.promotedAlreadyEnded {
            if generation == nextGeneration, playRequested, transportSequence == transportSequenceBeforeAdvance {
                completeFinishedPlayback(snapshot: snapshot)
            }
            return
        }
        if snapshot.sequence < commandSequence {
            enqueueBackend { $0.publishTransportSnapshot(generation: nextGeneration) }
        }
    }

    private func handleBackendFinished(backendGeneration: Int, snapshot: PlaybackBackendSnapshot) {
        guard backendGeneration == generation, snapshot.sequence >= transportSequence, playRequested else { return }
        completeFinishedPlayback(snapshot: snapshot)
    }

    private func completeFinishedPlayback(snapshot: PlaybackBackendSnapshot) {
        let hadPreparedResource = preparedResource != nil
        autoMixHandoff = nil
        cancelCatchUpResume()
        cancelRouteSwitchResync()
        awaitingClockCatchUp = false
        preparedResource = nil
        canPreloadNetwork = false
        resumeAfterInterruption = false
        playRequested = false
        cancelActivation()
        isPlaying = false
        isPlaybackConfirmed = false
        isCrossfading = false
        isLoading = false
        if let newDuration = snapshot.duration, newDuration.isFinite {
            duration = max(0, newDuration)
        }
        let finalElapsed = snapshot.elapsed ?? duration
        updateAnchor(baseElapsed: finalElapsed, rate: 0, duration: duration, hostTimestamp: snapshot.hostTimestamp)
        if hadPreparedResource {
            let gen = generation
            let seq = nextSequence()
            enqueueBackend { $0.prepareNext(resource: nil, generation: gen, sequence: seq) }
        }
        onStateChange?()
        onFinished?()
    }

    var spectrumAnalyzer: ThreadSafeSpectrumAnalyzer { backend.graph.analyzer }

    func spectrumLevels() -> [Float] {
        guard isPlaying, !isLoading, error == nil else { return Array(repeating: 0, count: 5) }
        return backend.graph.spectrumLevels()
    }

    func load(url: URL, nextURL: URL? = nil, songID: String? = nil, nextSongID: String? = nil,
              entryID: UUID? = nil, nextEntryID: UUID? = nil, nextPrefersGaplessTransition: Bool = false,
              nextDisablesAutoMix: Bool = false,
              position: Double = 0, autoplay: Bool = false) {
        load(resource: PlaybackResource(url: url, songID: songID, entryID: entryID),
             next: nextURL.map {
                 PlaybackResource(url: $0, songID: nextSongID, entryID: nextEntryID,
                                  prefersGaplessTransition: nextPrefersGaplessTransition,
                                  disablesAutoMix: nextDisablesAutoMix)
             }, position: position, autoplay: autoplay)
    }

    func load(resource: PlaybackResource, next: PlaybackResource? = nil, position: Double = 0, autoplay: Bool = false) {
        let url = resource.url
        stop()
        guard !url.isFileURL || FileManager.default.fileExists(atPath: url.path) else {
            AppLogger.playback.error("engine.load.missing_local_file")
            error = "音乐文件不可用"
            return
        }
        hasLoadedItem = true
        let startPosition = max(0, position)
        isStreamingNetwork = !url.isFileURL
        isLoading = true
        preparedResource = next
        updateAnchor(baseElapsed: startPosition, rate: 0, duration: 0)
        let gen = generation
        let seq = nextTransportSequence()
        enqueueBackend { backend in
            backend.load(resource: resource, next: next, position: startPosition, generation: gen, sequence: seq)
        }
        if autoplay { play() }
    }

    func prepareNext(url: URL?, expiresAt: Date? = nil, songID: String? = nil, entryID: UUID? = nil,
                     prefersGaplessTransition: Bool = false, disablesAutoMix: Bool = false) {
        prepareNext(resource: url.map {
            PlaybackResource(url: $0, expiresAt: expiresAt, songID: songID, entryID: entryID,
                             prefersGaplessTransition: prefersGaplessTransition,
                             disablesAutoMix: disablesAutoMix)
        })
    }

    func invalidateLocalFiles(_ urls: [URL]) {
        let paths = Set(urls.filter(\.isFileURL).map { $0.standardizedFileURL.path })
        guard !paths.isEmpty else { return }
        if let prepared = preparedResource, prepared.url.isFileURL,
           paths.contains(prepared.url.standardizedFileURL.path) {
            preparedResource = nil
            isCrossfading = false
            autoMixHandoff = nil
        }
        let seq = nextSequence()
        enqueueBackend { backend in
            backend.invalidateLocalFiles(paths, sequence: seq)
        }
    }

    func prepareNext(resource: PlaybackResource?) {
        isCrossfading = false
        autoMixHandoff = nil
        preparedResource = resource
        let gen = generation
        let seq = nextSequence()
        preparationSequence = seq
        enqueueBackend { backend in
            backend.prepareNext(resource: resource, generation: gen, sequence: seq)
        }
    }

    @discardableResult func advancePrepared() -> Bool {
        guard let resource = preparedResource, resource.isValid,
              !resource.url.isFileURL || FileManager.default.fileExists(atPath: resource.url.path) else {
            return false
        }
        let outgoingElapsed = timelineAnchor.elapsed()
        let continuing = playRequested
        let expectedGen = generation
        generation += 1
        autoMixHandoff = nil
        cancelCatchUpResume()
        cancelRouteSwitchResync()
        awaitingClockCatchUp = false
        isPlaybackConfirmed = false
        let nextGen = generation
        cancelActivation()
        preparedResource = nil
        isStreamingNetwork = !resource.url.isFileURL
        canPreloadNetwork = false
        isCrossfading = false
        isLoading = true
        duration = 0
        error = nil
        updateAnchor(baseElapsed: 0, rate: 0, duration: 0)
        let seq = nextTransportSequence()
        enqueueBackend { backend in
            if !backend.advancePrepared(expectedGeneration: expectedGen, nextGeneration: nextGen,
                                        shouldContinuePlaying: false, sequence: seq) {
                backend.load(resource: resource, next: nil, position: 0, generation: nextGen, sequence: seq)
            }
        }
        if continuing {
            isPlaying = false
            continuePlayback()
        }
        onAdvancedResource?(resource, nil, outgoingElapsed)
        onAdvanced?(nil)
        return true
    }

    func seek(to seconds: Double, source: SeekSource = .interaction) {
        guard seconds.isFinite, hasLoadedItem else { return }
        cancelCatchUpResume()
        cancelRouteSwitchResync()
        awaitingClockCatchUp = false
        let target = max(0, seconds)
        isCrossfading = false
        autoMixHandoff = nil
        isLoading = true
        updateAnchor(baseElapsed: target, rate: 0, duration: duration)
        let seq = nextTransportSequence()
        if let pendingSeek, pendingSeek.generation == generation {
            pendingSeek.target = target
            pendingSeek.sequence = seq
        } else {
            let seek = PendingSeek(generation: generation, target: target, sequence: seq)
            pendingSeek = seek
            let previous = backendReadyTask
            let backend = self.backend
            backendReadyTask = Task { @MainActor [weak self] in
                await previous?.value
                guard !Task.isCancelled else { return }
                if self?.pendingSeek === seek { self?.pendingSeek = nil }
                await backend.seek(to: seek.target, generation: seek.generation, sequence: seek.sequence)
            }
        }
        onStateChange?()
    }

    func activeResourceIsSingAlong() async -> Bool {
        await backend.currentResource?.isSingAlong == true
    }

    func replaceResource(url: URL, shouldResume: @escaping @MainActor () -> Bool) async throws {
        try await replaceResource(PlaybackResource(url: url), shouldResume: shouldResume)
    }

    func replaceResource(_ resource: PlaybackResource, onSwapped: @escaping @MainActor @Sendable () -> Void = {},
                         fadesTransition: Bool = false,
                         swapGate: PlaybackSwapGate? = nil,
                         shouldResume: @escaping @MainActor () -> Bool) async throws {
        try Task.checkCancellation()
        autoMixHandoff = nil
        let expectedGen = generation
        let nextGen = generation + 1
        let backend = self.backend

        let swappedHandler: @MainActor @Sendable (Double) -> Bool = { [weak self] position in
            guard let self, self.generation == expectedGen else { return false }
            let wantResume = self.playRequested && shouldResume()
            self.generation = nextGen
            onSwapped()
            if fadesTransition && wantResume {
                self.isStreamingNetwork = !resource.url.isFileURL
                self.isCrossfading = false
                self.isLoading = false
                self.isPlaying = true
                // Keep the outgoing clock until the timestamped post-swap snapshot arrives.
                // The main actor may run this callback well after the audio actor sampled position.
                self.onStateChange?()
                return true
            }
            self.isPlaybackConfirmed = false
            self.isStreamingNetwork = !resource.url.isFileURL
            self.cancelActivation()
            self.isCrossfading = false
            self.isLoading = true
            self.updateAnchor(baseElapsed: position, rate: 0, duration: self.duration)
            self.onStateChange?()
            if wantResume {
                self.isPlaying = false
                self.continuePlayback()
            } else {
                self.pause()
            }
            return wantResume && self.isPlaying
        }

        var transportRetryCount = 0
        while true {
            while true {
                try Task.checkCancellation()
                guard expectedGen == generation else { throw CancellationError() }
                let seqBeforeWait = commandSequence
                let previous = backendReadyTask
                await previous?.value
                try Task.checkCancellation()
                guard expectedGen == generation else { throw CancellationError() }
                if commandSequence == seqBeforeWait && pendingSeek == nil { break }
            }

            let fallbackElapsed = elapsed
            let seq = commandSequence
            pendingSeek = nil

            do {
                let finalSnapshot = try await backend.replaceResource(
                    resource: resource,
                    expectedGeneration: expectedGen,
                    nextGeneration: nextGen,
                    sequence: seq,
                    fallbackElapsed: fallbackElapsed,
                    fadesTransition: fadesTransition,
                    swapGate: swapGate,
                    onSwapped: swappedHandler
                )

                try Task.checkCancellation()
                if generation == nextGen {
                    apply(snapshot: finalSnapshot)
                }
                return
            } catch is CancellationError {
                try Task.checkCancellation()
                guard expectedGen == generation else { throw CancellationError() }
                let abortReason = await backend.lastReplacementAbortReason
                guard abortReason == .interruptedByTransport, transportRetryCount < 16 else {
                    throw CancellationError()
                }
                transportRetryCount += 1
            }
        }
    }

    func play() {
        reportsActivationFailure = true
        continuePlayback()
    }

    private func continuePlayback() {
        guard hasLoadedItem, error == nil else { return }
        playRequested = true
        if isPlaying {
            let gen = generation
            let seq = nextTransportSequence()
            enqueueBackend { backend in
                backend.play(generation: gen, sequence: seq)
            }
            onStateChange?()
            return
        }
        if usesDefaultSessionActivation, PlaybackAudioSessionCoordinator.canFastResumePlayback() {
            cancelActivation()
            isPlaying = true
            let gen = generation
            let seq = nextTransportSequence()
            enqueueBackend { backend in
                backend.play(generation: gen, sequence: seq)
            }
            onStateChange?()
            return
        }
        guard !isActivating else { return }
        let token = generation
        let activate = activateSession
        isActivating = true
        activation = Task { [weak self] in
            do {
                let activated = try await activate()
                guard !Task.isCancelled, let self, self.generation == token, self.playRequested else { return }
                self.isActivating = false
                guard activated else {
                    self.activation = nil
                    AppLogger.playback.error("engine.session.activation_declined")
                    self.activationDidFail()
                    return
                }
                self.isPlaying = true
                let seq = self.nextTransportSequence()
                self.enqueueBackend { backend in
                    backend.play(generation: token, sequence: seq)
                }
                let playCommand = self.backendReadyTask
                self.onStateChange?()
                await playCommand?.value
                let snapshot = await self.backend.waitForLocalPlaybackSnapshot(generation: token)
                guard !Task.isCancelled, self.generation == token, self.playRequested else { return }
                self.activation = nil
                if let snapshot { self.apply(snapshot: snapshot) }
            } catch {
                guard !Task.isCancelled, let self, self.generation == token, self.playRequested else { return }
                self.activation = nil
                self.isActivating = false
                AppLogger.failure(AppLogger.playback, "engine.session.activate", error: error)
                self.activationDidFail()
            }
        }
        onStateChange?()
    }

    private func activationDidFail() {
        PlaybackAudioSessionCoordinator.invalidatePlaybackSession()
        if reportsActivationFailure { error = "暂时无法播放，请稍后再试" }
        pause()
    }

    nonisolated static func prepareVolumeSessionIfNeeded(isPlaying: Bool) async {
        guard !isPlaying else { return }
        await PlaybackAudioSessionCoordinator.prepareVolumeSessionIfNeeded {
            await MainActor.run { LocalPlaybackEngine.hasProtectedPlaybackSession() }
        }
    }

    nonisolated private static func activateAudioSession() async throws -> Bool {
        try await PlaybackAudioSessionCoordinator.activatePlaybackSession()
    }

    func handleMediaServicesWereReset() {
        PlaybackAudioSessionCoordinator.invalidatePlaybackSession()
        AppLogger.playback.notice("engine.session.media_services_reset")
        let shouldResume = playRequested || isPlaying || isActivating
        let hadItem = hasLoadedItem
        let frozenElapsed = elapsed
        autoMixHandoff = nil
        cancelCatchUpResume()
        cancelRouteSwitchResync()
        awaitingClockCatchUp = false
        cancelActivation()
        isPlaying = false
        isPlaybackConfirmed = false
        isCrossfading = false
        if hadItem {
            isLoading = true
            updateAnchor(baseElapsed: frozenElapsed, rate: 0, duration: duration)
        }
        let seq = nextTransportSequence()
        enqueueBackend { backend in
            backend.rebuildAfterMediaServicesReset(sequence: seq)
        }
        if shouldResume, hadItem, error == nil {
            reportsActivationFailure = false
            continuePlayback()
        } else {
            playRequested = false
            Task {
                await PlaybackAudioSessionCoordinator.reconfigureAfterMediaServicesReset(
                    shouldConfigurePlayback: hadItem
                )
            }
            onStateChange?()
        }
    }

    private func cancelActivation() {
        activation?.cancel()
        activation = nil
        isActivating = false
    }

    func pause() {
        resumeAfterInterruption = false
        autoMixHandoff = nil
        cancelCatchUpResume()
        cancelRouteSwitchResync()
        awaitingClockCatchUp = false
        playRequested = false
        cancelActivation()
        let frozenElapsed = elapsed
        isPlaying = false
        isPlaybackConfirmed = false
        updateAnchor(baseElapsed: frozenElapsed, rate: 0, duration: duration)
        let gen = generation
        let seq = nextTransportSequence()
        enqueueBackend { backend in
            backend.pause(generation: gen, sequence: seq)
        }
        onStateChange?()
    }

    func handleInterruption(began: Bool, shouldResume: Bool = false) {
        if began {
            PlaybackAudioSessionCoordinator.invalidatePlaybackSession()
            autoMixHandoff = nil
            cancelCatchUpResume()
            awaitingClockCatchUp = false
            if !interrupted { resumeAfterInterruption = playRequested }
            interrupted = true
            playRequested = false
            cancelActivation()
            let frozenElapsed = elapsed
            isPlaying = false
            isPlaybackConfirmed = false
            updateAnchor(baseElapsed: frozenElapsed, rate: 0, duration: duration)
            let gen = generation
            let seq = nextTransportSequence()
            enqueueBackend { backend in
                backend.pause(generation: gen, sequence: seq, immediate: true)
            }
            onStateChange?()
        } else {
            let resume = interrupted && resumeAfterInterruption && shouldResume
            interrupted = false
            resumeAfterInterruption = false
            if resume {
                reportsActivationFailure = false
                continuePlayback()
            }
        }
    }

    func stop() {
        if pendingSeek != nil { backendReadyTask?.cancel() }
        generation += 1
        autoMixHandoff = nil
        cancelCatchUpResume()
        cancelRouteSwitchResync()
        awaitingClockCatchUp = false
        interrupted = false
        resumeAfterInterruption = false
        playRequested = false
        cancelActivation()
        hasLoadedItem = false
        isStreamingNetwork = false
        preparedResource = nil
        canPreloadNetwork = false
        isPlaying = false
        isPlaybackConfirmed = false
        isCrossfading = false
        isLoading = false
        duration = 0
        error = nil
        timelineAnchor = .zero
        let gen = generation
        let seq = nextTransportSequence()
        enqueueBackend { backend in
            backend.stop(generation: gen, sequence: seq)
        }
        onStateChange?()
    }

    func shutdown() {
        Self.unregisterEngine(self)
        stop()
        notifications.forEach(NotificationCenter.default.removeObserver)
        notifications.removeAll()
        enqueueBackend { backend in
            backend.shutdown()
        }
    }

    func debugBackendState(prepared: Bool = false) async -> PlaybackDeckState {
        await backendReadyTask?.value
        let backend = self.backend
        return await Task { @PlaybackAudioActor in
            backend.debugState(prepared: prepared)
        }.value
    }
}

@PlaybackAudioActor
private enum PlaybackAudioSessionCoordinator {
    private static var pendingOperation: Task<Void, Never>?
    private static var activePlaybackActivations = 0
    private static var hasConfiguredPlaybackCategory = false
    private nonisolated static let fastResumeLock = NSLock()
    private nonisolated(unsafe) static var playbackSessionActive = false

    nonisolated static func canFastResumePlayback() -> Bool {
        let active = fastResumeLock.withLock { playbackSessionActive }
        guard active else { return false }
        let session = AVAudioSession.sharedInstance()
        return session.category == .playback && !session.isOtherAudioPlaying
    }

    nonisolated static func invalidatePlaybackSession() {
        fastResumeLock.withLock { playbackSessionActive = false }
    }

    private nonisolated static func markPlaybackSessionActive(_ active: Bool) {
        fastResumeLock.withLock { playbackSessionActive = active }
    }

    static func prepareVolumeSessionIfNeeded(
        isProtected: @escaping @Sendable () async -> Bool
    ) async {
        _ = try? await runSerialized {
            guard !Task.isCancelled, activePlaybackActivations == 0, !hasConfiguredPlaybackCategory else { return }
            if await isProtected() { return }
            guard !Task.isCancelled, activePlaybackActivations == 0, !hasConfiguredPlaybackCategory else { return }
            let session = AVAudioSession.sharedInstance()
            if session.category == .playback {
                hasConfiguredPlaybackCategory = true
                return
            }
            do {
                if session.category != .ambient || session.mode != .default {
                    try session.setCategory(.ambient, mode: .default)
                }
                try session.setActive(true)
            } catch {
                AppLogger.failure(AppLogger.playback, "engine.session.prepare_volume", error: error)
            }
        }
    }

    static func activatePlaybackSession() async throws -> Bool {
        try Task.checkCancellation()
        activePlaybackActivations += 1
        defer { activePlaybackActivations = max(0, activePlaybackActivations - 1) }
        return try await runSerialized {
            try Task.checkCancellation()
            if canFastResumePlayback() {
                hasConfiguredPlaybackCategory = true
                return true
            }
            let activated = try await performPlaybackActivation()
            let isPlayback = AVAudioSession.sharedInstance().category == .playback
            if isPlayback {
                hasConfiguredPlaybackCategory = true
            }
            markPlaybackSessionActive(activated && isPlayback)
            return activated
        }
    }

    static func reconfigureAfterMediaServicesReset(shouldConfigurePlayback: Bool) async {
        _ = try? await runSerialized {
            guard shouldConfigurePlayback || hasConfiguredPlaybackCategory else { return }
            let session = AVAudioSession.sharedInstance()
            do {
                if session.category != .playback || session.mode != .default || session.routeSharingPolicy != .longFormAudio {
                    try session.setCategory(.playback, mode: .default, policy: .longFormAudio)
                }
                hasConfiguredPlaybackCategory = true
            } catch {
                AppLogger.failure(AppLogger.playback, "engine.session.reset_reconfigure", error: error)
            }
        }
    }

    @concurrent private static func performPlaybackActivation() async throws -> Bool {
        try Task.checkCancellation()
        let session = AVAudioSession.sharedInstance()
        if session.category != .playback || session.mode != .default || session.routeSharingPolicy != .longFormAudio {
            try session.setCategory(.playback, mode: .default, policy: .longFormAudio)
        }
        try Task.checkCancellation()
        if #available(iOS 27.0, *) {
            return try await session.activate()
        } else {
            try session.setActive(true)
            return true
        }
    }

    private static func runSerialized<T: Sendable>(
        _ operation: @escaping @PlaybackAudioActor @Sendable () async throws -> T
    ) async throws -> T {
        let previous = pendingOperation
        let task = Task<Result<T, Error>, Never> { @PlaybackAudioActor in
            await previous?.value
            do {
                return .success(try await operation())
            } catch {
                return .failure(error)
            }
        }
        pendingOperation = Task { @PlaybackAudioActor in
            _ = await task.value
        }
        return try await withTaskCancellationHandler {
            try await task.value.get()
        } onCancel: {
            task.cancel()
        }
    }
}
