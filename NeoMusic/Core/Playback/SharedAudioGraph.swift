@preconcurrency import AVFoundation

@PlaybackAudioActor final class SharedAudioGraph {
    nonisolated static let manualRenderSampleRate: Double = 48_000
    nonisolated static let renderSampleRate: Double = manualRenderSampleRate
    nonisolated static let manualRenderMaxFrames: AVAudioFrameCount = 4096
    nonisolated static let manualRenderSliceFrames: AVAudioFrameCount = 512

    private final class RenderPumpState: @unchecked Sendable {
        let lock = NSLock()
        let analyzer: ThreadSafeSpectrumAnalyzer
        let renderBuffer: AVAudioPCMBuffer?
        weak var engine: AVAudioEngine?
        weak var spatialOutput: SpatialAudioOutputRenderer?
        private let clockLock = NSLock()
        private var activeSliceEngineSample: AVAudioFramePosition = -1
        private var clockGenerationValue: UInt64 = 0

        var currentSliceEngineSampleTime: AVAudioFramePosition? {
            let value = clockLock.withLock { activeSliceEngineSample }
            return value >= 0 ? value : nil
        }

        var clockGeneration: UInt64 {
            clockLock.withLock { clockGenerationValue }
        }

        func invalidateClockGeneration() {
            clockLock.withLock { clockGenerationValue &+= 1 }
        }

        init(analyzer: ThreadSafeSpectrumAnalyzer, format: AVAudioFormat?) {
            self.analyzer = analyzer
            self.renderBuffer = format.flatMap {
                AVAudioPCMBuffer(pcmFormat: $0, frameCapacity: SharedAudioGraph.manualRenderSliceFrames)
            }
        }

        func pull(
            frameCount: AVAudioFrameCount,
            outBuffers: UnsafeMutablePointer<AudioBufferList>,
            outEngineSampleTime: UnsafeMutablePointer<AVAudioFramePosition>?
        ) -> AVAudioFrameCount {
            guard let renderBuffer else { return 0 }
            let framesToRender = min(frameCount, renderBuffer.frameCapacity)
            guard framesToRender > 0 else { return 0 }

            var produced: AVAudioFrameCount = 0
            lock.lock()
            if let engine = self.engine, engine.isRunning, engine.isInManualRenderingMode {
                let sampleTime = engine.manualRenderingSampleTime
                clockLock.withLock { activeSliceEngineSample = sampleTime }
                defer { clockLock.withLock { activeSliceEngineSample = -1 } }
                do {
                    let status = try engine.renderOffline(framesToRender, to: renderBuffer)
                    if status == .success, renderBuffer.frameLength > 0,
                       let floatData = renderBuffer.floatChannelData {
                        let actualFrames = min(renderBuffer.frameLength, framesToRender)
                        let byteCount = Int(actualFrames) * MemoryLayout<Float>.size
                        let channelCount = Int(renderBuffer.format.channelCount)
                        let buffers = UnsafeMutableAudioBufferListPointer(outBuffers)
                        if buffers.count >= 2, channelCount >= 1,
                           let dstL = buffers[0].mData, let dstR = buffers[1].mData,
                           Int(buffers[0].mDataByteSize) >= byteCount,
                           Int(buffers[1].mDataByteSize) >= byteCount {
                            memcpy(dstL, floatData[0], byteCount)
                            memcpy(dstR, channelCount >= 2 ? floatData[1] : floatData[0], byteCount)
                            buffers[0].mDataByteSize = UInt32(byteCount)
                            buffers[1].mDataByteSize = UInt32(byteCount)
                            outEngineSampleTime?.pointee = sampleTime
                            produced = actualFrames
                            spatialOutput?.noteRenderedFrames(produced)
                        }
                    }
                } catch {
                    produced = 0
                }
            }
            lock.unlock()

            if produced > 0 {
                analyzer.consume(renderBuffer)
            }
            return produced
        }
    }

