@preconcurrency import AVFoundation
import FFmpegAudio
import Foundation

@PlaybackAudioActor final class StreamingPlaybackDeck: NSObject {
    var onChange: (() -> Void)?
    var onEnded: (() -> Void)?
    private(set) var itemID: UUID?
    private(set) var seekCount = 0
    private(set) var isLoading = false
    private(set) var error: Error?
    private nonisolated let graph: SharedAudioGraph
    private nonisolated static let startupBuffer: TimeInterval = 0.15
    private var preparation: Task<Void, Never>?
    private var operationStarted = ProcessInfo.processInfo.systemUptime
    private var operation = "load"
    private var audio: FFmpegStreamPlayer?
    private var sourceNode: AVAudioSourceNode?
    private var renderGate: StreamRenderGate?
    private var streamEffects: AutoMixEffects?
    private var stagedNode: LocalFilePlaybackNode?
    private(set) var autoMixFile: AutoMixFileLease?
    private var usesAutoMixFile = false

    var isStreamingNetwork: Bool { source?.isFileURL == false && !usesAutoMixFile }

    var hasFinishedPlayback: Bool {
        if let localNode { return localNode.hasFinishedPlayback }
        if streamDrainState != nil { return false }
        return finishedPosition != nil || (audio?.hasReachedEOF == true && audio?.state == .stopped)
    }

    var effects: AutoMixEffects? { localNode?.effects ?? streamEffects }
    private(set) var localNode: LocalFilePlaybackNode?
    private(set) var source: URL?
    private var channelMix: PlaybackChannelMix = .standard
    private var pendingVocalLevel: Float?
    private var streamCacheConfig: StreamCacheConfiguration?
    private var initialPosition: Double?
    private var pausedPosition: Double?
    private var currentSeekAnchor: Double = 0
    private var wantsPlayback = false
    private var finishedPosition: Double?
    private var streamDrainState: (finalProgress: Double, endEngineSample: AVAudioFramePosition, clockGeneration: UInt64)?
    private var streamDrainTask: Task<Void, Never>?
    private var readiness: [UUID: CheckedContinuation<Void, Error>] = [:]
    var volume: Float = 1 {
        didSet {
            localNode?.volume = volume
            if let streamEffects { streamEffects.deckVolume = volume }
            else { sourceNode?.volume = volume }
        }
    }

    init(graph: SharedAudioGraph = SharedAudioGraph()) {
        self.graph = graph
        super.init()
    }

    private func cancelStreamDrain() {
        streamDrainTask?.cancel()
        streamDrainTask = nil
        streamDrainState = nil
    }

    private func remainingStreamAudibleTailSeconds(endEngineSample: AVAudioFramePosition, clockGeneration: UInt64) -> Double {
        guard graph.engine.isInManualRenderingMode,
              graph.spatialOutput.isRunning,
              graph.clockGeneration == clockGeneration else { return 0 }
        let (currentEngine, lead): (AVAudioFramePosition, Double) = graph.withEngineLock {
            (graph.engine.manualRenderingSampleTime, graph.bufferedLeadSeconds)
        }
        let engineRate = max(1, graph.engine.manualRenderingFormat.sampleRate)
        let postEndSeconds = Double(max(0, currentEngine - endEngineSample)) / engineRate
        return max(0, lead - postEndSeconds)
    }

    var rate: Float {
        guard wantsPlayback, graph.engine.isRunning, !isLoading, error == nil else { return 0 }
        if let localNode { return localNode.isPlaying ? 1 : 0 }
        if streamDrainState != nil { return 1 }
        return audio?.state == .playing ? 1 : 0
    }

    var enginePlaybackTime: Double? {
        if let localNode { return localNode.engineTime }
        guard !isLoading else { return nil }
        if let drain = streamDrainState { return drain.finalProgress }
        return finishedPosition ?? audio?.progress
    }

    var currentPlaybackTime: Double? {
        if let localNode { return localNode.currentTime }
        if let pausedPosition { return pausedPosition }
        guard !isLoading else { return nil }
        if let drain = streamDrainState {
            let remaining = remainingStreamAudibleTailSeconds(
                endEngineSample: drain.endEngineSample,
                clockGeneration: drain.clockGeneration
            )
            return max(currentSeekAnchor, drain.finalProgress - remaining)
        }
        if let finishedPosition { return finishedPosition }
        // Decoder state can change before the renderer drains or stops.
        guard wantsPlayback else { return audio.map { max(currentSeekAnchor, $0.progress) } }
        let (raw, lead): (Double?, Double) = graph.withEngineLock {
            (audio?.progress, graph.bufferedLeadSeconds)
        }
        guard let raw else { return nil }
        return max(currentSeekAnchor, raw - lead)
    }

