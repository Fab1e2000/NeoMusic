@preconcurrency import AVFoundation

@PlaybackAudioActor final class LocalFilePlaybackNode {
    var onEnded: (() -> Void)?
    var onFailure: ((Error) -> Void)?

    private let file: AVAudioFile
    private let graph: SharedAudioGraph
    private let playerNode = AVAudioPlayerNode()
    private var ownsEffects: Bool
    private(set) var effects: AutoMixEffects?
    let sampleRate: Double
    private let totalFrames: AVAudioFramePosition

    private var anchoredFrame: AVAudioFramePosition = 0
    var audibleStart: Double = 0
    private var pausedTime: Double?
    private var finished = false
    private var isPlayingState = false
    private var wantsPlayback = false
    private var needsReschedule = false
    private var hasScheduledSegments = false
    private var isPrimingClock = false
    private var primingClockGeneration: UInt64 = 0
    private var scheduleGeneration = 0
    private var drainEndEngineSample: AVAudioFramePosition?
    private var audibleDrainTask: Task<Void, Never>?
    private var lastRenderedFrame: AVAudioFramePosition = 0
    private var manualStartEngineSample: AVAudioFramePosition?
    private var playerTimeOffsetFrames: AVAudioFramePosition?
    private var usesExplicitScheduledStart = false
    private var ignoreLastRenderTimeAfterPitchReset = false
    private var observedNodeClock: (nodeSample: AVAudioFramePosition, engineSample: AVAudioFramePosition, rate: Double, generation: UInt64)?

    var volume: Float = 1 {
        didSet {
            if let effects {
                effects.deckVolume = volume
            } else {
                playerNode.volume = volume
            }
        }
    }

    var isPlaying: Bool { isPlayingState }
    var hasFinishedPlayback: Bool { finished }
    var fileURL: URL { file.url }

    var duration: Double? {
        guard totalFrames > 0, sampleRate > 0 else { return nil }
        return Double(totalFrames) / sampleRate
    }

    /// Must be called while holding `graph.withEngineLock`.
    private var hasObservedManualRenderClockLocked: Bool {
        if !ignoreLastRenderTimeAfterPitchReset,
           let nodeTime = playerNode.lastRenderTime,
           nodeTime.isSampleTimeValid {
            return true
        }
        if let observed = observedNodeClock, observed.generation == graph.clockGeneration {
            return true
        }
        return false
    }

    var hasObservedManualRenderClock: Bool {
        if let observed = observedNodeClock, observed.generation == graph.clockGeneration {
            return true
        }
        return graph.withEngineLock {
            hasObservedManualRenderClockLocked
        }
    }

    private func snapshotObservedClockLocked() {
        guard !ignoreLastRenderTimeAfterPitchReset,
              graph.engine.isInManualRenderingMode,
              let nodeTime = playerNode.lastRenderTime,
              nodeTime.isSampleTimeValid else { return }
        let engineSample = graph.engine.manualRenderingSampleTime
        let observedRate = nodeTime.sampleRate > 0 ? nodeTime.sampleRate : sampleRate
        observedNodeClock = (
            nodeSample: nodeTime.sampleTime,
            engineSample: engineSample,
            rate: observedRate,
            generation: graph.clockGeneration
        )
    }

    /// Atomically snapshots `(absoluteFileFrame, engineSampleTime)` in manual rendering mode,
    /// cancelling Apple `AVAudioPlayerNode`'s non-48kHz immediate-start bus clock offset on first render
    /// while reporting honest frame advance for explicitly scheduled future starts.
    private func currentManualRenderPosition(allowStoppedEngine: Bool = false) -> (AVAudioFramePosition, AVAudioFramePosition)? {
        guard isPlayingState, (allowStoppedEngine || graph.engine.isRunning) else { return nil }
        return graph.withEngineLock {
            currentManualRenderPositionLocked(allowStoppedEngine: allowStoppedEngine)
        }
    }

