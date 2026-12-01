@preconcurrency import AVFoundation
@preconcurrency import AudioStreaming
import Foundation

@PlaybackAudioActor final class StreamingPlaybackDeck: NSObject, AudioPlayerDelegate {
    var onChange: (() -> Void)?
    var onEnded: (() -> Void)?
    private(set) var itemID: UUID?
    private(set) var isLoading = false
    private(set) var error: Error?
    private nonisolated let graph: SharedAudioGraph
    private nonisolated static let startupBuffer: TimeInterval = 0.15
    private var preparation: Task<Void, Never>?
    private var operationStarted = ProcessInfo.processInfo.systemUptime
    private var operation = "load"
    private var audio: AudioStreaming.AudioPlayer?
    private var sourceNode: AVAudioSourceNode?
    private var renderGate: StreamRenderGate?
    private var streamEffects: AutoMixEffects?
    private var stagedNode: LocalFilePlaybackNode?
    private(set) var autoMixFile: AutoMixFileLease?
    private var usesAutoMixFile = false

    var isStreamingNetwork: Bool { source?.isFileURL == false && !usesAutoMixFile }

    var effects: AutoMixEffects? { localNode?.effects ?? streamEffects }
    private(set) var localNode: LocalFilePlaybackNode?
    private(set) var source: URL?
    private var initialPosition: Double?
    private var wantsPlayback = false
    private var finishedPosition: Double?
    private var entryID: AudioEntryId?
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
    var rate: Float {
        guard wantsPlayback, graph.engine.isRunning, !isLoading, error == nil else { return 0 }
        if let localNode { return localNode.isPlaying ? 1 : 0 }
        return audio?.state == .playing ? 1 : 0
    }
    var currentPlaybackTime: Double? {
        if let localNode { return localNode.currentTime }
        guard !isLoading else { return nil }
        return finishedPosition ?? audio?.progress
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
        // Keep a reserve for the audible stream, or its entire remaining tail.
        let remaining = playbackDuration.map { max(0, $0 - audio.progress) } ?? .infinity
        return audio.bufferedDuration >= min(3, max(Self.startupBuffer, remaining - 0.05))
    }

    func isReadyForHandoff(bufferedFor seconds: TimeInterval = startupBuffer) -> Bool {
        guard itemID != nil, error == nil else { return false }
        if localNode != nil { return !isLoading }
        // A standby stream has no render clock yet. Inspect decoded samples
        // without briefly playing (and losing) the beginning of the song.
        guard let audio, initialPosition == nil, !audio.isSeeking else { return false }
        let remaining = playbackDuration.map { max(0, $0 - audio.progress) } ?? .infinity
        return audio.bufferedDuration > 0 && audio.bufferedDuration >= min(seconds, remaining)
    }

    func exactEndHostTime() -> UInt64? {
        if let localNode { return localNode.exactEndHostTime() }
        guard rate > 0, let pos = currentPlaybackTime, let dur = playbackDuration,
              dur > pos, let anchor = graph.currentHostTime else { return nil }
        return anchor + AVAudioTime.hostTime(forSeconds: dur - pos)
    }