    var audibleStart: Double {
        localNode?.audibleStart ?? currentSeekAnchor
    }

    func inheritAudibleStart(from outgoing: StreamingPlaybackDeck) {
        // Queued samples before the incoming segment still belong to this song.
        currentSeekAnchor = outgoing.audibleStart
        localNode?.audibleStart = currentSeekAnchor
    }

    var playbackDuration: Double? {
        if let localNode { return localNode.duration }
        guard let duration = audio?.duration, duration > 0 else { return nil }
        return duration
    }

    nonisolated func spectrumLevels() -> [Float] { graph.spectrumLevels() }

    var hasPreloadHeadroom: Bool {
        guard rate > 0, error == nil else { return false }
        if localNode != nil { return true }
        guard let audio else { return false }
        let remaining = playbackDuration.map { max(0, $0 - audio.progress) } ?? .infinity
        return audio.bufferedDuration >= min(3, max(Self.startupBuffer, remaining - 0.05))
    }

    func isReadyForHandoff(bufferedFor seconds: TimeInterval = startupBuffer) -> Bool {
        guard itemID != nil, error == nil else { return false }
        if localNode != nil { return !isLoading }
        guard let audio, !audio.isSeeking else { return false }
        let remaining = playbackDuration.map { max(0, $0 - audio.progress) } ?? .infinity
        return audio.bufferedDuration > 0 && audio.bufferedDuration >= min(seconds, remaining)
    }

    var hasExactEndHostTime: Bool {
        if localNode != nil { return true }
        return audio?.exactEndHostTime != nil
    }

    var exactRemainingTime: Double? {
        if let localNode {
            guard let dur = localNode.duration, let cur = localNode.currentTime else { return nil }
            return max(0, dur - cur)
        }
        if let drain = streamDrainState {
            return remainingStreamAudibleTailSeconds(
                endEngineSample: drain.endEngineSample,
                clockGeneration: drain.clockGeneration
            )
        }
        return audio?.exactRemainingDuration
    }

    func exactEndHostTime() -> UInt64? {
        if let localNode { return localNode.exactEndHostTime() }
        if let drain = streamDrainState, drain.clockGeneration == graph.clockGeneration {
            return graph.hostTime(forEngineSampleTime: drain.endEngineSample)
        }
        guard rate > 0, let audio else { return nil }
        if let exact = audio.exactEndHostTime { return exact }
        if let estimated = audio.estimatedEndHostTime { return estimated }
        guard let pos = enginePlaybackTime, let dur = playbackDuration,
              dur > pos, let anchor = graph.currentHostTime else { return nil }
        return anchor + AVAudioTime.hostTime(forSeconds: dur - pos)
    }

    func hostTime(forPlaybackTime targetTime: Double) -> UInt64? {
        guard targetTime.isFinite else { return nil }
        if let localNode {
            guard let end = localNode.exactEndHostTime(), let duration = localNode.duration else { return nil }
            return Self.hostTime(forPlaybackTime: targetTime, localEndHostTime: end, localDuration: duration)
        }
        guard rate > 0, let pos = enginePlaybackTime,
              let anchor = graph.currentHostTime else { return nil }
        return Self.hostTime(forPlaybackTime: targetTime, streamElapsed: pos, anchorHostTime: anchor)
    }

    nonisolated static func hostTime(
        forPlaybackTime targetTime: Double,
        localEndHostTime end: UInt64,
        localDuration duration: Double
    ) -> UInt64? {
        guard targetTime.isFinite, duration.isFinite, duration > 0 else { return nil }
        let offset = AVAudioTime.hostTime(forSeconds: max(0, duration - targetTime))
        return end > offset ? end - offset : nil
    }

    nonisolated static func hostTime(
        forPlaybackTime targetTime: Double,
        streamElapsed elapsed: Double,
        anchorHostTime anchor: UInt64
    ) -> UInt64? {
        guard targetTime.isFinite, elapsed.isFinite, targetTime > elapsed else { return nil }
        return anchor &+ AVAudioTime.hostTime(forSeconds: targetTime - elapsed)
    }

    func updateScheduledHostTime(_ hostTime: UInt64) {
        guard localNode == nil else { return }
        renderGate?.updateStartHostTime(hostTime)
    }

    var activeVocalLevel: Float? {
        audio?.vocalVolume ?? pendingVocalLevel
    }

    func setVocalLevel(_ level: Float) {
        let clamped = level.isFinite ? min(max(level, 0), 1) : 1.0
        pendingVocalLevel = clamped
        audio?.vocalVolume = clamped
    }

