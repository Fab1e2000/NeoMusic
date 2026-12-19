@preconcurrency import AVFoundation

struct PlaybackDeckState: Sendable {
    let deckID: ObjectIdentifier
    let itemID: UUID?
    let currentPlaybackTime: Double?
    let rate: Float
    let isReady: Bool
    let seekCount: Int
}

struct AutoMixHandoff: Equatable, Sendable {
    let startedAt: TimeInterval
    let outgoingFraction: Double
    var incomingTimeline: PlaybackTimelineAnchor
}

struct PlaybackBackendSnapshot: Sendable {
    let generation: Int
    let sequence: UInt64
    let isLoading: Bool
    let isCrossfading: Bool
    let elapsed: Double?
    let duration: Double?
    let playbackRate: Double
    let isStreamingNetwork: Bool
    let canPreloadNetwork: Bool
    let failedNextURL: URL?
    let error: String?
    let hostTimestamp: TimeInterval
    var autoMixHandoff: AutoMixHandoff? = nil
    var autoMixStatus: String? = nil
}

@PlaybackAudioActor
final class PlaybackAudioBackend {
    nonisolated let graph: SharedAudioGraph
    private(set) var player: StreamingPlaybackDeck!
    private var incoming: StreamingPlaybackDeck!
    private var preparedResource: PlaybackResource?
    private var lastCanPreloadNetwork = false
    private var crossfadeEnabled = false
    private var threshold: AutoMixThreshold = .standard
    private var currentResource: PlaybackResource?
    private var planID: UUID?
    private var transferGate: AutoMixTransferGate?
    private var planAccess: [AutoMixFileAccess] = []
    private var mixRecovery: (hostTime: UInt64, progress: Double)?
    private var planning: Task<Void, Never>?
    private var transition: AutoMixTransitionPlan?
    private var mixStartHostTime: UInt64?
    private var mixHandoff: AutoMixHandoff?
    private var autoMixStatus: String?
    private struct AnalysisInput: Sendable {
        let id: String
        let url: URL
        var lease: AutoMixFileLease? = nil
    }

    private let makePlan: @Sendable (AnalysisInput, AnalysisInput, AutoMixThreshold) async throws -> AutoMixTransitionPlan
    private var fadeStart: Double?
    private(set) var isCrossfading = false
    private var gaplessStart: UInt64?
    private var isGaplessArmed: Bool { gaplessStart != nil }
    private var isPlaying = false
    private var generation = 0
    private var automaticPredecessor: Int?
    private var latestSequence: UInt64 = 0
    private var lastAnchorElapsed: Double = 0
    private var lastAnchorTimestamp: TimeInterval = 0
    private var lastAnchorRate: Double = 0
    private var monitorTask: Task<Void, Never>?
    private var engineConfigurationObserver: NSObjectProtocol?

    var onSnapshot: (@Sendable (PlaybackBackendSnapshot) -> Void)?
    var onAdvanced: (@Sendable (Int, Int, PlaybackBackendSnapshot) -> Void)?
    var onFinished: (@Sendable (Int, PlaybackBackendSnapshot) -> Void)?

    nonisolated init(graph: SharedAudioGraph = SharedAudioGraph(),
                     makePlan override: (@Sendable (String, URL, String, URL, AutoMixThreshold) async throws -> AutoMixTransitionPlan)? = nil) {
        self.graph = graph
        self.makePlan = { outgoing, incoming, threshold in
            if let override { return try await override(outgoing.id, outgoing.url, incoming.id, incoming.url, threshold) }
            async let a = AutoMixAnalysisCache.shared.song(id: outgoing.id, url: outgoing.url, lease: outgoing.lease)
            async let b = AutoMixAnalysisCache.shared.song(id: incoming.id, url: incoming.url, lease: incoming.lease)
            let (outgoingSong, incomingSong) = try await (a, b)
            try Task.checkCancellation()
            return try AutoMixTransitionPlanner.plan(from: outgoingSong, to: incomingSong, threshold: threshold)
        }
    }

