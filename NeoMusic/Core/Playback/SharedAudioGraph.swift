@preconcurrency import AVFoundation

@PlaybackAudioActor final class SharedAudioGraph {
    lazy var engine = AVAudioEngine()
    nonisolated let analyzer: ThreadSafeSpectrumAnalyzer
    private var tapInstalled = false
    private let connectPlaybackNode: @PlaybackAudioActor @Sendable (AVAudioEngine, AVAudioNode, AVAudioNode, AVAudioFormat?) throws -> Void
    private let startEngine: @PlaybackAudioActor @Sendable (AVAudioEngine) throws -> Void
    private let hardwareSampleRateOverride: (@PlaybackAudioActor @Sendable (AVAudioEngine) -> Double)?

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
        let outputInputRate = engine.outputNode.inputFormat(forBus: 0).sampleRate
        if outputInputRate > 0 { return outputInputRate }
        let mainMixerRate = engine.mainMixerNode.outputFormat(forBus: 0).sampleRate
        if mainMixerRate > 0 { return mainMixerRate }
        let sessionRate = AVAudioSession.sharedInstance().sampleRate
        if sessionRate > 0 { return sessionRate }
        return 48_000
    }

    private func teardownAutoMixChain() {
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

    private func withDynamicGraphMutation<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch {
            guard engine.isRunning else { throw error }
            engine.pause()
            let result: T
            do {
                result = try body()
            } catch {
                // A failed retry must not leave unrelated playback paused.
                do { try startEngine(engine) }
                catch { AppLogger.failure(AppLogger.playback, "automix.graph_resume", error: error) }
                throw error
            }
            try startEngine(engine)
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
        try withDynamicGraphMutation {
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
        if wasRunning { engine.pause() }
        for item in activePlayers {
            engine.disconnectNodeOutput(item.node)
        }
        teardownAutoMixChain()
        do {
            try ensureAutoMixSlots()
            for item in activePlayers {
                _ = try connectAutoMix(item.node, format: item.format, volume: item.volume)
            }
        } catch {
            AppLogger.failure(AppLogger.playback, "automix.rate_rebuild", error: error)
            for item in activePlayers {
                try? connectPlaybackNode(engine, item.node, engine.mainMixerNode, item.format)
            }
        }
        if wasRunning { try? startEngine(engine) }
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
        slots[index].effects.prepareForReuse(volume: volume)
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
        engine.attach(player)
        do { try Self.connectNode(player, to: slot.inlet, format: format, on: engine) }
        catch {
            engine.detach(player)
            throw error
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
        engine.attach(node)
        if autoMixEnabled {
            do {
                return try connectAutoMix(node, format: format, volume: volume)
            } catch {
                AppLogger.failure(AppLogger.playback, "automix.effects", error: error)
            }
        }
        do {
            try connectPlaybackNode(engine, node, engine.mainMixerNode, format)
            if !engine.isRunning { engine.prepare() }
            return nil
        } catch {
            detach(node)
            throw error
        }
    }

    func detach(_ node: AVAudioNode) {
        guard node.engine === engine else { return }
        engine.disconnectNodeOutput(node)
        engine.detach(node)
    }

    var masterVolume: Float {
        get { engine.mainMixerNode.outputVolume }
        set { engine.mainMixerNode.outputVolume = min(max(newValue, 0), 1) }
    }

    func startIfNeeded() throws {
        if !engine.isRunning {
            try startEngine(engine)
        }
        installTapIfNeeded()
    }

    func pause() {
        if engine.isRunning {
            engine.pause()
        }
    }

    func stopForReconfiguration() {
        if engine.isRunning {
            engine.stop()
        }
        invalidateOutputTap()
    }

    func stop() {
        if engine.isRunning {
            engine.stop()
        }
        invalidateOutputTap()
        engine.reset()
    }

    func invalidateOutputTap() {
        if tapInstalled {
            engine.mainMixerNode.removeTap(onBus: 0)
            tapInstalled = false
        }
    }

    nonisolated func spectrumLevels() -> [Float] {
        (0..<5).map { analyzer.level(at: $0) }
    }

    var lastRenderHostTime: UInt64? {
        guard engine.isRunning, let renderTime = engine.mainMixerNode.lastRenderTime,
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
        guard !tapInstalled else { return }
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