    func load(url: URL, position: Double = 0, channelMix: PlaybackChannelMix = .standard, streamCache: OnlineStreamCachePlan? = nil) {
        clear()
        source = url
        self.channelMix = channelMix
        if case .fourChannelSingAlong(let initialLevel) = channelMix {
            pendingVocalLevel = initialLevel.isFinite ? min(max(initialLevel, 0), 1) : 1.0
        }
        streamCacheConfig = streamCache.map { plan in
            StreamCacheConfiguration(
                partialFileURL: plan.makePartialFileURL == nil ? plan.partialFileURL : nil,
                makePartialFileURL: plan.makePartialFileURL,
                prefetchFullTrack: plan.prefetchFullTrack,
                expectedByteCount: plan.expectedByteCount,
                onComplete: plan.onComplete
            )
        }
        itemID = UUID()
        initialPosition = max(0, position)
        currentSeekAnchor = max(0, position)
        isLoading = true
        operation = "load"
        operationStarted = ProcessInfo.processInfo.systemUptime
        AppLogger.playback.notice("stream.load.request")
        let identity = itemID

        if url.isFileURL && channelMix == .standard {
            preparation = Task { [weak self] in
                await Task.yield()
                guard !Task.isCancelled, let self, self.itemID == identity else { return }
                self.preparation = nil
                let file: AVAudioFile
                do {
                    file = try AVAudioFile(forReading: url)
                } catch {
                    if FileManager.default.fileExists(atPath: url.path) {
                        AppLogger.playback.notice("stream.local.fallback_ffmpeg")
                        self.startFFmpegPlayback(url: url, identity: identity)
                    } else {
                        self.failPreparation(error)
                    }
                    return
                }
                do {
                    let startAt = self.initialPosition ?? 0
                    self.initialPosition = nil
                    let node = try LocalFilePlaybackNode(file: file, graph: self.graph, volume: self.volume, initialPosition: startAt)
                    node.onEnded = { [weak self] in
                        guard let self, self.itemID == identity else { return }
                        self.wantsPlayback = false
                        self.onChange?()
                        self.onEnded?()
                    }
                    node.onFailure = { [weak self] error in self?.failPreparation(error) }
                    self.localNode = node
                    self.isLoading = false
                    if self.wantsPlayback { node.play() }
                    guard self.error == nil else { return }
                    AppLogger.playback.notice("stream.\(self.operation, privacy: .public).ready elapsed_ms=\((ProcessInfo.processInfo.systemUptime - self.operationStarted) * 1000) position=\(node.currentTime ?? 0)")
                    self.finishReadiness(.success(()))
                    self.onChange?()
                } catch {
                    self.failPreparation(error)
                }
            }
            return
        }

        preparation = Task { [weak self] in
            guard !Task.isCancelled, let self, self.itemID == identity else { return }
            self.preparation = nil
            self.startFFmpegPlayback(url: url, identity: identity)
        }
    }

    private func startFFmpegPlayback(url: URL, identity: UUID?) {
        guard self.itemID == identity else { return }
        let mixMode: FFmpegChannelMixMode = switch self.channelMix {
        case .standard:
            .stereo
        case .fourChannelSingAlong(let initialLevel):
            .fourChannelSingAlong(initialVocalLevel: self.pendingVocalLevel ?? initialLevel)
        }
        let player = FFmpegStreamPlayer(
            bufferSizeInSeconds: 8,
            startupBufferSeconds: Self.startupBuffer,
            channelMixMode: mixMode,
            sampleRate: SharedAudioGraph.renderSampleRate
        )
        if let pendingVocal = self.pendingVocalLevel, self.channelMix != .standard {
            player.vocalVolume = pendingVocal
        }
        let renderFormat = player.renderAudioFormat
        let nodeFormat = AVAudioFormat(
            standardFormatWithSampleRate: renderFormat.sampleRate,
            channels: renderFormat.channelCount
        ) ?? renderFormat
        let gate = StreamRenderGate(player: player, sourceFormat: renderFormat, graph: self.graph)
        let node = Self.makeSourceNode(gate: gate, format: renderFormat)
        node.volume = self.volume
        do {
            self.streamEffects = try self.graph.attachPlaybackNode(node, format: nodeFormat, volume: self.volume)
            if self.streamEffects != nil { node.volume = 1 }
        } catch {
            self.failPreparation(error)
            return
        }
        self.sourceNode = node
        self.renderGate = gate
        self.audio = player
        player.volume = 1

        let startAt = self.initialPosition ?? 0
        self.initialPosition = nil

        player.onStateChanged = { [weak self, weak player] newState in
            Task { @PlaybackAudioActor [weak self, weak player] in
                guard let self, let player, self.audio === player else { return }
                self.handleStateChanged(player: player, newState: newState)
            }
        }
        player.onFinished = { [weak self, weak player] progress in
            Task { @PlaybackAudioActor [weak self, weak player] in
                guard let self, let player, self.audio === player else { return }
                self.handleDidFinishPlaying(progress: progress)
            }
        }
        player.onError = { [weak self, weak player] error in
            Task { @PlaybackAudioActor [weak self, weak player] in
                guard let self, let player, self.audio === player else { return }
                self.handleUnexpectedError(error)
            }
        }

        if self.wantsPlayback {
            guard self.startGraph() else { return }
            gate.activate(startHostTime: 0)
        }
        self.observeStandbyBuffer(player)
        player.play(
            url: url,
            initialPosition: startAt,
            startPlaying: self.wantsPlayback,
            cacheConfig: self.streamCacheConfig ?? .init()
        )
    }

