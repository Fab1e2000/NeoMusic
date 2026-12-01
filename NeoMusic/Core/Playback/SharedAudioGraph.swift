@preconcurrency import AVFoundation

@PlaybackAudioActor final class SharedAudioGraph {
    lazy var engine = AVAudioEngine()
    nonisolated let analyzer = ThreadSafeSpectrumAnalyzer()
    private var tapInstalled = false
    private let connectPlaybackNode: @PlaybackAudioActor @Sendable (AVAudioEngine, AVAudioNode, AVAudioNode, AVAudioFormat?) throws -> Void
    private let startEngine: @PlaybackAudioActor @Sendable (AVAudioEngine) throws -> Void

    var autoMixEnabled = false
    private var mixBus: AVAudioMixerNode?

    private struct Slot {
        let inlet: AVAudioMixerNode
        let effects: AutoMixEffects
        weak var player: AVAudioNode?
    }
    private var slots: [Slot] = []

    func connectAutoMix(_ player: AVAudioNode, format: AVAudioFormat, volume: Float) throws -> AutoMixEffects {
        // Keep both effects chains attached for the graph's lifetime. During a
        // handoff only the finished player disconnects from its inlet mixer.
        if slots.isEmpty {
            guard !engine.isRunning else {
                throw AutoMixAnalysisError.graphUnavailable
            }
        }
        if slots.count < 2, !engine.isRunning,
           let stereo = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) {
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
        }
        guard let index = slots.firstIndex(where: { $0.player == nil }) else { throw AutoMixAnalysisError.graphUnavailable }
        try connectPlaybackNode(engine, player, slots[index].inlet, format)
        slots[index].player = player
        slots[index].effects.prepareForReuse(volume: volume)
        return slots[index].effects
    }

    func connectAutoMixAlternative(_ player: AVAudioPlayerNode, format: AVAudioFormat,
                                   effects: AutoMixEffects) throws {
        guard let slot = slots.first(where: { $0.player != nil && $0.effects === effects }) else {
            throw AutoMixAnalysisError.graphUnavailable
        }
        engine.attach(player)
        do { try engine.connectNode(player, to: slot.inlet, format: format) }
        catch {
            engine.detach(player)
            throw error
        }
    }

    func promoteAutoMixAlternative(_ player: AVAudioPlayerNode, replacing source: AVAudioSourceNode,
                                   effects: AutoMixEffects) -> Bool {
        guard player.engine === engine,
              let index = slots.firstIndex(where: { $0.player === source && $0.effects === effects }) else { return false }
        // The playing node already feeds this inlet. Keep its effects and gain live.
        slots[index].player = player
        detach(source)
        return true
    }

    func releaseAutoMix(_ player: AVAudioNode) {
        guard let index = slots.firstIndex(where: { $0.player === player }) else { return }
        slots[index].effects.silence()
        slots[index].player = nil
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
            try engine.connectNode(limiter, to: engine.mainMixerNode, format: format)
            try engine.connectNode(bus, to: limiter, format: format)
        } catch {
            engine.detach(bus)
            engine.detach(limiter)
            throw error
        }
        mixBus = bus
        return bus
    }

    nonisolated init(
        startEngine: @escaping @PlaybackAudioActor @Sendable (AVAudioEngine) throws -> Void = { try $0.start() },
        connectPlaybackNode: @escaping @PlaybackAudioActor @Sendable (AVAudioEngine, AVAudioNode, AVAudioNode, AVAudioFormat?) throws -> Void = {
            try $0.connectNode($1, to: $2, format: $3)
        }
    ) {
        self.startEngine = startEngine
        self.connectPlaybackNode = connectPlaybackNode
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
            engine.prepare()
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

    func startIfNeeded() throws {
        if !engine.isRunning {
            try startEngine(engine)
        }
        // Read the output format after the engine negotiates it with the route.
        installTapIfNeeded()
    }

    func pause() {
        if engine.isRunning {
            engine.pause()
        }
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

    private func installTapIfNeeded() {
        guard !tapInstalled else { return }
        let format = engine.mainMixerNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { return }
        // Both tap APIs document a 100 ms minimum. Keep the previous request when it meets that minimum.
        let bufferSize = AVAudioFrameCount(max(1024, (format.sampleRate / 10).rounded(.up)))
        do {
            try engine.mainMixerNode.installAudioTap(onBus: 0, bufferSize: bufferSize, format: format) { [analyzer] buffer, _ in
                analyzer.consume(buffer)
            }
            tapInstalled = true
        } catch {
            AppLogger.failure(AppLogger.playback, "spectrum.tap.install", error: error)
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

    func consume(_ buffer: AVReadOnlyAudioPCMBuffer) {
        let frameCount = AVAudioFrameCount(buffer.frameLength)
        let format = buffer.format
        buffer.withUnsafeAudioBufferList { buffers in
            raw.consume(buffers, frameCount: frameCount, format: format)
        }
    }

    func level(at index: Int) -> Float {
        raw.level(at: index)
    }
}

extension ThreadSafeSpectrumAnalyzer: FrontAMSpectrumSource {
    func subscribeSpectrum() -> AnyObject { subscribe() }
}