    func bootstrap(
        onSnapshot: @escaping @Sendable (PlaybackBackendSnapshot) -> Void,
        onAdvanced: @escaping @Sendable (Int, Int, PlaybackBackendSnapshot) -> Void,
        onFinished: @escaping @Sendable (Int, PlaybackBackendSnapshot) -> Void
    ) {
        self.onSnapshot = onSnapshot
        self.onAdvanced = onAdvanced
        self.onFinished = onFinished
        self.player = StreamingPlaybackDeck(graph: graph)
        self.incoming = StreamingPlaybackDeck(graph: graph)
        bindPlayer()
        engineConfigurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: graph.engine, queue: nil
        ) { [weak self] _ in
            Task { @PlaybackAudioActor [weak self] in self?.recoverAfterConfigurationChange() }
        }
    }

    private func recoverAfterConfigurationChange() {
        guard player.itemID != nil else { return }
        cancelFade()
        cancelGapless()
        discardAutoMix()
        graph.invalidateOutputTap()
        player.recoverAfterConfigurationChange()
        if incoming.itemID != nil {
            incoming.recoverAfterConfigurationChange()
        }
        prepareAutoMix()
        updateMonitorSchedule()
        emitSnapshot(force: true)
    }

    private func bindPlayer() {
        let observed = player
        player.onChange = { [weak self, weak observed] in
            guard let self, self.player === observed else { return }
            if self.isGaplessArmed, self.player.isLoading {
                self.cancelGapless()
            }
            if self.isPlaying, self.player.error != nil, !(self.isCrossfading && self.mixStartHostTime != nil) {
                self.isPlaying = false
                self.player.pause()
                self.incoming.pause()
                self.graph.pause()
                self.stopMonitor()
            }
            self.emitSnapshot(force: true)
            self.updateMonitorSchedule()
        }
        player.onEnded = { [weak self, weak observed] in
            guard let self, self.player === observed, self.isPlaying else { return }
            if self.isCrossfading, self.mixStartHostTime != nil, self.player.localNode == nil {
                return
            }
            if self.preparedResource?.isValid == true, self.incoming.itemID != nil, self.incoming.error == nil {
                if !self.isCrossfading { self.incoming.play() }
                self.finishAutomaticHandoff()
            } else {
                self.isPlaying = false
                self.cancelGapless()
                self.player.pause()
                self.incoming.pause()
                self.graph.pause()
                self.stopMonitor()
                let snapshot = self.makeSnapshot()
                self.onFinished?(self.generation, snapshot)
            }
        }
    }

    private func finishAutomaticHandoff() {
        guard isPlaying else { return }
        let previous = generation
        automaticPredecessor = previous
        generation += 1
        let handoff = promoteIncomingInternal()
        onAdvanced?(previous, generation, makeSnapshot(autoMixHandoff: handoff))
    }

    private func acceptsTransport(generation: Int, sequence: UInt64) -> Bool {
        sequence >= latestSequence
            && (generation == self.generation || generation == automaticPredecessor)
    }

    func load(url: URL, nextURL: URL?, songID: String? = nil, nextSongID: String? = nil, position: Double, generation: Int, sequence: UInt64) {
        load(resource: PlaybackResource(url: url, songID: songID),
             next: nextURL.map { PlaybackResource(url: $0, songID: nextSongID) },
             position: position, generation: generation, sequence: sequence)
    }

    func load(resource: PlaybackResource, next: PlaybackResource?, position: Double, generation: Int, sequence: UInt64) {
        guard generation >= self.generation else { return }
        self.generation = generation
        self.latestSequence = sequence
        stopInternal(resetGeneration: false)
        currentResource = resource
        player.load(url: resource.url, position: max(0, position), streamCache: resource.streamCache)
        prepareNextInternal(next)
        emitSnapshot(force: true)
    }

    func prepareNext(resource: PlaybackResource?, generation: Int, sequence: UInt64) {
        guard generation == self.generation else { return }
        latestSequence = max(latestSequence, sequence)
        prepareNextInternal(resource)
        updateMonitorSchedule()
        emitSnapshot(force: true)
    }

    private func prepareNextInternal(_ resource: PlaybackResource?) {
        // The old deck is being discarded. Rewinding it would schedule
        // another segment immediately before tearing down the node.
        incoming.volume = 0
        player.volume = 1
        fadeStart = nil
        isCrossfading = false
        gaplessStart = nil
        discardAutoMix()
        preparedResource = resource
        if let url = resource?.url, !url.isFileURL || FileManager.default.fileExists(atPath: url.path) {
            incoming.onChange = { [weak self] in
                guard let self, self.incoming.error != nil else { return }
                self.player.volume = 1
                self.incoming.volume = 0
                self.isCrossfading = false
                self.fadeStart = nil
                self.gaplessStart = nil
                self.discardAutoMix()
                self.emitSnapshot(force: true)
            }
            // load clears the previous deck before starting preparation.
            incoming.load(url: url, streamCache: resource?.streamCache)
        } else {
            incoming.clear()
        }
        prepareAutoMix()
    }

    func setCrossfadeEnabled(_ enabled: Bool, sequence: UInt64) {
        latestSequence = max(latestSequence, sequence)
        crossfadeEnabled = enabled
        if mixStartHostTime != nil { return }
        if !enabled {
            cancelFade()
        } else {
            cancelGapless()
        }
        updateMonitorSchedule()
        emitSnapshot(force: true)
    }

    func play(generation: Int, sequence: UInt64) {
        guard acceptsTransport(generation: generation, sequence: sequence) else { return }
        latestSequence = max(latestSequence, sequence)
        guard player.itemID != nil, player.error == nil else {
            emitSnapshot(force: true)
            return
        }
        isPlaying = true
        player.play()
        if isCrossfading { incoming.play() }
        updateMonitorSchedule()
        emitSnapshot(force: true)
    }

    func pause(generation: Int, sequence: UInt64) {
        guard acceptsTransport(generation: generation, sequence: sequence) else { return }
        latestSequence = max(latestSequence, sequence)
        isPlaying = false
        if mixStartHostTime != nil { cancelFade(); discardAutoMix(); prepareAutoMix() }
        cancelGapless()
        player.pause()
        incoming.pause()
        graph.pause()
        stopMonitor()
        emitSnapshot(force: true)
    }

    func seek(to seconds: Double, generation: Int, sequence: UInt64) {
        guard acceptsTransport(generation: generation, sequence: sequence) else { return }
        latestSequence = max(latestSequence, sequence)
        // A seek for the outgoing track still advances the snapshot sequence after automatic handoff.
        guard generation == self.generation else { return }
        guard player.itemID != nil, player.error == nil else {
            emitSnapshot(force: true)
            return
        }
        cancelFade()
        cancelGapless()
        discardAutoMix()
        player.seek(to: max(0, seconds))
        prepareAutoMix()
        updateMonitorSchedule()
        emitSnapshot(force: true)
    }

    func stop(generation: Int, sequence: UInt64) {
        guard generation >= self.generation else { return }
        self.generation = generation
        latestSequence = sequence
        stopInternal(resetGeneration: false)
    }

    private func stopInternal(resetGeneration: Bool) {
        if resetGeneration { generation += 1 }
        automaticPredecessor = nil
        isPlaying = false
        stopMonitor()
        discardAutoMix()
        currentResource = nil
        gaplessStart = nil
        // clear stops the nodes. Pausing first would publish an intermediate
        // position from the outgoing item under the new generation.
        let hadItem = player.itemID != nil || incoming.itemID != nil
        player.clear()
        incoming.clear()
        if hadItem || graph.engine.isRunning { graph.stop() }
        preparedResource = nil
        fadeStart = nil
        isCrossfading = false
    }

    func shutdown() {
        if let engineConfigurationObserver {
            NotificationCenter.default.removeObserver(engineConfigurationObserver)
            self.engineConfigurationObserver = nil
        }
        stopInternal(resetGeneration: true)
        onSnapshot = nil
        onAdvanced = nil
        onFinished = nil
    }

    func advancePrepared(expectedGeneration: Int, nextGeneration: Int, shouldContinuePlaying: Bool, sequence: UInt64) -> Bool {
        guard expectedGeneration == self.generation,
              incoming.itemID != nil, incoming.error == nil,
              let url = preparedResource?.url,
              !url.isFileURL || FileManager.default.fileExists(atPath: url.path) else {
            return false
        }
        automaticPredecessor = nil
        self.generation = nextGeneration
        latestSequence = sequence
        cancelFade()
        cancelGapless()
        discardAutoMix()
        promoteIncomingInternal()
        if shouldContinuePlaying {
            isPlaying = true
            player.play()
        } else {
            isPlaying = false
        }
        updateMonitorSchedule()
        emitSnapshot(force: true)
        return true
    }

    func replaceResource(
        resource: PlaybackResource,
        expectedGeneration: Int,
        nextGeneration: Int,
        sequence: UInt64,
        fallbackElapsed: Double,
        onSwapped: @escaping @MainActor @Sendable (Double) -> Bool
    ) async throws -> PlaybackBackendSnapshot {
        try Task.checkCancellation()
        cancelFade()
        cancelGapless()
        discardAutoMix()
        let candidate = StreamingPlaybackDeck(graph: graph)
        candidate.load(url: resource.url, streamCache: resource.streamCache)
        do {
            try await candidate.waitUntilReady()
        } catch {
            AppLogger.failure(AppLogger.playback, "backend.replacement.prepare", error: error)
            candidate.clear()
            prepareAutoMix()
            throw error
        }
        guard expectedGeneration == self.generation, !Task.isCancelled else {
            candidate.clear()
            throw CancellationError()
        }
        player.pause()
        let nativePosition = player.currentPlaybackTime
        let position: Double = if !isPlaying, let nativePosition, abs(nativePosition - fallbackElapsed) < 0.05 {
            fallbackElapsed
        } else {
            nativePosition ?? fallbackElapsed
        }
        cancelFade()
        cancelGapless()
        player.clear()
        automaticPredecessor = nil
        self.generation = nextGeneration
        latestSequence = max(latestSequence, sequence)
        discardAutoMix()
        player = candidate
        currentResource = resource
        bindPlayer()
        prepareAutoMix()
        player.seek(to: position)

        let swapSequence = latestSequence
        let resume = await onSwapped(position)
        guard self.generation == nextGeneration, player === candidate, !Task.isCancelled else {
            throw CancellationError()
        }
        if latestSequence == swapSequence {
            isPlaying = resume
            if resume {
                player.play()
            } else {
                player.pause()
                graph.pause()
            }
        }
        updateMonitorSchedule()
        try await candidate.waitUntilReady()
        try Task.checkCancellation()
        guard self.generation == nextGeneration, player === candidate else { throw CancellationError() }
        let finalSnapshot = makeSnapshot()
        onSnapshot?(finalSnapshot)
        return finalSnapshot
    }

    @discardableResult
    private func promoteIncomingInternal() -> AutoMixHandoff? {
        var handoff: AutoMixHandoff?
        if mixStartHostTime != nil, let plan = transition {
            player.effects?.silence()
            incoming.effects?.apply(plan, deck: .incoming, progress: 1)
            if isCrossfading {
                handoff = mixHandoff ?? captureAutoMixHandoff(at: ProcessInfo.processInfo.systemUptime)
            }
            incoming.commitStagedAutoMixFile()
        }
        player.clear()
        discardAutoMix(keepIncomingFile: true)
        currentResource = preparedResource
        player = incoming
        incoming = StreamingPlaybackDeck(graph: graph)
        player.volume = 1
        preparedResource = nil
        fadeStart = nil
        isCrossfading = false
        gaplessStart = nil
        bindPlayer()
        if player.error != nil {
            isPlaying = false
            player.pause()
            graph.pause()
            stopMonitor()
        }
        return handoff
    }

    private func cancelFade() {
        incoming.pause()
        if isCrossfading || mixStartHostTime != nil { incoming.seek(to: 0) }
        player.volume = 1
        incoming.volume = 0
        fadeStart = nil
        isCrossfading = false
    }

    private func cancelGapless() {
        guard isGaplessArmed else { return }
        incoming.pause()
        incoming.seek(to: 0)
        gaplessStart = nil
    }

    private func updateMonitorSchedule() {
        guard isPlaying else {
            stopMonitor()
            return
        }
        guard monitorTask == nil else { return }
        monitorTask = Task { @PlaybackAudioActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.isPlaying else { break }
                let interval = self.backgroundMonitorStep()
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    break
                }
            }
            if !Task.isCancelled { self?.monitorTask = nil }
        }
    }

    private func stopMonitor() {
        transferGate?.setAllowed(false)
        monitorTask?.cancel()
        monitorTask = nil
    }

    private func backgroundMonitorStep() -> Duration {
        let wasCrossfading = isCrossfading
        let monitoredDeck = player
        var elapsed = player.currentPlaybackTime
        var duration = player.playbackDuration
        if !updateAutoMix(elapsed: elapsed, duration: duration) {
            updateFade(elapsed: elapsed, duration: duration)
            updateGapless(elapsed: elapsed, duration: duration)
        }
        if player !== monitoredDeck {
            elapsed = player.currentPlaybackTime
            duration = player.playbackDuration
        }
        let now = ProcessInfo.processInfo.systemUptime
        let networkHeadroom = canPreloadNetwork
        publishTransferPermission(headroom: networkHeadroom)

        let rateChangedSignificantly = (effectivePlaybackRate == 0) != (lastAnchorRate == 0)
            || (abs(effectivePlaybackRate - lastAnchorRate) > 0.015 && (now - lastAnchorTimestamp) >= 0.2)
            || abs(effectivePlaybackRate - lastAnchorRate) > 0.08
        var needsPublish = wasCrossfading != isCrossfading || networkHeadroom != lastCanPreloadNetwork
            || rateChangedSignificantly
        if !needsPublish, let elapsed, isPlaying, !player.isLoading {
            let predicted = lastAnchorRate > 0
                ? lastAnchorElapsed + max(0, now - lastAnchorTimestamp) * lastAnchorRate
                : lastAnchorElapsed
            let drift = abs(elapsed - predicted)
            let sinceLastSync = now - lastAnchorTimestamp
            if drift > 0.35 || sinceLastSync >= 5.0 {
                needsPublish = true
            }
        }
        if needsPublish {
            emitSnapshot(force: true)
        }

        if mixStartHostTime != nil { return .milliseconds(20) }
        if isCrossfading {
            return .milliseconds(33)
        }
        if preparedResource != nil, let elapsed, let duration, duration > 0 {
            let remaining = duration - elapsed
            if remaining <= 4.5 {
                return .milliseconds(40)
            }
        }
        if transferGate != nil { return .milliseconds(150) }
        return .milliseconds(250)
    }

    func setAutoMixEnabled(_ enabled: Bool, sequence: UInt64) {
        latestSequence = max(latestSequence, sequence)
        guard graph.autoMixEnabled != enabled else { return }
        graph.autoMixEnabled = enabled
        cancelFade()
        cancelGapless()
        discardAutoMix()
        prepareAutoMix()
        emitSnapshot(force: true)
    }

    func setAutoMixThreshold(_ value: AutoMixThreshold) {
        guard threshold != value else { return }
        threshold = value
        guard mixStartHostTime == nil, !isCrossfading, !isGaplessArmed else { return }
        discardAutoMix()
        prepareAutoMix()
        emitSnapshot(force: true)
    }

    private func discardAutoMix(keepIncomingFile: Bool = false) {
        planning?.cancel()
        planning = nil
        transferGate?.finish()
        transferGate = nil
        planID = nil
        planAccess.removeAll()
        transition = nil
        if mixStartHostTime != nil {
            player?.effects?.reset()
            incoming?.effects?.reset()
        }
        if !keepIncomingFile { incoming?.removeStagedAutoMixFile() }
        mixStartHostTime = nil
        mixHandoff = nil
        mixRecovery = nil
        autoMixStatus = nil
    }

    private func prepareAutoMix() {
        guard graph.autoMixEnabled, let outgoing = currentResource, let next = preparedResource,
              let a = outgoing.songID, let b = next.songID else { return }
        guard (outgoing.url.isFileURL || outgoing.autoMixSource != nil),
              (next.url.isFileURL || next.autoMixSource != nil) else {
            autoMixStatus = "当前音源不支持 AutoMix，使用常规衔接。"
            return
        }
        let online = !outgoing.url.isFileURL || !next.url.isFileURL
        autoMixStatus = online ? "正在准备在线歌曲的 AutoMix…" : "正在准备这两首歌的衔接…"
        let id = UUID()
        planID = id
        let makePlan = self.makePlan
        let threshold = self.threshold
        let existing = player?.autoMixFile
        let gate = AutoMixTransferGate(initial: transferAllowed(headroom: canPreloadNetwork))
        if online { transferGate = gate }
        planning = Task { [weak self] in
            @PlaybackAudioActor func finishTransfers() {
                gate.finish()
                if self?.transferGate === gate { self?.transferGate = nil }
            }
            defer { finishTransfers() }
            do {
                let nextFile = try await next.autoMixSource?.acquire(gate)
                try Task.checkCancellation()
                let currentFile = if let existing { existing } else { try await outgoing.autoMixSource?.acquire(gate) }
                finishTransfers()
                try Task.checkCancellation()
                let plan = try await makePlan(
                    AnalysisInput(id: a, url: currentFile?.url ?? outgoing.url, lease: currentFile),
                    AnalysisInput(id: b, url: nextFile?.url ?? next.url, lease: nextFile), threshold)
                guard !Task.isCancelled, let self, self.planID == id, !self.isCrossfading, !self.isGaplessArmed else { return }
                if let elapsed = self.player.currentPlaybackTime, elapsed >= plan.outgoingStartTime {
                    self.autoMixStatus = "准备完成时已过切入点，使用常规衔接。"
                    self.emitSnapshot(force: true)
                    return
                }
                let access = [currentFile?.access, nextFile?.access].compactMap { $0 }
                guard access.allSatisfy(\.isValid),
                      outgoing.autoMixSource?.version.map({ $0 == currentFile?.version }) ?? true,
                      next.autoMixSource?.version.map({ $0 == nextFile?.version }) ?? true else { throw CancellationError() }
                if let nextFile {
                    try self.incoming.stageAutoMixFile(nextFile, at: plan.incomingStartTime)
                }
                self.planAccess = access
                self.transition = plan
                let seconds = plan.duration.formatted(.number.precision(.fractionLength(0...1)))
                self.autoMixStatus = plan.kind == .smart ? "已准备好对拍，重叠 " + seconds + " 秒。" : "未找到合适的对拍点，将交叉淡化 " + seconds + " 秒。"
                self.emitSnapshot(force: true)
            } catch {
                guard !Task.isCancelled, let self, self.planID == id else { return }
                AppLogger.failure(AppLogger.playback, "automix.plan", error: error)
                self.autoMixStatus = "本次规划不可用，使用常规衔接。"
                self.emitSnapshot(force: true)
            }
        }
    }

    private func transferAllowed(headroom: Bool) -> Bool {
        headroom && !isCrossfading && !isGaplessArmed
    }

    private func publishTransferPermission(headroom: Bool) {
        transferGate?.setAllowed(transferAllowed(headroom: headroom))
    }

    private func updateAutoMix(elapsed: Double?, duration: Double?) -> Bool {
        guard isPlaying, let plan = transition, let elapsed else { return false }
        guard planAccess.allSatisfy(\.isValid) else {
            cancelFade()
            discardAutoMix()
            return false
        }
        if mixStartHostTime == nil {
            let remaining = plan.outgoingStartTime - elapsed
            if remaining > 0.7 { return true }
            guard remaining > 0,
                  let end = player.exactEndHostTime(), let duration,
                  (incoming.autoMixDuration ?? 0) > 0 else {
                discardAutoMix()
                autoMixStatus = "已错过切入点，使用常规衔接。"
                emitSnapshot(force: true)
                return false
            }
            let offset = AVAudioTime.hostTime(forSeconds: max(0, duration - plan.outgoingStartTime))
            guard end > offset, end - offset > mach_absolute_time() else {
                discardAutoMix()
                return false
            }
            guard player.effects != nil, let incomingEffects = incoming.effects else {
                discardAutoMix()
                autoMixStatus = "本次使用常规衔接。开启 AutoMix 后重新播放歌曲即可体验。"
                emitSnapshot(force: true)
                return false
            }
            let start = end - offset
            guard start > mach_absolute_time() else { discardAutoMix(); return false }
            mixStartHostTime = start
            incomingEffects.apply(plan, deck: .incoming, progress: 0)
            incoming.volume = 1
            let started: Bool
            if incoming.autoMixFile != nil {
                started = incoming.scheduleStagedAutoMixFile(at: start)
            } else {
                incoming.seek(to: plan.incomingStartTime)
                incoming.play(atHostTime: start)
                started = incoming.localNode?.isPlaying == true
            }
            guard started else { cancelFade(); discardAutoMix(); return false }
        }
        guard let start = mixStartHostTime else { return false }
        guard let now = graph.lastRenderHostTime else { return true }
        let outgoingStalled = player.localNode == nil && (player.isLoading || player.rate == 0)
        if !isCrossfading, outgoingStalled {
            cancelFade()
            discardAutoMix()
            autoMixStatus = "当前在线音轨正在缓冲，使用常规衔接。"
            emitSnapshot(force: true)
            return false
        }
        if now < start { return true }
        isCrossfading = true
        let seconds = AVAudioTime.seconds(forHostTime: now - start)
        var progress = min(1, seconds / plan.duration)
        if outgoingStalled, mixRecovery == nil { mixRecovery = (now, progress) }
        if let recovery = mixRecovery {
            let recoveryFraction = min(1, AVAudioTime.seconds(forHostTime: now - recovery.hostTime) / 0.15)
            progress = max(progress, recovery.progress + (1 - recovery.progress) * recoveryFraction)
        }
        if progress >= 1 {
            finishAutomaticHandoff()
        } else {
            let outgoingEffects = player.effects
            let incomingEffects = incoming.effects
            outgoingEffects?.apply(plan, deck: .outgoing, progress: progress)
            incomingEffects?.apply(plan, deck: .incoming, progress: progress)
            if mixHandoff == nil, let outgoingEffects, let incomingEffects,
               incomingEffects.output.outputVolume > outgoingEffects.output.outputVolume,
               let handoff = captureAutoMixHandoff(at: ProcessInfo.processInfo.systemUptime) {
                mixHandoff = handoff
                emitSnapshot(force: true)
            }
        }
        return true
    }

    private func captureAutoMixHandoff(at uptime: TimeInterval) -> AutoMixHandoff? {
        guard let duration = player.playbackDuration, duration.isFinite, duration > 0,
              let incomingTimeline = incomingAutoMixTimeline(at: uptime) else { return nil }
        let elapsed = player.currentPlaybackTime ?? lastAnchorElapsed
        return AutoMixHandoff(startedAt: uptime, outgoingFraction: min(1, max(0, elapsed / duration)),
                              incomingTimeline: incomingTimeline)
    }

    private func incomingAutoMixTimeline(at uptime: TimeInterval) -> PlaybackTimelineAnchor? {
        guard incoming.rate > 0, let elapsed = incoming.currentPlaybackTime,
              let duration = incoming.playbackDuration, duration.isFinite, duration > 0 else { return nil }
        return PlaybackTimelineAnchor(baseElapsed: elapsed, hostTimestamp: uptime,
                                      rate: incoming.effects?.playbackRate ?? 1, duration: duration)
    }

    private func updateGapless(elapsed: Double?, duration: Double?) {
        if let gaplessStart, player.localNode?.effects != nil,
           mach_absolute_time() >= gaplessStart, incoming.localNode?.isPlaying == true {
            finishAutomaticHandoff()
            return
        }
        guard !crossfadeEnabled, !isGaplessArmed, isPlaying, !player.isLoading,
              let elapsed, let duration,
              duration > 0, duration - elapsed <= 1.5,
              preparedResource?.isValid == true, incoming.isReadyForHandoff(),
              let endHostTime = player.exactEndHostTime() else { return }
        gaplessStart = endHostTime
        incoming.volume = 1
        incoming.play(atHostTime: endHostTime)
    }

    private func updateFade(elapsed: Double?, duration: Double?) {
        guard crossfadeEnabled, isPlaying, !player.isLoading,
              let elapsed, let duration,
              duration > 3,
              (isCrossfading || preparedResource?.isValid == true), incoming.error == nil,
              let nextDuration = incoming.playbackDuration else { return }
        let overlap = min(3, nextDuration / 2)
        guard overlap > 0 else { return }
        if fadeStart == nil, duration - elapsed <= overlap, duration > elapsed,
           incoming.isReadyForHandoff(bufferedFor: duration - elapsed) {
            fadeStart = elapsed
            isCrossfading = true
            incoming.volume = 0
            incoming.play()
        }
        guard let start = fadeStart else { return }
        let fraction = Float(min(1, max(0, (elapsed - start) / max(0.01, duration - start))))
        player.volume = 1 - fraction
        incoming.volume = fraction
    }

    private var canPreloadNetwork: Bool { isPlaying && player.hasPreloadHeadroom }

    private var effectivePlaybackRate: Double {
        guard isPlaying, player.rate > 0 else { return 0 }
        return player.effects?.playbackRate ?? 1
    }

    private func makeSnapshot(autoMixHandoff: AutoMixHandoff? = nil) -> PlaybackBackendSnapshot {
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = player.currentPlaybackTime
        let duration = player.playbackDuration
        let playbackRate = effectivePlaybackRate
        lastAnchorRate = playbackRate
        if let elapsed {
            lastAnchorElapsed = elapsed
            lastAnchorTimestamp = now
        }
        lastCanPreloadNetwork = canPreloadNetwork
        publishTransferPermission(headroom: lastCanPreloadNetwork)
        var activeHandoff = mixHandoff
        if activeHandoff != nil, let timeline = incomingAutoMixTimeline(at: now) {
            activeHandoff?.incomingTimeline = timeline
        }
        return PlaybackBackendSnapshot(
            generation: generation,
            sequence: latestSequence,
            isLoading: player.isLoading,
            isCrossfading: isCrossfading,
            elapsed: elapsed,
            duration: duration,
            playbackRate: playbackRate,
            isStreamingNetwork: player.isStreamingNetwork,
            canPreloadNetwork: lastCanPreloadNetwork,
            failedNextURL: incoming.error == nil ? nil : preparedResource?.url,
            error: isCrossfading && mixStartHostTime != nil ? nil : player.error?.localizedDescription,
            hostTimestamp: now,
            autoMixHandoff: autoMixHandoff ?? activeHandoff,
            autoMixStatus: autoMixStatus
        )
    }

    private func emitSnapshot(force: Bool) {
        guard force || isCrossfading else { return }
        onSnapshot?(makeSnapshot())
    }

    func waitForLocalPlaybackSnapshot(generation: Int) async -> PlaybackBackendSnapshot? {
        guard generation == self.generation, let deck = player, deck.source?.isFileURL == true else { return nil }
        _ = try? await deck.waitUntilReady()
        guard !Task.isCancelled, generation == self.generation, player === deck else { return nil }
        return makeSnapshot()
    }

    func publishTransportSnapshot(generation: Int) {
        guard generation == self.generation else { return }
        emitSnapshot(force: true)
    }

    func debugState(prepared: Bool = false) -> PlaybackDeckState {
        let deck = prepared ? incoming! : player!
        return PlaybackDeckState(deckID: ObjectIdentifier(deck), itemID: deck.itemID, currentPlaybackTime: deck.currentPlaybackTime,
                                 rate: deck.rate, isReady: deck.isReadyForHandoff(), seekCount: deck.seekCount)
    }
}