    private func observeStandbyBuffer(_ player: FFmpegStreamPlayer) {
        guard !wantsPlayback, let identity = itemID else { return }
        let notification = StandbyBufferNotification()
        player.onBufferedDurationChanged = { [weak self] duration in
            guard duration >= Self.startupBuffer, notification.claim() else { return }
            Task { @PlaybackAudioActor [weak self] in
                guard let self, self.itemID == identity else { return }
                self.finishStandbyIfReady()
            }
        }
    }

    private func finishStandbyIfReady() {
        guard !wantsPlayback, isLoading, isReadyForHandoff() else { return }
        audio?.onBufferedDurationChanged = nil
        isLoading = false
        audio?.volume = 1
        AppLogger.playback.notice("stream.standby.ready elapsed_ms=\((ProcessInfo.processInfo.systemUptime - self.operationStarted) * 1000) buffered_s=\(self.audio?.bufferedDuration ?? 0)")
        finishReadiness(.success(()))
        onChange?()
    }

    private func failPreparation(_ error: Error) {
        AppLogger.failure(AppLogger.playback, "deck.prepare", error: error)
        self.error = error
        audio?.onBufferedDurationChanged = nil
        renderGate?.deactivate()
        isLoading = false
        wantsPlayback = false
        finishReadiness(.failure(error))
        onChange?()
    }

    nonisolated private static func makeSourceNode(gate: StreamRenderGate, format: AVAudioFormat) -> AVAudioSourceNode {
        AVAudioSourceNode(format: format) { _, timestamp, frameCount, outputData in
            gate.render(timestamp: timestamp, frameCount: frameCount, outputData: outputData)
        }
    }

    func play(atHostTime hostTime: UInt64? = nil) {
        wantsPlayback = true
        if let localNode {
            localNode.play(atHostTime: hostTime)
            onChange?()
            return
        }
        guard let audio else { return }
        audio.onBufferedDurationChanged = nil
        if let pausedPosition {
            seek(to: pausedPosition, scheduledHostTime: hostTime ?? 0)
            return
        }
        guard startGraph() else { return }
        renderGate?.activate(startHostTime: hostTime ?? 0)
        audio.resumeAfterSeek = true
        if audio.state == .stopped { seek(to: 0, scheduledHostTime: hostTime ?? 0) }
        audio.resume()
        startStreamOutputIfReady()
    }

    @discardableResult
    private func startGraph() -> Bool {
        do {
            try graph.ensureEngineRunning()
            return true
        } catch {
            failPreparation(error)
            return false
        }
    }

    // The decoder can still be buffering after play/resume. Prime only once it can render.
    private func startStreamOutputIfReady() {
        guard wantsPlayback, let audio, audio.state == .playing, !audio.isSeeking,
              !graph.spatialOutput.isRunning else { return }
        do {
            try graph.startIfNeeded()
        } catch {
            failPreparation(error)
        }
    }

    func recoverAfterConfigurationChange() {
        if let localNode {
            localNode.recoverAfterConfigurationChange()
        } else if let sourceNode {
            streamEffects = graph.currentEffects(for: sourceNode)
            if streamEffects == nil { sourceNode.volume = volume }
            if wantsPlayback, audio != nil {
                renderGate?.deactivate()
                if startGraph() { resumeStreamRendering() }
            }
        } else if wantsPlayback, audio != nil {
            renderGate?.deactivate()
            if startGraph() { resumeStreamRendering() }
        }
    }

    var needsAutoMixAttachment: Bool {
        if let localNode { return localNode.needsAutoMixAttachment }
        return streamEffects == nil && sourceNode != nil && audio != nil
    }