    func load(url: URL, position: Double = 0) {
        clear()
        source = url; itemID = UUID(); initialPosition = max(0, position); isLoading = true
        operation = "load"; operationStarted = ProcessInfo.processInfo.systemUptime
        AppLogger.playback.notice("stream.load.request")
        let identity = itemID
        if url.isFileURL {
            preparation = Task { [weak self] in
                await Task.yield()
                guard !Task.isCancelled, let self, self.itemID == identity else { return }
                self.preparation = nil
                do {
                    let file = try AVAudioFile(forReading: url)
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
            let player = AudioStreaming.AudioPlayer(
                configuration: AudioPlayerConfiguration(
                    bufferSizeInSeconds: 8,
                    secondsRequiredToStartPlaying: Self.startupBuffer,
                    gracePeriodAfterSeekInSeconds: 0.02
                ),
                externalRenderOutput: true
            )
            let renderFormat = player.renderAudioFormat
            let nodeFormat = AVAudioFormat(
                standardFormatWithSampleRate: renderFormat.sampleRate,
                channels: renderFormat.channelCount
            ) ?? renderFormat
            let gate = StreamRenderGate(player: player, sourceFormat: renderFormat)
            // AVAudioSourceNode converts packed decoder PCM to the graph's planar format.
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
            player.delegate = self
            if self.wantsPlayback {
                guard self.startGraph() else { return }
                gate.activate(startHostTime: 0)
            }
            self.observeStandbyBuffer(player)
            player.play(url: url)
        }
    }
    private func observeStandbyBuffer(_ player: AudioStreaming.AudioPlayer) {
        guard !wantsPlayback, let identity = itemID else { return }
        let notification = StandbyBufferNotification()
        player.bufferedFramesDidChange = { [weak self] duration in
            guard duration >= Self.startupBuffer, notification.claim() else { return }
            Task { @PlaybackAudioActor [weak self] in
                guard let self, self.itemID == identity else { return }
                self.finishStandbyIfReady()
            }
        }
    }

    private func finishStandbyIfReady() {
        guard !wantsPlayback, isLoading, isReadyForHandoff() else { return }
        audio?.bufferedFramesDidChange = nil
        isLoading = false
        audio?.volume = 1
        finishReadiness(.success(()))
        onChange?()
    }

    private func failPreparation(_ error: Error) {
        AppLogger.failure(AppLogger.playback, "deck.prepare", error: error)
        self.error = error
        audio?.bufferedFramesDidChange = nil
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
        audio.bufferedFramesDidChange = nil
        guard startGraph() else { return }
        renderGate?.activate(startHostTime: hostTime ?? 0)
        audio.resumeAfterSeek = true
        if audio.state == .stopped { seek(to: 0) }
        audio.resume()
    }
    @discardableResult
    private func startGraph() -> Bool {
        do {
            try graph.startIfNeeded()
            return true
        } catch {
            failPreparation(error)
            return false
        }
    }

    func recoverAfterConfigurationChange() {
        if let localNode {
            localNode.recoverAfterConfigurationChange()
        } else if wantsPlayback, audio != nil {
            renderGate?.deactivate()
            if startGraph() { renderGate?.activate(startHostTime: 0) }
        }
    }

    func pause() {
        let wasPlaying = wantsPlayback
        wantsPlayback = false
        renderGate?.deactivate()
        if let localNode {
            localNode.pause()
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
    func seek(to seconds: Double) {
        guard itemID != nil else { return }
        operation = "seek"; operationStarted = ProcessInfo.processInfo.systemUptime
        AppLogger.playback.notice("stream.seek.request target=\(seconds)")
        if let localNode {
            localNode.seek(to: seconds)
            AppLogger.playback.notice("stream.seek.ready elapsed_ms=\((ProcessInfo.processInfo.systemUptime - self.operationStarted) * 1000) position=\(localNode.currentTime ?? 0)")
            onChange?()
            return
        }
        guard let audio else { initialPosition = seconds; return }
        finishedPosition = nil; isLoading = true; audio.volume = 0
        if initialPosition != nil { initialPosition = seconds }
        else if audio.state == .stopped, let source {
            initialPosition = seconds
            observeStandbyBuffer(audio)
            audio.play(url: source)
        } else {
            audio.seek(to: seconds, resumeAfterSeek: wantsPlayback)
            observeStandbyBuffer(audio)
            audio.resume()
            finishStandbyIfReady()
        }
    }
    /// Both sources feed the same silent standby rack. The stream remains buffered
    /// and is available until the cached node has actually been scheduled.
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
        audio?.bufferedFramesDidChange = nil
        audio?.delegate = nil
        audio?.stop()
        audio = nil
    }

    var autoMixDuration: Double? { stagedNode?.duration ?? localNode?.duration }

    func clear() {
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
        audio?.bufferedFramesDidChange = nil
        audio?.delegate = nil; audio?.stop(); audio = nil
        itemID = nil; source = nil; initialPosition = nil; finishedPosition = nil
        entryID = nil; wantsPlayback = false; isLoading = false; error = nil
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
    nonisolated func audioPlayerDidStartPlaying(player: AudioStreaming.AudioPlayer, with entryId: AudioEntryId) {
        let playerBox = UncheckedSendableBox(value: player)
        let entryBox = UncheckedSendableBox(value: entryId)
        Task { @PlaybackAudioActor [weak self] in
            self?.handleDidStartPlaying(player: playerBox.value, entryId: entryBox.value)
        }
    }
    private func handleDidStartPlaying(player: AudioStreaming.AudioPlayer, entryId: AudioEntryId) {
        guard player === audio, !usesAutoMixFile else { return }
        entryID = entryId
        guard let position = initialPosition else { return }
        initialPosition = nil
        if position > 0 {
            player.seek(to: position, resumeAfterSeek: wantsPlayback)
            observeStandbyBuffer(player)
            finishStandbyIfReady()
        } else {
            finishStandbyIfReady()
        }
    }
    nonisolated func audioPlayerStateChanged(player: AudioStreaming.AudioPlayer, with newState: AudioPlayerState, previous: AudioPlayerState) {
        let playerBox = UncheckedSendableBox(value: player)
        let stateBox = UncheckedSendableBox(value: newState)
        Task { @PlaybackAudioActor [weak self] in
            self?.handleStateChanged(player: playerBox.value, newState: stateBox.value)
        }
    }
    private func handleStateChanged(player: AudioStreaming.AudioPlayer, newState: AudioPlayerState) {
        guard player === audio, !usesAutoMixFile, error == nil else { return }
        switch newState {
        case .playing:
            guard initialPosition == nil, !player.isSeeking, player.state == .playing else { return }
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
            finishReadiness(.success(()))
        case .paused:
            guard initialPosition == nil, !player.isSeeking, player.state == .paused else { return }
            if wantsPlayback { player.resume() }
            else { finishStandbyIfReady() }
        case .bufferring, .running:
            guard player.state == newState else { return }
            if wantsPlayback || player.isSeeking { isLoading = true }
        default: break
        }
        onChange?()
    }
    nonisolated func audioPlayerDidFinishPlaying(player: AudioStreaming.AudioPlayer, entryId: AudioEntryId, stopReason: AudioPlayerStopReason, progress: Double, duration: Double) {
        let playerBox = UncheckedSendableBox(value: player)
        let entryBox = UncheckedSendableBox(value: entryId)
        let reasonBox = UncheckedSendableBox(value: stopReason)
        Task { @PlaybackAudioActor [weak self] in
            self?.handleDidFinishPlaying(player: playerBox.value, entryId: entryBox.value, stopReason: reasonBox.value, progress: progress)
        }
    }
    private func handleDidFinishPlaying(player: AudioStreaming.AudioPlayer, entryId: AudioEntryId, stopReason: AudioPlayerStopReason, progress: Double) {
        guard player === audio, !usesAutoMixFile, self.entryID == entryId, stopReason == .eof else { return }
        finishedPosition = progress; isLoading = false; wantsPlayback = false
        finishReadiness(.success(()))
        onChange?(); onEnded?()
    }
    nonisolated func audioPlayerUnexpectedError(player: AudioStreaming.AudioPlayer, error: AudioPlayerError) {
        let playerBox = UncheckedSendableBox(value: player)
        let errorBox = UncheckedSendableBox(value: error)
        Task { @PlaybackAudioActor [weak self] in
            self?.handleUnexpectedError(player: playerBox.value, error: errorBox.value)
        }
    }
    private func handleUnexpectedError(player: AudioStreaming.AudioPlayer, error: AudioPlayerError) {
        guard player === audio, !usesAutoMixFile else { return }
        AppLogger.failure(AppLogger.playback, "deck.stream.failed", error: error)
        failPreparation(error)
    }
    nonisolated func audioPlayerDidFinishBuffering(player: AudioStreaming.AudioPlayer, with entryId: AudioEntryId) {
        let playerBox = UncheckedSendableBox(value: player)
        let entryBox = UncheckedSendableBox(value: entryId)
        Task { @PlaybackAudioActor [weak self] in
            guard let self, self.audio === playerBox.value, self.entryID == entryBox.value else { return }
            self.finishStandbyIfReady()
        }
    }
    nonisolated func audioPlayerDidCancel(player: AudioStreaming.AudioPlayer, queuedItems: [AudioEntryId]) {}
    nonisolated func audioPlayerDidReadMetadata(player: AudioStreaming.AudioPlayer, metadata: [String: String]) {}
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

private struct UncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
}

final class StreamRenderGate: @unchecked Sendable {
    private let lock = NSLock()
    private var player: AudioStreaming.AudioPlayer?
    private var isActive = false
    private var startHostTime: UInt64 = 0
    private let sampleRate: Double
    private let bytesPerFrame: Int

    init(player: AudioStreaming.AudioPlayer, sourceFormat: AVAudioFormat) {
        self.player = player
        self.sampleRate = max(1, sourceFormat.sampleRate)
        self.bytesPerFrame = max(1, Int(sourceFormat.streamDescription.pointee.mBytesPerFrame))
    }

    func activate(startHostTime: UInt64) {
        lock.lock()
        isActive = true
        self.startHostTime = startHostTime
        lock.unlock()
    }

    func deactivate() {
        lock.lock()
        isActive = false
        startHostTime = 0
        lock.unlock()
    }

    func detach() {
        lock.lock()
        isActive = false
        startHostTime = 0
        player = nil
        lock.unlock()
    }

    func render(
        timestamp: UnsafePointer<AudioTimeStamp>,
        frameCount: AVAudioFrameCount,
        outputData: UnsafeMutablePointer<AudioBufferList>
    ) -> OSStatus {
        let buffers = UnsafeMutableAudioBufferListPointer(outputData)
        for index in 0..<buffers.count {
            if let data = buffers[index].mData {
                memset(data, 0, Int(buffers[index].mDataByteSize))
            }
        }

        lock.lock()
        let activePlayer = player
        let active = isActive
        let targetHostTime = startHostTime
        lock.unlock()
        guard active, let activePlayer else { return noErr }

        var skipFrames: AVAudioFrameCount = 0
        if targetHostTime > 0 {
            let sliceStart = timestamp.pointee.mHostTime
            let sliceDuration = AVAudioTime.hostTime(forSeconds: Double(frameCount) / sampleRate)
            if sliceStart + sliceDuration <= targetHostTime {
                return noErr
            }
            lock.lock()
            startHostTime = 0
            lock.unlock()
            if sliceStart < targetHostTime {
                let delaySeconds = AVAudioTime.seconds(forHostTime: targetHostTime - sliceStart)
                skipFrames = min(frameCount, AVAudioFrameCount((delaySeconds * sampleRate).rounded()))
            }
        }

        let renderFrames = frameCount - skipFrames
        guard renderFrames > 0 else { return noErr }

        if skipFrames == 0 {
            return activePlayer.renderExternal(inNumberFrames: frameCount, ioData: outputData)
        }
        return Self.renderDelayedSlice(into: outputData, frameCount: renderFrames, skipping: skipFrames,
                                       bytesPerFrame: bytesPerFrame, render: activePlayer.renderExternal)
    }

    // Only the first host-scheduled slice can include both silence and decoder frames.
    static func renderDelayedSlice(into outputData: UnsafeMutablePointer<AudioBufferList>,
                                   frameCount: AVAudioFrameCount, skipping skipFrames: AVAudioFrameCount,
                                   bytesPerFrame: Int,
                                   render: (AVAudioFrameCount, UnsafeMutablePointer<AudioBufferList>) -> OSStatus) -> OSStatus {
        let byteCount = Int(frameCount) * bytesPerFrame
        let prefixBytes = Int(skipFrames) * bytesPerFrame
        let output = outputData.pointee
        guard output.mNumberBuffers == 1, let data = output.mBuffers.mData,
              byteCount + prefixBytes <= Int(output.mBuffers.mDataByteSize) else { return kAudio_ParamError }
        // Keep the decoder's buffer aligned and shift the one partial slice in place.
        var decoderBuffer = output
        decoderBuffer.mBuffers.mDataByteSize = UInt32(byteCount)
        let status = render(frameCount, &decoderBuffer)
        memmove(data + prefixBytes, data, byteCount)
        memset(data, 0, prefixBytes)
        return status
    }
}