    /// Must be called while holding `graph.withEngineLock`.
    private func currentManualRenderPositionLocked(allowStoppedEngine: Bool = false) -> (AVAudioFramePosition, AVAudioFramePosition)? {
        guard isPlayingState, (allowStoppedEngine || graph.engine.isRunning) else { return nil }
        guard let nodeTime = playerNode.lastRenderTime,
              nodeTime.isSampleTimeValid,
              let playerTime = playerNode.playerTime(forNodeTime: nodeTime)
        else { return nil }
        let engineSample = graph.engine.manualRenderingSampleTime
        if ignoreLastRenderTimeAfterPitchReset, let startSample = manualStartEngineSample, engineSample <= startSample {
            return (anchoredFrame, engineSample)
        }
        ignoreLastRenderTimeAfterPitchReset = false
        let observedRate = nodeTime.sampleRate > 0 ? nodeTime.sampleRate : sampleRate
        observedNodeClock = (
            nodeSample: nodeTime.sampleTime,
            engineSample: engineSample,
            rate: observedRate,
            generation: graph.clockGeneration
        )
        // Do not calibrate or report forward progress while the node has not reached
        // its scheduled start time (`playerTime.sampleTime < 0` outputs silence).
        guard playerTime.sampleTime >= 0 else {
            if !usesExplicitScheduledStart {
                manualStartEngineSample = engineSample
            }
            return (anchoredFrame, engineSample)
        }
        if let startEngineSample = manualStartEngineSample {
            if engineSample <= startEngineSample {
                return (anchoredFrame, engineSample)
            }
            if playerTimeOffsetFrames == nil {
                let engineRate = max(1, graph.engine.manualRenderingFormat.sampleRate)
                let rateScale = Double(effects?.playbackRate ?? 1)
                let elapsedEngine = engineSample - startEngineSample
                let expectedPlayerFrames = AVAudioFramePosition(
                    (Double(elapsedEngine) * (sampleRate / engineRate) * rateScale).rounded()
                )
                playerTimeOffsetFrames = playerTime.sampleTime - expectedPlayerFrames
            }
        }
        let calibratedPlayerFrames = playerTime.sampleTime - (playerTimeOffsetFrames ?? 0)
        guard calibratedPlayerFrames >= 0 else { return (anchoredFrame, engineSample) }
        let clampedAdvance = min(totalFrames - anchoredFrame, calibratedPlayerFrames)
        return (anchoredFrame + clampedAdvance, engineSample)
    }

    private func cancelAudibleDrain() {
        audibleDrainTask?.cancel()
        audibleDrainTask = nil
        drainEndEngineSample = nil
    }

    private func remainingAudibleTailSeconds(endEngineSample: AVAudioFramePosition) -> Double {
        guard graph.engine.isInManualRenderingMode, graph.spatialOutput.isRunning else { return 0 }
        let (currentEngine, lead): (AVAudioFramePosition, Double) = graph.withEngineLock {
            (graph.engine.manualRenderingSampleTime, graph.bufferedLeadSeconds)
        }
        let engineRate = max(1, graph.engine.manualRenderingFormat.sampleRate)
        let postEndSeconds = Double(max(0, currentEngine - endEngineSample)) / engineRate
        return max(0, lead - postEndSeconds)
    }

    var engineTime: Double? {
        guard sampleRate > 0 else { return nil }
        if finished || drainEndEngineSample != nil { return duration }
        if let pausedTime { return pausedTime }
        if graph.engine.isInManualRenderingMode {
            if let (absoluteFrame, _) = currentManualRenderPosition() {
                lastRenderedFrame = absoluteFrame
            }
            return Double(lastRenderedFrame) / sampleRate
        }
        if isPlayingState, graph.engine.isRunning,
           let nodeTime = playerNode.lastRenderTime,
           nodeTime.isSampleTimeValid,
           let playerTime = playerNode.playerTime(forNodeTime: nodeTime),
           playerTime.sampleTime >= 0
        {
            lastRenderedFrame = anchoredFrame + min(totalFrames - anchoredFrame, playerTime.sampleTime)
        }
        return Double(lastRenderedFrame) / sampleRate
    }