    func suspendForGraphReconfiguration() {
        if let localNode {
            localNode.suspendForGraphReconfiguration()
            return
        }
        renderGate?.deactivate()
    }

    func attachAutoMixWhileStopped() {
        guard graph.autoMixEnabled else { return }
        if let localNode {
            localNode.attachAutoMixWhileStopped()
            return
        }
        guard streamEffects == nil, let sourceNode, let audio else { return }
        let renderFormat = audio.renderAudioFormat
        let nodeFormat = AVAudioFormat(
            standardFormatWithSampleRate: renderFormat.sampleRate,
            channels: renderFormat.channelCount
        ) ?? renderFormat
        do {
            let attached = try graph.hotAttachAutoMix(sourceNode, format: nodeFormat, volume: volume)
            streamEffects = attached
            sourceNode.volume = 1
        } catch {
            AppLogger.failure(AppLogger.playback, "automix.hot_attach.stream", error: error)
            sourceNode.volume = volume
        }
    }

    func resumeAfterGraphReconfiguration() {
        if let localNode {
            localNode.resumeAfterGraphReconfiguration()
            return
        }
        if wantsPlayback, audio != nil, startGraph() {
            resumeStreamRendering()
        }
    }

    private func resumeStreamRendering() {
        renderGate?.activate(startHostTime: 0)
        startStreamOutputIfReady()
    }

    func attachAutoMixIfNeeded() {
        guard graph.autoMixEnabled, needsAutoMixAttachment else { return }
        suspendForGraphReconfiguration()
        graph.stopForReconfiguration()
        attachAutoMixWhileStopped()
        graph.withEngineLock { graph.engine.prepare() }
        resumeAfterGraphReconfiguration()
    }

    func matchesLocalFile(standardizedPaths: Set<String>) -> Bool {
        if let source, source.isFileURL, standardizedPaths.contains(source.standardizedFileURL.path) {
            return true
        }
        if let nodeURL = localNode?.fileURL, standardizedPaths.contains(nodeURL.standardizedFileURL.path) {
            return true
        }
        if let stagedURL = stagedNode?.fileURL, standardizedPaths.contains(stagedURL.standardizedFileURL.path) {
            return true
        }
        if let mixURL = autoMixFile?.url, standardizedPaths.contains(mixURL.standardizedFileURL.path) {
            return true
        }
        return false
    }

    func setOutputHeld(_ held: Bool) {
        audio?.setOutputHeld(held)
    }

    func pause(at position: Double? = nil) {
        let wasPlaying = wantsPlayback
        if wasPlaying, localNode == nil, finishedPosition == nil {
            if let position, position.isFinite {
                pausedPosition = max(0, position)
            } else if graph.bufferedLeadSeconds > 0 {
                pausedPosition = currentPlaybackTime
            }
        }
        cancelStreamDrain()
        wantsPlayback = false
        renderGate?.deactivate()
        if let localNode {
            localNode.pause(at: position)
            onChange?()
            return
        }
        audio?.resumeAfterSeek = false
        if wasPlaying, !isLoading { audio?.pause() }
        if let audio, isLoading {
            observeStandbyBuffer(audio)
            finishStandbyIfReady()
        }
    }

    func seek(to seconds: Double, scheduledHostTime: UInt64 = 0) {
        guard itemID != nil else { return }
        cancelStreamDrain()
        pausedPosition = nil
        seekCount += 1
        operation = "seek"
        operationStarted = ProcessInfo.processInfo.systemUptime
        AppLogger.playback.notice("stream.seek.request target=\(seconds)")
        if let localNode {
            localNode.seek(to: seconds)
            AppLogger.playback.notice("stream.seek.ready elapsed_ms=\((ProcessInfo.processInfo.systemUptime - self.operationStarted) * 1000) position=\(localNode.currentTime ?? 0)")
            onChange?()
            return
        }
        guard let audio else {
            initialPosition = seconds
            currentSeekAnchor = max(0, seconds)
            return
        }
        finishedPosition = nil
        currentSeekAnchor = max(0, seconds)
        isLoading = true
        if (audio.state == .stopped || audio.state == .error), let source {
            if wantsPlayback {
                guard startGraph() else { return }
                renderGate?.activate(startHostTime: scheduledHostTime)
            }
            observeStandbyBuffer(audio)
            audio.play(
                url: source,
                initialPosition: max(0, seconds),
                startPlaying: wantsPlayback,
                cacheConfig: streamCacheConfig ?? .init()
            )
        } else {
            if wantsPlayback {
                guard startGraph() else { return }
                renderGate?.activate(startHostTime: scheduledHostTime)
            }
            audio.seek(to: seconds, resumeAfterSeek: wantsPlayback)
            observeStandbyBuffer(audio)
            finishStandbyIfReady()
        }
    }

