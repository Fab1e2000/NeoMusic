// EQ frequencies and envelopes adapted from MeloX (GPL-3.0). See AutoMixNotices.txt.
import AVFoundation

@PlaybackAudioActor final class AutoMixEffects {
    enum Deck { case outgoing, incoming }
    private let pitch = AVAudioUnitTimePitch()
    private let eq = AVAudioUnitEQ(numberOfBands: 3)
    let output = AVAudioMixerNode()
    var playbackRate: Double { Double(pitch.rate) }
    var latency: TimeInterval {
        let pitchLatency = pitch.bypass ? 0 : max(0, pitch.auAudioUnit.latency)
        let eqLatency = eq.bypass ? 0 : max(0, eq.auAudioUnit.latency)
        return pitchLatency + eqLatency
    }
    private var overlapGain: Float = 0
    var deckVolume: Float = 0 {
        didSet { updateOutputVolume() }
    }

    init(engine: AVAudioEngine, source: AVAudioNode, format: AVAudioFormat, destination: AVAudioMixerNode) throws {
        let nodes: [AVAudioNode] = [pitch, eq, output]
        for node in nodes { engine.attach(node) }
        do {
            try SharedAudioGraph.connectNode(output, to: destination, format: format, on: engine)
            try SharedAudioGraph.connectNode(eq, to: output, format: format, on: engine)
            try SharedAudioGraph.connectNode(pitch, to: eq, format: format, on: engine)
            try SharedAudioGraph.connectNode(source, to: pitch, format: format, on: engine)
        } catch {
            for node in nodes { engine.detach(node) }
            throw error
        }
        for (band, frequency) in zip(eq.bands, [Float(120), 1500, 7000]) {
            band.filterType = .parametric
            band.frequency = frequency
            band.bandwidth = 1.4
            band.bypass = false
        }
        prepareForReuse(volume: 0)
    }

    func silence() {
        overlapGain = 0
        updateOutputVolume()
    }

    func teardown(from engine: AVAudioEngine) {
        silence()
        for node in [output, eq, pitch] where node.engine === engine {
            engine.disconnectNodeOutput(node)
            engine.detach(node)
        }
    }

    private func updateOutputVolume() {
        output.outputVolume = deckVolume * overlapGain
    }

    func prepareForReuse(volume: Float) {
        silence()
        deckVolume = volume
        pitch.bypass = true
        reset()
    }

    func reset() {
        pitch.rate = 1
        pitch.bypass = true
        overlapGain = 1
        updateOutputVolume()
        for band in eq.bands { band.gain = 0 }
        eq.bypass = true
    }

    func prepareForTransition(_ plan: AutoMixTransitionPlan, deck: Deck) {
        let outgoing = deck == .outgoing
        let rates = outgoing ? (1.0, plan.outgoingEndPlaybackRate) : (plan.incomingStartPlaybackRate, 1.0)
        let needsPitch = abs(rates.0 - 1.0) > 0.0001 || abs(rates.1 - 1.0) > 0.0001
        if needsPitch {
            pitch.rate = Float(rates.0)
            if pitch.bypass { pitch.bypass = false }
        } else {
            pitch.rate = 1
            if !pitch.bypass { pitch.bypass = true }
        }
    }

    func apply(_ plan: AutoMixTransitionPlan, deck: Deck, progress: Double) {
        let outgoing = deck == .outgoing
        let rates = outgoing ? (1.0, plan.outgoingEndPlaybackRate) : (plan.incomingStartPlaybackRate, 1.0)
        let targetRate = AutoMixTempoEnvelope.playbackRate(at: progress, startRate: rates.0, endRate: rates.1)
        let needsPitch = abs(rates.0 - 1.0) > 0.0001 || abs(rates.1 - 1.0) > 0.0001
        if needsPitch {
            if !outgoing && progress >= 1.0 && abs(Double(targetRate) - 1.0) <= 0.0005 {
                pitch.rate = 1
                if !pitch.bypass { pitch.bypass = true }
            } else {
                if pitch.bypass { pitch.bypass = false }
                pitch.rate = targetRate
            }
        } else {
            pitch.rate = 1
            if !pitch.bypass { pitch.bypass = true }
        }
        let gains = AutoMixFadeEnvelope.gains(at: progress)
        let clampedProgress = Float(min(max(progress, 0), 1))
        let smooth = clampedProgress * clampedProgress * (3 - 2 * clampedProgress)
        let loudnessScale: Float = outgoing
            ? (1 + (plan.outgoingEndGainScale - 1) * smooth)
            : (plan.incomingStartGainScale + (1 - plan.incomingStartGainScale) * smooth)
        overlapGain = (outgoing ? gains.outgoing : gains.incoming) * loudnessScale
        updateOutputVolume()
        let adjustments = AutoMixEqualizerEnvelope.adjustments(at: progress)
        let bands = outgoing ? adjustments.outgoing : adjustments.incoming
        let allZero = bands.low == 0 && bands.mid == 0 && bands.high == 0
        if allZero {
            if !eq.bypass {
                eq.bands[0].gain = 0
                eq.bands[1].gain = 0
                eq.bands[2].gain = 0
                eq.bypass = true
            }
        } else {
            if eq.bypass { eq.bypass = false }
            eq.bands[0].gain = bands.low
            eq.bands[1].gain = bands.mid
            eq.bands[2].gain = bands.high
        }
    }
}