    var currentTime: Double? {
        guard sampleRate > 0 else { return nil }
        if finished { return duration }
        if let pausedTime { return pausedTime }
        if let drainEnd = drainEndEngineSample, let dur = duration {
            let remaining = remainingAudibleTailSeconds(endEngineSample: drainEnd)
            return max(audibleStart, dur - remaining)
        }
        if graph.engine.isInManualRenderingMode {
            guard isPlayingState else { return engineTime }
            let (raw, lead): (Double, Double) = graph.withEngineLock {
                if let (absoluteFrame, _) = currentManualRenderPositionLocked() {
                    lastRenderedFrame = absoluteFrame
                }
                return (Double(lastRenderedFrame) / sampleRate, graph.bufferedLeadSeconds)
            }
            return max(audibleStart, raw - lead)
        }
        guard let raw = engineTime else { return nil }
        guard isPlayingState else { return raw }
        return max(audibleStart, raw - graph.bufferedLeadSeconds)
    }

    init(file: AVAudioFile, graph: SharedAudioGraph, volume: Float, initialPosition: Double,
         sharedEffects: AutoMixEffects? = nil) throws {
        self.file = file
        self.graph = graph
        self.volume = volume
        self.ownsEffects = sharedEffects == nil
        self.sampleRate = max(1, file.processingFormat.sampleRate)
        self.totalFrames = file.length

        if let sharedEffects {
            try graph.connectAutoMixAlternative(playerNode, format: file.processingFormat, effects: sharedEffects)
            effects = sharedEffects
        } else {
            effects = try graph.attachPlaybackNode(playerNode, format: file.processingFormat, volume: volume)
        }
        if effects == nil { playerNode.volume = volume }

        let clamped = Self.clampedSeconds(initialPosition, duration: Double(totalFrames) / sampleRate)
        anchoredFrame = AVAudioFramePosition((clamped * sampleRate).rounded())
        pausedTime = clamped
        graph.registerStandbyClockNode(self)
        scheduleFrom(frame: anchoredFrame, startPlaying: false)
    }

    func primeClockIfNeeded() {
        graph.withEngineLock {
            primeClockIfNeededLocked()
        }
    }

    /// Must be called while holding `graph.withEngineLock`.
    private func primeClockIfNeededLocked() {
        guard effects == nil,
              !isPlayingState,
              !wantsPlayback,
              !hasScheduledSegments,
              graph.engine.isInManualRenderingMode,
              graph.engine.isRunning else { return }
        let currentGeneration = graph.clockGeneration
        guard !isPrimingClock || primingClockGeneration != currentGeneration else { return }
        do {
            try playNodeLocked(at: AVAudioTime(sampleTime: 0, atRate: sampleRate))
            isPrimingClock = true
            primingClockGeneration = currentGeneration
        } catch {
            isPrimingClock = false
        }
    }