    func stageAutoMixFile(_ file: AutoMixFileLease, at position: Double) throws {
        guard let streamEffects, !wantsPlayback, localNode == nil, file.access.isValid else {
            throw AutoMixAnalysisError.graphUnavailable
        }
        removeStagedAutoMixFile()
        let audioFile = try AVAudioFile(forReading: file.url)
        guard audioFile.processingFormat.sampleRate > 0, audioFile.length > 0,
              position >= 0, position < Double(audioFile.length) / audioFile.processingFormat.sampleRate else {
            throw AutoMixAnalysisError.invalidAudioBuffer
        }
        stagedNode = try LocalFilePlaybackNode(file: audioFile, graph: graph, volume: volume,
                                               initialPosition: position, sharedEffects: streamEffects)
        autoMixFile = file
    }

    func scheduleStagedAutoMixFile(at hostTime: UInt64) -> Bool {
        guard let stagedNode, autoMixFile?.access.isValid == true else { return false }
        stagedNode.play(atHostTime: hostTime)
        guard stagedNode.isPlaying else { return false }
        stagedNode.onEnded = { [weak self, weak stagedNode] in
            guard let self, let stagedNode, self.localNode === stagedNode else { return }
            self.wantsPlayback = false
            self.onChange?()
            self.onEnded?()
        }
        stagedNode.onFailure = { [weak self] error in self?.failPreparation(error) }
        renderGate?.deactivate()
        cancelStreamDrain()
        self.stagedNode = nil
        localNode = stagedNode
        usesAutoMixFile = true
        wantsPlayback = true
        isLoading = false
        error = nil
        return true
    }

    func removeStagedAutoMixFile() {
        stagedNode?.stopAndClean()
        stagedNode = nil
        if usesAutoMixFile {
            localNode?.stopAndClean()
            localNode = nil
            usesAutoMixFile = false
            wantsPlayback = false
            isLoading = !isReadyForHandoff()
        }
        autoMixFile = nil
    }

    func commitStagedAutoMixFile() {
        guard usesAutoMixFile else { return }
        renderGate?.detach()
        if let sourceNode, localNode?.takeOverAutoMixEffects(replacing: sourceNode) == true {
            self.sourceNode = nil
            streamEffects = nil
            renderGate = nil
        }
        audio?.onBufferedDurationChanged = nil
        audio?.onStateChanged = nil
        audio?.onFinished = nil
        audio?.onError = nil
        audio?.stop()
        audio = nil
    }

    var autoMixDuration: Double? { stagedNode?.duration ?? localNode?.duration }
    var autoMixSampleRate: Double? { stagedNode?.sampleRate ?? localNode?.sampleRate }
    var streamRenderSampleRate: Double? { audio?.renderAudioFormat.sampleRate }

    func clear() {
        cancelStreamDrain()
        preparation?.cancel(); preparation = nil
        finishReadiness(.failure(CancellationError()))
        effects?.silence()
        removeStagedAutoMixFile()
        localNode?.stopAndClean(); localNode = nil
        renderGate?.detach(); renderGate = nil
        if let sourceNode {
            graph.detach(sourceNode)
            graph.releaseAutoMix(sourceNode)
            self.sourceNode = nil
            streamEffects = nil
        }
        audio?.onBufferedDurationChanged = nil
        audio?.onStateChanged = nil
        audio?.onFinished = nil
        audio?.onError = nil
        audio?.stop()
        audio = nil
        itemID = nil
        seekCount = 0
        source = nil
        channelMix = .standard
        pendingVocalLevel = nil
        streamCacheConfig = nil
        initialPosition = nil
        pausedPosition = nil
        currentSeekAnchor = 0
        finishedPosition = nil
        wantsPlayback = false
        isLoading = false
        error = nil
    }

