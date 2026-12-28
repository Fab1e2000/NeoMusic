@preconcurrency import AVFoundation

@PlaybackAudioActor final class LocalFilePlaybackNode {
    var onEnded: (() -> Void)?
    var onFailure: ((Error) -> Void)?

    private let file: AVAudioFile
    private let graph: SharedAudioGraph
    private let playerNode = AVAudioPlayerNode()
    private var ownsEffects: Bool
    private(set) var effects: AutoMixEffects?
    private let sampleRate: Double
    private let totalFrames: AVAudioFramePosition

    private var anchoredFrame: AVAudioFramePosition = 0
    var audibleStart: Double = 0
    private var pausedTime: Double?
    private var finished = false
    private var isPlayingState = false
    private var wantsPlayback = false
    private var needsReschedule = false
    private var scheduleGeneration = 0
    private var lastRenderedFrame: AVAudioFramePosition = 0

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

    var engineTime: Double? {
        guard sampleRate > 0 else { return nil }
        if finished { return duration }
        if let pausedTime { return pausedTime }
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
        guard let raw = engineTime else { return nil }
        guard isPlayingState, !finished, pausedTime == nil else { return raw }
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
        scheduleFrom(frame: anchoredFrame, startPlaying: false)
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
        if needsReschedule {
            let frame = resumeFrame ?? lastRenderedFrame
            scheduleFrom(frame: frame, startPlaying: true, atHostTime: hostTime)
            return
        }
        startEngineAndNodeIfNeeded(atHostTime: hostTime)
    }

    func exactEndHostTime() -> UInt64? {
        guard isPlayingState, sampleRate > 0,
              let nodeTime = playerNode.lastRenderTime,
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
        graph.withEngineLock {
            playerNode.pause()
        }
        isPlayingState = false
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
        // reschedule from the engine render head (`engineTime`) rather than the
        // buffer-adjusted `currentTime`, and keep `audibleStart` so the reported
        // lyric clock neither rewinds by `bufferedLeadSeconds` nor jumps forward.
        let preservedAudibleStart = audibleStart
        let position = engineTime ?? 0
        let frame = AVAudioFramePosition((position * sampleRate).rounded())
        scheduleFrom(frame: frame, startPlaying: wantsPlayback, preservingAudibleStart: preservedAudibleStart)
    }

    var needsAutoMixAttachment: Bool { effects == nil && ownsEffects }

    func suspendForGraphReconfiguration() {
        let position = currentTime ?? 0
        if isPlayingState {
            graph.withEngineLock {
                playerNode.pause()
            }
            isPlayingState = false
        }
        needsReschedule = true
        pausedTime = position
    }

    func attachAutoMixWhileStopped() {
        guard effects == nil, ownsEffects, graph.autoMixEnabled else { return }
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
        ownsEffects = true
        return true
    }

    func stopAndClean() {
        scheduleGeneration &+= 1
        wantsPlayback = false
        isPlayingState = false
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
        scheduleGeneration &+= 1
        let generation = scheduleGeneration
        // The initial schedule has no previous segments to flush.
        if generation != 1 {
            graph.withEngineLock {
                playerNode.stop()
            }
        }
        anchoredFrame = min(max(0, frame), totalFrames)
        audibleStart = preservingAudibleStart ?? (Double(anchoredFrame) / sampleRate)
        lastRenderedFrame = anchoredFrame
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
        }

        if startPlaying {
            startEngineAndNodeIfNeeded(atHostTime: hostTime)
        } else {
            isPlayingState = false
        }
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
            try graph.withEngineLock {
                let startTime = resolveStartTime(forHostTime: hostTime)
                if #available(iOS 27.0, *) {
                    try playerNode.playAudio(at: startTime)
                } else {
                    playerNode.play(at: startTime)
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

    private func resolveStartTime(forHostTime hostTime: UInt64?) -> AVAudioTime? {
        guard let hostTime else { return nil }
        guard graph.engine.isInManualRenderingMode else {
            return AVAudioTime(hostTime: hostTime)
        }
        guard let targetEngineSample = graph.engineSampleTime(forHostTime: hostTime) else {
            return nil
        }
        let engineRate = max(1, graph.engine.manualRenderingFormat.sampleRate)
        let currentEngineSample = graph.engine.manualRenderingSampleTime
        let deltaEngineFrames = targetEngineSample - currentEngineSample
        guard deltaEngineFrames > 0 else { return nil }
        if let nodeTime = playerNode.lastRenderTime, nodeTime.isSampleTimeValid {
            let nodeRate = nodeTime.sampleRate > 0 ? nodeTime.sampleRate : max(1, playerNode.outputFormat(forBus: 0).sampleRate)
            let deltaNodeFrames = AVAudioFramePosition((Double(deltaEngineFrames) * (nodeRate / engineRate)).rounded())
            return AVAudioTime(sampleTime: nodeTime.sampleTime + deltaNodeFrames, atRate: nodeRate)
        }
        let nodeRate = max(1, playerNode.outputFormat(forBus: 0).sampleRate)
        let mappedSample = AVAudioFramePosition((Double(targetEngineSample) * (nodeRate / engineRate)).rounded())
        return AVAudioTime(sampleTime: mappedSample, atRate: nodeRate)
    }

    private func handleSegmentCompleted(generation: Int) {
        guard generation == scheduleGeneration else { return }
        // With .dataRendered in manual rendering mode, stopping the engine (e.g. configuration
        // change) can deliver completion for the active generation; do not mark the track finished.
        let wasActivelyPlaying = isPlayingState && graph.engine.isRunning
        guard wasActivelyPlaying else { return }
        isPlayingState = false
        finished = true
        lastRenderedFrame = totalFrames
        pausedTime = duration
        wantsPlayback = false
        onEnded?()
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