    /// Must be called while holding `graph.withEngineLock`.
    private func playNodeLocked(at startTime: AVAudioTime?) throws {
        if #available(iOS 27.0, *) {
            try playerNode.playAudio(at: startTime)
        } else {
            playerNode.play(at: startTime)
        }
    }

    func play(atHostTime hostTime: UInt64? = nil) {
        wantsPlayback = true
        let resumeFrame: AVAudioFramePosition? = pausedTime.map {
            AVAudioFramePosition((Self.clampedSeconds($0, duration: Double(totalFrames) / sampleRate) * sampleRate).rounded())
        }
        pausedTime = nil
        if finished || (totalFrames > 0 && (resumeFrame ?? lastRenderedFrame) >= totalFrames) {
            scheduleFrom(frame: 0, startPlaying: true, atHostTime: hostTime)
            return
        }
        if needsReschedule || !hasScheduledSegments {
            let frame = resumeFrame ?? lastRenderedFrame
            scheduleFrom(frame: frame, startPlaying: true, atHostTime: hostTime)
            return
        }
        startEngineAndNodeIfNeeded(atHostTime: hostTime)
    }

    func exactEndHostTime() -> UInt64? {
        guard isPlayingState, sampleRate > 0 else { return nil }
        if graph.engine.isInManualRenderingMode {
            if let drainEnd = drainEndEngineSample {
                return graph.hostTime(forEngineSampleTime: drainEnd)
            }
            guard let (playedFrames, engineSample) = currentManualRenderPosition(),
                  let anchorHostTime = graph.hostTime(forEngineSampleTime: engineSample)
            else { return nil }
            let remainingFrames = max(0, totalFrames - playedFrames)
            let remainingSeconds = Double(remainingFrames) / sampleRate
            return anchorHostTime + AVAudioTime.hostTime(forSeconds: remainingSeconds)
        }
        guard let nodeTime = playerNode.lastRenderTime,
              nodeTime.isSampleTimeValid,
              let playerTime = playerNode.playerTime(forNodeTime: nodeTime),
              playerTime.sampleTime >= 0
        else { return nil }
        let anchorHostTime: UInt64?
        if nodeTime.isHostTimeValid {
            anchorHostTime = nodeTime.hostTime
        } else {
            anchorHostTime = graph.hostTime(forNodeSampleTime: nodeTime.sampleTime, sampleRate: nodeTime.sampleRate)
        }
        guard let anchorHostTime else { return nil }
        let playedFrames = anchoredFrame + playerTime.sampleTime
        let remainingFrames = max(0, totalFrames - playedFrames)
        let remainingSeconds = Double(remainingFrames) / sampleRate
        return anchorHostTime + AVAudioTime.hostTime(forSeconds: remainingSeconds)
    }

    func pause(at position: Double? = nil) {
        wantsPlayback = false
        let current = position ?? currentTime
        cancelAudibleDrain()
        scheduleGeneration &+= 1
        graph.withEngineLock {
            snapshotObservedClockLocked()
            playerNode.stop()
            hasScheduledSegments = false
            isPrimingClock = false
            primeClockIfNeededLocked()
        }
        isPlayingState = false
        manualStartEngineSample = nil
        playerTimeOffsetFrames = nil
        usesExplicitScheduledStart = false
        if let current {
            pausedTime = current
            needsReschedule = true
        }
    }

    func seek(to seconds: Double) {
        let maxDuration = Double(totalFrames) / sampleRate
        let clamped = Self.clampedSeconds(seconds, duration: maxDuration)
        let targetFrame = AVAudioFramePosition((clamped * sampleRate).rounded())
        pausedTime = wantsPlayback ? nil : clamped
        scheduleFrom(frame: targetFrame, startPlaying: wantsPlayback)
    }

    func recoverAfterConfigurationChange() {
        if ownsEffects {
            effects = graph.currentEffects(for: playerNode)
            if effects == nil { playerNode.volume = volume }
        }
        // Preserve the unplayed queue continuity in manual rendering mode:
        // read the final rendered frame even if CoreAudio already stopped the engine before
        // posting AVAudioEngineConfigurationChange, so we avoid rewinding to a 250ms-stale cache.
        if graph.engine.isInManualRenderingMode,
           let (absoluteFrame, _) = currentManualRenderPosition(allowStoppedEngine: true) {
            lastRenderedFrame = absoluteFrame
        }
        observedNodeClock = nil
        let preservedAudibleStart: Double? = (wantsPlayback && pausedTime == nil) ? audibleStart : nil
        let position = (drainEndEngineSample != nil ? currentTime : engineTime) ?? 0
        cancelAudibleDrain()
        let frame = AVAudioFramePosition((position * sampleRate).rounded())
        scheduleFrom(frame: frame, startPlaying: wantsPlayback, preservingAudibleStart: preservedAudibleStart)
    }

    var needsAutoMixAttachment: Bool { effects == nil && ownsEffects }

    func suspendForGraphReconfiguration() {
        let position = currentTime ?? 0
        cancelAudibleDrain()
        scheduleGeneration &+= 1
        if isPlayingState || isPrimingClock || hasScheduledSegments {
            graph.withEngineLock {
                playerNode.stop()
            }
            isPlayingState = false
            isPrimingClock = false
            hasScheduledSegments = false
        }
        needsReschedule = true
        pausedTime = position
    }

    func attachAutoMixWhileStopped() {
        guard effects == nil, ownsEffects, graph.autoMixEnabled else { return }
        observedNodeClock = nil
        do {
            let attached = try graph.hotAttachAutoMix(playerNode, format: file.processingFormat, volume: volume)
            effects = attached
            playerNode.volume = 1
        } catch {
            AppLogger.failure(AppLogger.playback, "automix.hot_attach.local", error: error)
            playerNode.volume = volume
        }
    }

    func resumeAfterGraphReconfiguration() {
        let position = pausedTime ?? currentTime ?? 0
        let frame = AVAudioFramePosition((position * sampleRate).rounded())
        pausedTime = wantsPlayback ? nil : position
        scheduleFrom(frame: frame, startPlaying: wantsPlayback)
    }

    func attachAutoMixIfNeeded() {
        guard needsAutoMixAttachment, graph.autoMixEnabled else { return }
        suspendForGraphReconfiguration()
        graph.stopForReconfiguration()
        attachAutoMixWhileStopped()
        graph.withEngineLock { graph.engine.prepare() }
        resumeAfterGraphReconfiguration()
    }

    func takeOverAutoMixEffects(replacing source: AVAudioSourceNode) -> Bool {
        guard !ownsEffects, let effects,
              graph.promoteAutoMixAlternative(playerNode, replacing: source, effects: effects) else { return false }
        observedNodeClock = nil
        ownsEffects = true
        return true
    }

    func stopAndClean() {
        cancelAudibleDrain()
        scheduleGeneration &+= 1
        wantsPlayback = false
        isPlayingState = false
        isPrimingClock = false
        hasScheduledSegments = false
        manualStartEngineSample = nil
        playerTimeOffsetFrames = nil
        usesExplicitScheduledStart = false
        observedNodeClock = nil
        graph.unregisterStandbyClockNode(self)
        if ownsEffects { effects?.silence() }
        graph.withEngineLock {
            playerNode.stop()
        }
        graph.detach(playerNode)
        if ownsEffects { graph.releaseAutoMix(playerNode) }
        effects = nil
    }

    private func scheduleFrom(
        frame: AVAudioFramePosition,
        startPlaying: Bool,
        atHostTime hostTime: UInt64? = nil,
        preservingAudibleStart: Double? = nil
    ) {
        cancelAudibleDrain()
        scheduleGeneration &+= 1
        let generation = scheduleGeneration
        // Snapshot the live or primed bus clock before `playerNode.stop()` clears `lastRenderTime`.
        if generation != 1 || isPrimingClock || hasScheduledSegments {
            graph.withEngineLock {
                snapshotObservedClockLocked()
                playerNode.stop()
                isPrimingClock = false
                hasScheduledSegments = false
                if let effects {
                    effects.resetPitchClock()
                    observedNodeClock = nil
                    ignoreLastRenderTimeAfterPitchReset = true
                }
            }
            isPlayingState = false
        }
        anchoredFrame = min(max(0, frame), totalFrames)
        audibleStart = preservingAudibleStart ?? (Double(anchoredFrame) / sampleRate)
        lastRenderedFrame = anchoredFrame
        manualStartEngineSample = nil
        playerTimeOffsetFrames = nil
        usesExplicitScheduledStart = false
        finished = false
        needsReschedule = false

        guard totalFrames > 0, anchoredFrame < totalFrames else {
            isPlayingState = false
            if totalFrames > 0 {
                finished = true
                if startPlaying {
                    wantsPlayback = false
                    onEnded?()
                }
            }
            return
        }

        guard startPlaying else {
            isPlayingState = false
            if graph.engine.isInManualRenderingMode {
                graph.withEngineLock {
                    primeClockIfNeededLocked()
                }
            }
            return
        }

        let callbackType: AVAudioPlayerNodeCompletionCallbackType = graph.engine.isInManualRenderingMode
            ? .dataRendered
            : .dataPlayedBack
        graph.withEngineLock {
            Self.forEachSegment(from: anchoredFrame, to: totalFrames) { start, count, isLast in
                playerNode.scheduleSegment(
                    file,
                    startingFrame: start,
                    frameCount: count,
                    at: nil,
                     completionCallbackType: callbackType,
                    completionHandler: isLast ? Self.makeCompletionHandler(node: self, generation: generation) : nil
                )
            }
            hasScheduledSegments = true
        }

        startEngineAndNodeIfNeeded(atHostTime: hostTime)
    }

    nonisolated static func forEachSegment(
        from start: AVAudioFramePosition, to end: AVAudioFramePosition,
        _ schedule: (AVAudioFramePosition, AVAudioFrameCount, Bool) -> Void
    ) {
        var frame = start
        while frame < end {
            let count = min(Int64(AVAudioFrameCount.max), end - frame)
            schedule(frame, AVAudioFrameCount(count), frame + count == end)
            frame += count
        }
    }

    private func startEngineAndNodeIfNeeded(atHostTime hostTime: UInt64? = nil) {
        do {
            let started = try graph.ensureEngineRunning()
            let wasPlaying = isPlayingState
            try graph.withEngineLock {
                if !wasPlaying, let effects {
                    effects.resetPitchClock()
                    ignoreLastRenderTimeAfterPitchReset = true
                    observedNodeClock = nil
                }
                snapshotObservedClockLocked()
                isPrimingClock = false
                let (startTime, startEngineSample, isExplicitFutureStart) = resolveStartTime(forHostTime: hostTime)
                try playNodeLocked(at: startTime)
                if (!wasPlaying || manualStartEngineSample == nil), let startEngineSample {
                    manualStartEngineSample = startEngineSample
                    playerTimeOffsetFrames = nil
                    usesExplicitScheduledStart = isExplicitFutureStart
                }
            }
            isPlayingState = true
            try graph.startOutputIfNeeded(didStartEngine: started)
        } catch {
            let position = currentTime
            isPlayingState = false
            wantsPlayback = false
            pausedTime = position
            onFailure?(error)
        }
    }

    private func predictedNodeSampleTime(
        forEngineSampleTime targetEngineSample: AVAudioFramePosition,
        currentEngineSample: AVAudioFramePosition,
        engineRate: Double,
        isFutureSchedule: Bool
    ) -> AVAudioFramePosition {
        guard sampleRate.isFinite, sampleRate > 0 else { return targetEngineSample }
        let rateScale = Double(effects?.playbackRate ?? 1)
        let sliceEngineFrames: AVAudioFramePosition = isFutureSchedule
            ? AVAudioFramePosition(SharedAudioGraph.manualRenderSliceFrames)
            : 0
        let generation = graph.clockGeneration
        if !ignoreLastRenderTimeAfterPitchReset, let nodeTime = playerNode.lastRenderTime, nodeTime.isSampleTimeValid {
            let nodeRate = nodeTime.sampleRate > 0 ? nodeTime.sampleRate : sampleRate
            // `lastRenderTime.sampleTime` is the start of the most recent 512-frame render slice,
            // while `currentEngineSample` is the end of that slice; compensate by +1 slice for future starts.
            let deltaEngine = (targetEngineSample - currentEngineSample) + sliceEngineFrames
            let deltaNode = AVAudioFramePosition((Double(deltaEngine) * (nodeRate / engineRate) * rateScale).rounded())
            return nodeTime.sampleTime + deltaNode
        }
        if let observed = observedNodeClock, observed.generation == generation {
            let deltaEngine = (targetEngineSample - observed.engineSample) + sliceEngineFrames
            let deltaNode = AVAudioFramePosition((Double(deltaEngine) * (observed.rate / engineRate) * rateScale).rounded())
            return observed.nodeSample + deltaNode
        }
        if abs(sampleRate - engineRate) < 1 && abs(rateScale - 1) < 0.0001 {
            return targetEngineSample
        }
        // Without an observed `lastRenderTime`, a newly attached non-48kHz mixer input bus may
        // start its clock at `currentEngineSample * (sampleRate / engineRate)` (e.g., 44.1kHz
        // alongside an active 44.1kHz track) or at `currentEngineSample` (fresh >48kHz Hi-Res bus).
        // Anchoring to `min(currentEngineSample, scaledCurrent)` prevents scheduling tens of
        // seconds into the future and producing prolonged silence.
        let scaledCurrent = AVAudioFramePosition((Double(currentEngineSample) * (sampleRate / engineRate)).rounded())
        let baseNodeSample = effects != nil
            ? currentEngineSample
            : min(currentEngineSample, scaledCurrent)
        let deltaEngine = targetEngineSample - currentEngineSample
        let deltaNode = AVAudioFramePosition((Double(deltaEngine) * (sampleRate / engineRate) * rateScale).rounded())
        return baseNodeSample + deltaNode
    }

    private func resolveStartTime(forHostTime hostTime: UInt64?) -> (AVAudioTime?, AVAudioFramePosition?, Bool) {
        guard graph.engine.isInManualRenderingMode else {
            return (hostTime.map { AVAudioTime(hostTime: $0) }, nil, false)
        }
        let engineRate = max(1, graph.engine.manualRenderingFormat.sampleRate)
        let currentEngineSample = graph.engine.manualRenderingSampleTime

        if let hostTime,
           let targetEngineSample = graph.engineSampleTime(forHostTime: hostTime),
           targetEngineSample > currentEngineSample {
            let predictedSample = predictedNodeSampleTime(
                forEngineSampleTime: targetEngineSample,
                currentEngineSample: currentEngineSample,
                engineRate: engineRate,
                isFutureSchedule: true
            )
            return (AVAudioTime(sampleTime: predictedSample, atRate: sampleRate), targetEngineSample, true)
        }

        // Immediate start on an offline 48kHz engine:
        // Anchor directly to the observed bus clock when available. If no slice has rendered on
        // this bus yet (`!hasObservedManualRenderClockLocked`) and `effects == nil`, start at
        // `sampleTime: 0` (`<= bus.mSampleTime` for every sample rate and recycled bus history)
        // so slice 1 always outputs audio while `currentManualRenderPositionLocked()` cancels the
        // initial `playerTime` offset.
        if abs(sampleRate - engineRate) >= 1 {
            if effects == nil && !hasObservedManualRenderClockLocked {
                return (AVAudioTime(sampleTime: 0, atRate: sampleRate), currentEngineSample, false)
            }
            let predicted = predictedNodeSampleTime(
                forEngineSampleTime: currentEngineSample,
                currentEngineSample: currentEngineSample,
                engineRate: engineRate,
                isFutureSchedule: false
            )
            return (AVAudioTime(sampleTime: predicted, atRate: sampleRate), currentEngineSample, false)
        }
        return (nil, currentEngineSample, false)
    }

    private func completePlayback(generation: Int) {
        guard generation == scheduleGeneration else { return }
        cancelAudibleDrain()
        isPlayingState = false
        finished = true
        lastRenderedFrame = totalFrames
        pausedTime = duration
        wantsPlayback = false
        onEnded?()
    }

    private func handleSegmentCompleted(generation: Int) {
        guard generation == scheduleGeneration else { return }
        // With .dataRendered in manual rendering mode, stopping the engine (e.g. configuration
        // change) can deliver completion for the active generation; do not mark the track finished.
        let wasActivelyPlaying = isPlayingState && graph.engine.isRunning
        guard wasActivelyPlaying else { return }
        lastRenderedFrame = totalFrames
        if graph.engine.isInManualRenderingMode, graph.spatialOutput.isRunning {
            let (endEngineSample, lead, expectedClockGen): (AVAudioFramePosition, Double, UInt64) = graph.withEngineLock {
                (graph.engine.manualRenderingSampleTime, graph.bufferedLeadSeconds, graph.clockGeneration)
            }
            if lead > 0.015 {
                cancelAudibleDrain()
                drainEndEngineSample = endEngineSample
                let deadline = ContinuousClock.now + .seconds(min(1.2, lead + 0.35))
                audibleDrainTask = Task { @PlaybackAudioActor [weak self] in
                    while !Task.isCancelled {
                        guard let self,
                              generation == self.scheduleGeneration,
                              self.isPlayingState,
                              self.graph.clockGeneration == expectedClockGen else { return }
                        let remaining = self.remainingAudibleTailSeconds(endEngineSample: endEngineSample)
                        if remaining <= 0.008 || ContinuousClock.now >= deadline {
                            self.completePlayback(generation: generation)
                            return
                        }
                        let sleepSeconds = min(0.025, max(0.008, remaining * 0.5))
                        do {
                            try await Task.sleep(for: .milliseconds(Int((sleepSeconds * 1000).rounded())))
                        } catch {
                            return
                        }
                    }
                }
                return
            }
        }
        completePlayback(generation: generation)
    }

    nonisolated private static func makeCompletionHandler(
        node: LocalFilePlaybackNode,
        generation: Int
    ) -> @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void {
        { [weak node] _ in
            Task { @PlaybackAudioActor [weak node] in
                node?.handleSegmentCompleted(generation: generation)
            }
        }
    }

    private static func clampedSeconds(_ seconds: Double, duration: Double) -> Double {
        guard seconds.isFinite, duration.isFinite, duration > 0 else { return 0 }
        return min(max(0, seconds), duration)
    }
}