    func waitUntilReady() async throws {
        let waiter = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else if let error { continuation.resume(throwing: error) }
                else if !isLoading { continuation.resume() }
                else { readiness[waiter] = continuation }
            }
        } onCancel: {
            Task { @PlaybackAudioActor [weak self] in
                self?.readiness.removeValue(forKey: waiter)?.resume(throwing: CancellationError())
            }
        }
    }

    private func finishReadiness(_ result: Result<Void, Error>) {
        let pending = readiness.values
        readiness.removeAll()
        for continuation in pending { continuation.resume(with: result) }
    }

    private func handleStateChanged(player: FFmpegStreamPlayer, newState: FFmpegPlayerState) {
        guard !usesAutoMixFile, error == nil else { return }
        switch newState {
        case .playing:
            guard !player.isSeeking, player.state == .playing else { return }
            let wasLoading = isLoading
            isLoading = false
            if wasLoading {
                AppLogger.playback.notice("stream.\(self.operation, privacy: .public).ready elapsed_ms=\((ProcessInfo.processInfo.systemUptime - self.operationStarted) * 1000) position=\(player.progress)")
            }
            if !wantsPlayback {
                renderGate?.deactivate()
                player.pause()
            }
            player.volume = 1
            if streamEffects == nil { sourceNode?.volume = volume }
            startStreamOutputIfReady()
            finishReadiness(.success(()))
        case .paused:
            guard !player.isSeeking, player.state == .paused else { return }
            if wantsPlayback {
                player.resume()
            } else {
                finishStandbyIfReady()
                if isLoading, let duration = playbackDuration, player.progress >= duration - 0.05 {
                    audio?.onBufferedDurationChanged = nil
                    isLoading = false
                    audio?.volume = 1
                    finishReadiness(.success(()))
                }
            }
        case .buffering:
            guard player.state == .buffering else { return }
            if wantsPlayback || player.isSeeking { isLoading = true }
        default:
            if newState == .stopped, player.hasReachedEOF, wantsPlayback {
                return
            }
            break
        }
        onChange?()
    }

    private func handleDidFinishPlaying(progress: Double) {
        guard !usesAutoMixFile else { return }
        isLoading = false
        finishReadiness(.success(()))
        if wantsPlayback,
           graph.engine.isInManualRenderingMode,
           graph.spatialOutput.isRunning {
            let (endEngineSample, lead, clockGen): (AVAudioFramePosition, Double, UInt64) = graph.withEngineLock {
                (graph.engine.manualRenderingSampleTime, graph.bufferedLeadSeconds, graph.clockGeneration)
            }
            if lead > 0.015 {
                cancelStreamDrain()
                let identity = itemID
                streamDrainState = (finalProgress: progress, endEngineSample: endEngineSample, clockGeneration: clockGen)
                let deadline = ContinuousClock.now + .seconds(min(1.2, lead + 0.35))
                streamDrainTask = Task { @PlaybackAudioActor [weak self] in
                    while !Task.isCancelled {
                        guard let self,
                              self.itemID == identity,
                              !self.usesAutoMixFile,
                              self.wantsPlayback,
                              let activeDrain = self.streamDrainState,
                              activeDrain.clockGeneration == self.graph.clockGeneration else { return }
                        let remaining = self.remainingStreamAudibleTailSeconds(
                            endEngineSample: activeDrain.endEngineSample,
                            clockGeneration: activeDrain.clockGeneration
                        )
                        if remaining <= 0.008 || ContinuousClock.now >= deadline {
                            self.streamDrainTask = nil
                            self.streamDrainState = nil
                            self.finishedPosition = progress
                            self.wantsPlayback = false
                            self.onChange?()
                            self.onEnded?()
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
        cancelStreamDrain()
        finishedPosition = progress
        wantsPlayback = false
        onChange?()
        onEnded?()
    }

    private func handleUnexpectedError(_ error: Error) {
        guard !usesAutoMixFile else { return }
        AppLogger.failure(AppLogger.playback, "deck.stream.failed", error: error)
        failPreparation(error)
    }
}

private final class StandbyBufferNotification: @unchecked Sendable {
    private let lock = NSLock()
    private var sent = false

    func claim() -> Bool {
        lock.withLock {
            guard !sent else { return false }
            sent = true
            return true
        }
    }
}

final class StreamRenderGate: @unchecked Sendable {
    private let gate = FFAtomicRenderGate()
    private let player: FFmpegStreamPlayer
    private let graph: SharedAudioGraph?
    private let sampleRate: Double
    private let bytesPerFrame: Int
    private let hostTicksPerSecond: Double
    private let secondsPerHostTick: Double

    init(player: FFmpegStreamPlayer, sourceFormat: AVAudioFormat, graph: SharedAudioGraph? = nil) {
        self.player = player
        self.graph = graph
        self.sampleRate = max(1, sourceFormat.sampleRate)
        self.bytesPerFrame = max(1, Int(sourceFormat.streamDescription.pointee.mBytesPerFrame))
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let denom = max(1, Double(timebase.denom))
        let numer = max(1, Double(timebase.numer))
        self.secondsPerHostTick = (numer / denom) * 1e-9
        self.hostTicksPerSecond = (denom / numer) * 1e9
    }

    func activate(startHostTime: UInt64) {
        gate.activate(startHostTime: startHostTime)
    }

    func updateStartHostTime(_ startHostTime: UInt64) {
        gate.updateStartHostTimeIfPending(startHostTime)
    }

    func deactivate() {
        gate.deactivate()
    }

    func detach() {
        gate.deactivate()
    }

    private static func zeroBuffers(_ outputData: UnsafeMutablePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(outputData)
        for index in 0..<buffers.count {
            if let data = buffers[index].mData {
                memset(data, 0, Int(buffers[index].mDataByteSize))
            }
        }
    }

    func render(
        timestamp: UnsafePointer<AudioTimeStamp>,
        frameCount: AVAudioFrameCount,
        outputData: UnsafeMutablePointer<AudioBufferList>
    ) -> OSStatus {
        let (active, targetHostTime) = gate.load()
        guard active else {
            Self.zeroBuffers(outputData)
            return noErr
        }
        let hasValidHostTime: Bool
        let sliceStart: UInt64
        if timestamp.pointee.mFlags.contains(.hostTimeValid) {
            hasValidHostTime = true
            sliceStart = timestamp.pointee.mHostTime
        } else {
            if let mapped = graph?.currentRenderSliceHostTime() {
                hasValidHostTime = true
                sliceStart = mapped
            } else if timestamp.pointee.mFlags.contains(.sampleTimeValid),
                      let mapped = graph?.hostTime(
                          forNodeSampleTime: AVAudioFramePosition(timestamp.pointee.mSampleTime.rounded()),
                          sampleRate: sampleRate
                      ) {
                hasValidHostTime = true
                sliceStart = mapped
            } else {
                hasValidHostTime = false
                sliceStart = 0
            }
        }
        var skipFrames: AVAudioFrameCount = 0
        if targetHostTime > 0 {
            if hasValidHostTime {
                let sliceDuration = UInt64((Double(frameCount) / sampleRate * hostTicksPerSecond).rounded())
                if sliceStart &+ sliceDuration <= targetHostTime {
                    Self.zeroBuffers(outputData)
                    return noErr
                }
                gate.clearStartHostTimeIfReached(sliceStart &+ sliceDuration)
                if sliceStart < targetHostTime {
                    let delaySeconds = Double(targetHostTime - sliceStart) * secondsPerHostTick
                    skipFrames = min(frameCount, AVAudioFrameCount((delaySeconds * sampleRate).rounded()))
                }
            } else if graph != nil, timestamp.pointee.mFlags.contains(.sampleTimeValid) {
                Self.zeroBuffers(outputData)
                return noErr
            } else {
                gate.clearStartHostTime(matching: targetHostTime)
            }
        }

        let renderFrames = frameCount - skipFrames
        guard renderFrames > 0 else {
            Self.zeroBuffers(outputData)
            return noErr
        }

        if skipFrames == 0 {
            let status = player.renderExternal(
                inNumberFrames: frameCount,
                ioData: outputData,
                sliceStartHostTime: sliceStart,
                hostTicksPerSecond: hostTicksPerSecond
            )
            if status != noErr { Self.zeroBuffers(outputData) }
            return status
        }
        Self.zeroBuffers(outputData)
        let delayedStart = hasValidHostTime
            ? sliceStart &+ UInt64((Double(skipFrames) / sampleRate * hostTicksPerSecond).rounded())
            : 0
        let ticksPerSecond = hostTicksPerSecond
        return Self.renderDelayedSlice(into: outputData, frameCount: renderFrames, skipping: skipFrames,
                                       bytesPerFrame: bytesPerFrame) { frames, buffer in
            player.renderExternal(
                inNumberFrames: frames,
                ioData: buffer,
                sliceStartHostTime: delayedStart,
                hostTicksPerSecond: ticksPerSecond
            )
        }
    }

    static func renderDelayedSlice(into outputData: UnsafeMutablePointer<AudioBufferList>,
                                   frameCount: AVAudioFrameCount, skipping skipFrames: AVAudioFrameCount,
                                   bytesPerFrame: Int,
                                   render: (AVAudioFrameCount, UnsafeMutablePointer<AudioBufferList>) -> OSStatus) -> OSStatus {
        let byteCount = Int(frameCount) * bytesPerFrame
        let prefixBytes = Int(skipFrames) * bytesPerFrame
        let output = outputData.pointee
        guard output.mNumberBuffers == 1, let data = output.mBuffers.mData,
              byteCount + prefixBytes <= Int(output.mBuffers.mDataByteSize) else { return kAudio_ParamError }
        var decoderBuffer = output
        decoderBuffer.mBuffers.mDataByteSize = UInt32(byteCount)
        let status = render(frameCount, &decoderBuffer)
        memmove(data + prefixBytes, data, byteCount)
        memset(data, 0, prefixBytes)
        return status
    }
}