    private var configuredEngine: AVAudioEngine?
    var engine: AVAudioEngine {
        if let configuredEngine { return configuredEngine }
        let created = Self.makeConfiguredEngine()
        configuredEngine = created
        renderState.lock.withLock {
            renderState.engine = created
        }
        return created
    }
    nonisolated let analyzer: ThreadSafeSpectrumAnalyzer
    private nonisolated let renderState: RenderPumpState
    nonisolated let spatialOutput: SpatialAudioOutputRenderer
    private var tapInstalled = false
    private struct WeakStandbyClockNode {
        weak var node: LocalFilePlaybackNode?
    }
    private var standbyClockNodes: [WeakStandbyClockNode] = []
    private let connectPlaybackNode: @PlaybackAudioActor @Sendable (AVAudioEngine, AVAudioNode, AVAudioNode, AVAudioFormat?) throws -> Void
    private let startEngine: @PlaybackAudioActor @Sendable (AVAudioEngine) throws -> Void
    private let hardwareSampleRateOverride: (@PlaybackAudioActor @Sendable (AVAudioEngine) -> Double)?

    private static func makeConfiguredEngine() -> AVAudioEngine {
        let engine = AVAudioEngine()
        if let format = AVAudioFormat(standardFormatWithSampleRate: manualRenderSampleRate, channels: 2) {
            do {
                try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: manualRenderMaxFrames)
                // Materialize mainMixerNode -> outputNode so renderOffline never hits a null IO graph.
                _ = engine.mainMixerNode
            } catch {
                AppLogger.failure(AppLogger.playback, "spatial.manual_render.enable", error: error)
            }
        }
        return engine
    }

    nonisolated func withEngineLock<T>(_ body: () throws -> T) rethrows -> T {
        try renderState.lock.withLock(body)
    }

    private func withLockedEngine<T>(_ body: (AVAudioEngine) throws -> T) rethrows -> T {
        let engine = self.engine
        return try renderState.lock.withLock {
            try body(engine)
        }
    }

    var bufferedLeadSeconds: Double {
        spatialOutput.bufferedLeadSeconds
    }

    nonisolated func hostTime(forEngineSampleTime sampleTime: AVAudioFramePosition) -> UInt64? {
        let host = spatialOutput.audibleHostTime(forEngineSampleTime: sampleTime)
        return host > 0 ? host : nil
    }

    nonisolated func currentRenderSliceHostTime() -> UInt64? {
        guard let sampleTime = renderState.currentSliceEngineSampleTime else { return nil }
        return hostTime(forEngineSampleTime: sampleTime)
    }

    nonisolated var clockGeneration: UInt64 {
        renderState.clockGeneration
    }

    nonisolated func hostTime(forNodeSampleTime sampleTime: AVAudioFramePosition, sampleRate: Double) -> UInt64? {
        let engineRate = Self.manualRenderSampleRate
        let engineSample: AVAudioFramePosition
        if sampleRate.isFinite, sampleRate > 0, sampleRate != engineRate {
            engineSample = AVAudioFramePosition((Double(sampleTime) * (engineRate / sampleRate)).rounded())
        } else {
            engineSample = sampleTime
        }
        return hostTime(forEngineSampleTime: engineSample)
    }

    nonisolated func engineSampleTime(forHostTime hostTime: UInt64) -> AVAudioFramePosition? {
        let sample = spatialOutput.engineSampleTime(forHostTime: hostTime)
        return sample >= 0 ? sample : nil
    }

    var autoMixEnabled = false {
        didSet {
            limiterNode?.bypass = !autoMixEnabled
        }
    }
    private var mixBus: AVAudioMixerNode?
    private var limiterNode: AVAudioUnitEffect?
    private(set) var currentAutoMixSampleRate: Double?

    private struct Slot {
        let inlet: AVAudioMixerNode
        let effects: AutoMixEffects
        weak var player: AVAudioNode?
        var format: AVAudioFormat?
    }
    private var slots: [Slot] = []

    func resolvedHardwareSampleRate() -> Double {
        if let override = hardwareSampleRateOverride?(engine), override > 0 {
            return override
        }
        if engine.isInManualRenderingMode {
            let manualRate = engine.manualRenderingFormat.sampleRate
            if manualRate > 0 { return manualRate }
        }
        let outputInputRate = engine.outputNode.inputFormat(forBus: 0).sampleRate
        if outputInputRate > 0 { return outputInputRate }
        let mainMixerRate = engine.mainMixerNode.outputFormat(forBus: 0).sampleRate
        if mainMixerRate > 0 { return mainMixerRate }
        let sessionRate = AVAudioSession.sharedInstance().sampleRate
        if sessionRate > 0 { return sessionRate }
        return Self.manualRenderSampleRate
    }

    private func teardownAutoMixChain() {
        guard let engine = configuredEngine else {
            slots.removeAll()
            mixBus = nil
            limiterNode = nil
            currentAutoMixSampleRate = nil
            return
        }
        withEngineLock {
            for slot in slots {
                slot.effects.teardown(from: engine)
                if slot.inlet.engine === engine {
                    engine.disconnectNodeOutput(slot.inlet)
                    engine.detach(slot.inlet)
                }
            }
            slots.removeAll()
            if let mixBus, mixBus.engine === engine {
                engine.disconnectNodeOutput(mixBus)
                engine.detach(mixBus)
            }
            mixBus = nil
            if let limiterNode, limiterNode.engine === engine {
                engine.disconnectNodeOutput(limiterNode)
                engine.detach(limiterNode)
            }
            limiterNode = nil
            currentAutoMixSampleRate = nil
        }
    }

    private func withDynamicGraphMutation<T>(_ body: () throws -> T) throws -> T {
        let engine = self.engine
        do {
            return try withEngineLock { try body() }
        } catch {
            guard engine.isRunning else { throw error }
            withEngineLock { engine.pause() }
            let result: T
            do {
                result = try withEngineLock { try body() }
            } catch {
                // A failed retry must not leave unrelated playback paused.
                do { try withEngineLock { try startEngine(engine) } }
                catch { AppLogger.failure(AppLogger.playback, "automix.graph_resume", error: error) }
                throw error
            }
            try withEngineLock { try startEngine(engine) }
            return result
        }
    }

    private func ensureAutoMixSlots() throws {
        let targetRate = resolvedHardwareSampleRate()
        if !slots.isEmpty, currentAutoMixSampleRate != targetRate, slots.allSatisfy({ $0.player == nil }) {
            teardownAutoMixChain()
        }
        guard slots.count < 2 else { return }
        let sampleRate = currentAutoMixSampleRate ?? targetRate
        guard let stereo = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else {
            throw AutoMixAnalysisError.graphUnavailable
        }
        let wasRunning = engine.isRunning
        if wasRunning {
            withEngineLock { engine.stop() }
            renderState.invalidateClockGeneration()
        }
        do {
            try withEngineLock {
                let destination = try autoMixDestination(format: stereo)
                for _ in slots.count..<2 {
                    let inlet = AVAudioMixerNode()
                    engine.attach(inlet)
                    do {
                        let effects = try AutoMixEffects(engine: engine, source: inlet, format: stereo, destination: destination)
                        slots.append(Slot(inlet: inlet, effects: effects))
                    } catch {
                        engine.detach(inlet)
                        throw error
                    }
                }
                currentAutoMixSampleRate = sampleRate
                if wasRunning { engine.prepare() }
            }
        } catch {
            if wasRunning {
                do { try withEngineLock { try startEngine(engine) } }
                catch { AppLogger.failure(AppLogger.playback, "automix.graph_resume", error: error) }
            }
            throw error
        }
        if wasRunning {
            try withEngineLock { try startEngine(engine) }
        }
    }

    func rebuildAutoMixForHardwareSampleRateChangeIfNeeded() {
        guard !slots.isEmpty else { return }
        let targetRate = resolvedHardwareSampleRate()
        guard currentAutoMixSampleRate != targetRate else { return }
        let activePlayers: [(node: AVAudioNode, format: AVAudioFormat, volume: Float)] = slots.compactMap { slot in
            guard let node = slot.player, node.engine === engine, let format = slot.format else { return nil }
            return (node, format, slot.effects.deckVolume)
        }
        let wasRunning = engine.isRunning
        if wasRunning {
            spatialOutput.pause(withTailDrain: false)
            withEngineLock { engine.pause() }
        }
        withEngineLock {
            for item in activePlayers {
                engine.disconnectNodeOutput(item.node)
            }
        }
        teardownAutoMixChain()
        do {
            try ensureAutoMixSlots()
            for item in activePlayers {
                _ = try connectAutoMix(item.node, format: item.format, volume: item.volume)
            }
        } catch {
            AppLogger.failure(AppLogger.playback, "automix.rate_rebuild", error: error)
            withEngineLock {
                for item in activePlayers {
                    try? connectPlaybackNode(engine, item.node, engine.mainMixerNode, item.format)
                }
            }
        }
        if wasRunning { try? startIfNeeded() }
    }

    func currentEffects(for node: AVAudioNode) -> AutoMixEffects? {
        slots.first(where: { $0.player === node })?.effects
    }

    func connectAutoMix(_ player: AVAudioNode, format: AVAudioFormat, volume: Float) throws -> AutoMixEffects {
        if let existing = currentEffects(for: player) { return existing }
        try ensureAutoMixSlots()
        guard let index = slots.firstIndex(where: { $0.player == nil }) else {
            throw AutoMixAnalysisError.graphUnavailable
        }
        try withDynamicGraphMutation {
            try connectPlaybackNode(engine, player, slots[index].inlet, format)
        }
        slots[index].player = player
        slots[index].format = format
        withEngineLock {
            slots[index].effects.prepareForReuse(volume: volume)
        }
        return slots[index].effects
    }

    func hotAttachAutoMix(_ player: AVAudioNode, format: AVAudioFormat, volume: Float) throws -> AutoMixEffects {
        guard player.engine === engine else { throw AutoMixAnalysisError.graphUnavailable }
        if let existing = currentEffects(for: player) { return existing }
        let wasRunning = engine.isRunning
        if wasRunning { stopForReconfiguration() }
        try ensureAutoMixSlots()
        guard let index = slots.firstIndex(where: { $0.player == nil }) else {
            if wasRunning { try? startIfNeeded() }
            throw AutoMixAnalysisError.graphUnavailable
        }
        do {
            try withDynamicGraphMutation {
                engine.disconnectNodeOutput(player)
                try connectPlaybackNode(engine, player, slots[index].inlet, format)
            }
        } catch {
            // The failed connection may have already disconnected the live player.
            do {
                try withDynamicGraphMutation {
                    try connectPlaybackNode(engine, player, engine.mainMixerNode, format)
                }
            } catch {
                AppLogger.failure(AppLogger.playback, "automix.graph_restore", error: error)
            }
            if wasRunning { try? startIfNeeded() }
            throw error
        }
        slots[index].player = player
        slots[index].format = format
        slots[index].effects.prepareForReuse(volume: volume)
        engine.prepare()
        if wasRunning { try startIfNeeded() }
        return slots[index].effects
    }

    func connectAutoMixAlternative(_ player: AVAudioPlayerNode, format: AVAudioFormat,
                                   effects: AutoMixEffects) throws {
        guard let slot = slots.first(where: { $0.player != nil && $0.effects === effects }) else {
            throw AutoMixAnalysisError.graphUnavailable
        }
        try withLockedEngine { engine in
            effects.resetPitchClock()
            engine.attach(player)
            do { try Self.connectNode(player, to: slot.inlet, format: format, on: engine) }
            catch {
                engine.detach(player)
                throw error
            }
        }
    }

    func promoteAutoMixAlternative(_ player: AVAudioPlayerNode, replacing source: AVAudioSourceNode,
                                   effects: AutoMixEffects) -> Bool {
        guard player.engine === engine,
              let index = slots.firstIndex(where: { $0.player === source && $0.effects === effects }) else { return false }
        slots[index].player = player
        slots[index].format = player.outputFormat(forBus: 0)
        detach(source)
        return true
    }

    func releaseAutoMix(_ player: AVAudioNode) {
        guard let index = slots.firstIndex(where: { $0.player === player }) else { return }
        slots[index].effects.silence()
        withEngineLock {
            slots[index].effects.resetPitchClock()
        }
        slots[index].player = nil
        slots[index].format = nil
    }

    private func autoMixDestination(format: AVAudioFormat) throws -> AVAudioMixerNode {
        if let mixBus { return mixBus }
        let bus = AVAudioMixerNode()
        let description = AudioComponentDescription(componentType: kAudioUnitType_Effect,
            componentSubType: kAudioUnitSubType_PeakLimiter, componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        let limiter = AVAudioUnitEffect(audioComponentDescription: description)
        engine.attach(bus)
        engine.attach(limiter)
        do {
            try Self.connectNode(limiter, to: engine.mainMixerNode, format: format, on: engine)
            try Self.connectNode(bus, to: limiter, format: format, on: engine)
        } catch {
            engine.detach(bus)
            engine.detach(limiter)
            throw error
        }
        limiter.bypass = !autoMixEnabled
        mixBus = bus
        limiterNode = limiter
        return bus
    }

    nonisolated init(
        analyzer: ThreadSafeSpectrumAnalyzer = ThreadSafeSpectrumAnalyzer(),
        startEngine: @escaping @PlaybackAudioActor @Sendable (AVAudioEngine) throws -> Void = { try $0.start() },
        connectPlaybackNode: @escaping @PlaybackAudioActor @Sendable (AVAudioEngine, AVAudioNode, AVAudioNode, AVAudioFormat?) throws -> Void = {
            try SharedAudioGraph.connectNode($1, to: $2, format: $3, on: $0)
        },
        hardwareSampleRate: (@PlaybackAudioActor @Sendable (AVAudioEngine) -> Double)? = nil
    ) {
        self.analyzer = analyzer
        self.startEngine = startEngine
        self.connectPlaybackNode = connectPlaybackNode
        self.hardwareSampleRateOverride = hardwareSampleRate
        let renderFormat = AVAudioFormat(standardFormatWithSampleRate: Self.manualRenderSampleRate, channels: 2)
        let state = RenderPumpState(analyzer: analyzer, format: renderFormat)
        self.renderState = state
        self.spatialOutput = SpatialAudioOutputRenderer(
            sampleRate: Self.manualRenderSampleRate,
            maximumFramesPerSlice: Self.manualRenderSliceFrames
        ) { frameCount, outBuffers, outEngineSampleTime in
            state.pull(frameCount: frameCount, outBuffers: outBuffers, outEngineSampleTime: outEngineSampleTime)
        }
        state.spatialOutput = self.spatialOutput
        self.spatialOutput.diagnosticLogHandler = { message in
            AppLogger.playback.notice("\(message, privacy: .public)")
        }
    }

    deinit {
        spatialOutput.stop()
    }

    func makeRebuiltGraph(autoMixEnabled: Bool) -> SharedAudioGraph {
        let rebuilt = SharedAudioGraph(
            analyzer: analyzer,
            startEngine: startEngine,
            connectPlaybackNode: connectPlaybackNode,
            hardwareSampleRate: hardwareSampleRateOverride
        )
        rebuilt.autoMixEnabled = autoMixEnabled
        return rebuilt
    }

    func attachPlaybackNode(_ node: AVAudioNode, format: AVAudioFormat, volume: Float) throws -> AutoMixEffects? {
        withLockedEngine { $0.attach(node) }
        if autoMixEnabled {
            do {
                return try connectAutoMix(node, format: format, volume: volume)
            } catch {
                AppLogger.failure(AppLogger.playback, "automix.effects", error: error)
            }
        }
        do {
            try withLockedEngine { engine in
                try connectPlaybackNode(engine, node, engine.mainMixerNode, format)
                if !engine.isRunning { engine.prepare() }
            }
            return nil
        } catch {
            detach(node)
            throw error
        }
    }

    func detach(_ node: AVAudioNode) {
        guard let engine = configuredEngine else { return }
        withEngineLock {
            guard node.engine === engine else { return }
            engine.disconnectNodeOutput(node)
            engine.detach(node)
        }
    }

    var masterVolume: Float {
        get { engine.mainMixerNode.outputVolume }
        set {
            let clamped = min(max(newValue, 0), 1)
            engine.mainMixerNode.outputVolume = clamped
        }
    }

    var outputVolume: Float {
        get {
            engine.isInManualRenderingMode ? spatialOutput.volume : masterVolume
        }
        set {
            let clamped = min(max(newValue, 0), 1)
            if engine.isInManualRenderingMode {
                spatialOutput.volume = clamped
            } else {
                masterVolume = clamped
            }
        }
    }

    func pauseHoldingBuffer() -> Bool {
        guard engine.isInManualRenderingMode else { return false }
        return spatialOutput.pauseHoldingBuffer()
    }

    func resumeHoldingBuffer() -> Bool {
        guard engine.isInManualRenderingMode else { return false }
        return spatialOutput.resumeHoldingBuffer()
    }

    func startIfNeeded() throws {
        try startOutputIfNeeded(didStartEngine: ensureEngineRunning())
    }

    func registerStandbyClockNode(_ node: LocalFilePlaybackNode) {
        standbyClockNodes.removeAll { $0.node == nil || $0.node === node }
        standbyClockNodes.append(WeakStandbyClockNode(node: node))
    }

    func unregisterStandbyClockNode(_ node: LocalFilePlaybackNode) {
        standbyClockNodes.removeAll { $0.node == nil || $0.node === node }
    }

    private func primeStandbyClockNodes() {
        standbyClockNodes.removeAll { $0.node == nil }
        for entry in standbyClockNodes {
            entry.node?.primeClockIfNeeded()
        }
    }

    @discardableResult
    func ensureEngineRunning() throws -> Bool {
        var didStartEngine = false
        if !engine.isRunning {
            try withEngineLock { try startEngine(engine) }
            didStartEngine = true
        }
        installTapIfNeeded()
        if didStartEngine {
            primeStandbyClockNodes()
        }
        return didStartEngine
    }

    func startOutputIfNeeded(didStartEngine: Bool) throws {
        if engine.isInManualRenderingMode {
            let wasRunning = spatialOutput.isRunning
            do {
                try spatialOutput.start()
                if !wasRunning {
                    let session = AVAudioSession.sharedInstance()
                    let route = session.currentRoute.outputs.map { "\($0.portType.rawValue):\($0.channels?.count ?? 0)" }.joined(separator: ",")
                    AppLogger.playback.notice("spatial.session route=\(route, privacy: .public) sr=\(session.sampleRate) iobuf_ms=\(session.ioBufferDuration * 1000) lat_ms=\(session.outputLatency * 1000) ch=\(session.outputNumberOfChannels)")
                }
            } catch {
                if didStartEngine {
                    withEngineLock {
                        if engine.isRunning { engine.pause() }
                    }
                }
                throw error
            }
        }
    }

    func pause(drainTail: Bool = false) {
        spatialOutput.pause(withTailDrain: drainTail)
        guard let engine = configuredEngine else { return }
        withEngineLock {
            if engine.isRunning {
                engine.pause()
            }
        }
    }

    func stopOutput() {
        spatialOutput.stop()
    }

    func invalidateClockGeneration() {
        renderState.invalidateClockGeneration()
    }

    func stopForReconfiguration() {
        spatialOutput.stop()
        if let engine = configuredEngine {
            withEngineLock {
                if engine.isRunning {
                    engine.stop()
                }
            }
        }
        renderState.invalidateClockGeneration()
        invalidateOutputTap()
    }

    func stop() {
        spatialOutput.stop()
        if let engine = configuredEngine {
            withEngineLock {
                if engine.isRunning {
                    engine.stop()
                }
            }
            invalidateOutputTap()
            withEngineLock {
                engine.reset()
            }
        }
        renderState.invalidateClockGeneration()
    }

    func invalidateOutputTap() {
        if tapInstalled {
            withEngineLock {
                engine.mainMixerNode.removeTap(onBus: 0)
            }
            tapInstalled = false
        }
    }

    nonisolated func spectrumLevels() -> [Float] {
        (0..<5).map { analyzer.level(at: $0) }
    }

    var lastRenderHostTime: UInt64? {
        guard engine.isRunning else { return nil }
        if engine.isInManualRenderingMode {
            let sampleTime = withEngineLock { engine.manualRenderingSampleTime }
            return hostTime(forEngineSampleTime: sampleTime) ?? mach_absolute_time()
        }
        guard let renderTime = engine.mainMixerNode.lastRenderTime,
              renderTime.isHostTimeValid else { return nil }
        return renderTime.hostTime
    }

    var currentHostTime: UInt64? {
        guard engine.isRunning else { return nil }
        return lastRenderHostTime ?? mach_absolute_time()
    }

    nonisolated static func connectNode(_ source: AVAudioNode, to destination: AVAudioNode,
                                        format: AVAudioFormat?, on engine: AVAudioEngine) throws {
        if #available(iOS 27.0, *) {
            try engine.connectNode(source, to: destination, format: format)
        } else {
            engine.connect(source, to: destination, format: format)
        }
    }

    nonisolated static func makeLegacyTapBlock(analyzer: ThreadSafeSpectrumAnalyzer) -> AVAudioNodeTapBlock {
        { buffer, _ in
            analyzer.consume(buffer)
        }
    }

    private func installTapIfNeeded() {
        guard !tapInstalled, !engine.isInManualRenderingMode else { return }
        let format = engine.mainMixerNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { return }
        let bufferSize: AVAudioFrameCount = 1024
        if #available(iOS 27.0, *) {
            do {
                try engine.mainMixerNode.installAudioTap(onBus: 0, bufferSize: bufferSize, format: format) { [analyzer] buffer, _ in
                    analyzer.consume(buffer)
                }
                tapInstalled = true
            } catch {
                AppLogger.failure(AppLogger.playback, "spectrum.tap.install", error: error)
            }
        } else {
            engine.mainMixerNode.installTap(
                onBus: 0,
                bufferSize: bufferSize,
                format: format,
                block: Self.makeLegacyTapBlock(analyzer: analyzer)
            )
            tapInstalled = true
        }
    }
}

final class ThreadSafeSpectrumAnalyzer: @unchecked Sendable {
    private let raw = AudioSpectrumAnalyzer()

    func subscribe() -> Subscription { Subscription(raw) }

    final class Subscription {
        private let raw: AudioSpectrumAnalyzer
        fileprivate init(_ raw: AudioSpectrumAnalyzer) {
            self.raw = raw
            raw.addConsumer()
        }
        deinit { raw.removeConsumer() }
    }

    @available(iOS 27.0, *)
    func consume(_ buffer: AVReadOnlyAudioPCMBuffer) {
        let frameCount = AVAudioFrameCount(buffer.frameLength)
        let format = buffer.format
        buffer.withUnsafeAudioBufferList { buffers in
            raw.consume(buffers, frameCount: frameCount, format: format)
        }
    }

    func consume(_ buffer: AVAudioPCMBuffer) {
        raw.consume(buffer)
    }

    func level(at index: Int) -> Float {
        raw.level(at: index)
    }
}

extension ThreadSafeSpectrumAnalyzer: FrontAMSpectrumSource {
    func subscribeSpectrum() -> AnyObject { subscribe() }
}

extension SpatialAudioOutputRenderer: @unchecked Sendable {}
