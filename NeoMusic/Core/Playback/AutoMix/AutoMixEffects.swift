// Multi-style AutoMix audio effects (3-band EQ, sweeping HPF/LPF filters, tempo stretching, and beat-synced echo).
// Transition styles adapted from BitChord (GPL-3.0). See AutoMixNotices.txt.
import AVFoundation

@PlaybackAudioActor final class AutoMixEffects {
    enum Deck { case outgoing, incoming }
    private let pitch = AVAudioUnitTimePitch()
    private let eq = AVAudioUnitEQ(numberOfBands: 5)
    private let dryMixer = AVAudioMixerNode()
    private let echoSendMixer = AVAudioMixerNode()
    private let delay = AVAudioUnitDelay()
    let output = AVAudioMixerNode()

    var playbackRate: Double { Double(pitch.rate) }
    var latency: TimeInterval {
        let pitchLatency = pitch.bypass ? 0 : max(0, pitch.auAudioUnit.latency)
        let eqLatency = eq.bypass ? 0 : max(0, eq.auAudioUnit.latency)
        return pitchLatency + eqLatency
    }

    private var overlapGain: Float = 0
    private var echoSendGain: Float = 0
    var effectiveAudibleGain: Float { deckVolume * overlapGain }
    var deckVolume: Float = 0 {
        didSet { updateOutputVolume() }
    }

    init(engine: AVAudioEngine, source: AVAudioNode, format: AVAudioFormat, destination: AVAudioMixerNode) throws {
        let nodes: [AVAudioNode] = [pitch, eq, dryMixer, echoSendMixer, delay, output]
        for node in nodes { engine.attach(node) }
        do {
            try SharedAudioGraph.connectNode(output, to: destination, format: format, on: engine)
            try SharedAudioGraph.connectNode(dryMixer, to: output, format: format, on: engine)
            try SharedAudioGraph.connectNode(delay, to: output, format: format, on: engine)
            try SharedAudioGraph.connectNode(echoSendMixer, to: delay, format: format, on: engine)
            engine.connect(
                eq,
                to: [
                    AVAudioConnectionPoint(node: dryMixer, bus: 0),
                    AVAudioConnectionPoint(node: echoSendMixer, bus: 0),
                ],
                fromBus: 0,
                format: format
            )
            try SharedAudioGraph.connectNode(pitch, to: eq, format: format, on: engine)
            try SharedAudioGraph.connectNode(source, to: pitch, format: format, on: engine)
        } catch {
            for node in nodes {
                engine.disconnectNodeOutput(node)
                engine.detach(node)
            }
            throw error
        }

        // Band 0: Low Shelf (200 Hz)
        eq.bands[0].filterType = .lowShelf
        eq.bands[0].frequency = 200
        eq.bands[0].bypass = false
        // Band 1: Mid Parametric (1000 Hz)
        eq.bands[1].filterType = .parametric
        eq.bands[1].frequency = 1000
        eq.bands[1].bandwidth = 1.2
        eq.bands[1].bypass = false
        // Band 2: High Shelf (4000 Hz)
        eq.bands[2].filterType = .highShelf
        eq.bands[2].frequency = 4000
        eq.bands[2].bypass = false
        // Band 3: Sweeping High-Pass Filter
        eq.bands[3].filterType = .highPass
        eq.bands[3].frequency = Float(AutoMixStyles.openLow)
        eq.bands[3].bypass = true
        // Band 4: Sweeping Low-Pass Filter
        eq.bands[4].filterType = .lowPass
        eq.bands[4].frequency = Float(AutoMixStyles.openHigh)
        eq.bands[4].bypass = true

        delay.wetDryMix = 100
        delay.feedback = 50
        delay.lowPassCutoff = 3500
        delay.delayTime = 0.5
        delay.bypass = true

        prepareForReuse(volume: 0)
    }

    func silence() {
        overlapGain = 0
        echoSendGain = 0
        delay.reset()
        delay.bypass = true
        updateOutputVolume()
    }

    func teardown(from engine: AVAudioEngine) {
        silence()
        delay.reset()
        for node in [output, delay, echoSendMixer, dryMixer, eq, pitch] where node.engine === engine {
            engine.disconnectNodeOutput(node)
            engine.detach(node)
        }
    }

    private func updateOutputVolume() {
        dryMixer.outputVolume = overlapGain
        echoSendMixer.outputVolume = echoSendGain
        output.outputVolume = deckVolume
    }

    func prepareForReuse(volume: Float) {
        silence()
        deckVolume = volume
        pitch.bypass = true
        reset()
        pitch.reset()
    }

    func resetPitchClock() {
        pitch.reset()
    }

    func reset() {
        pitch.rate = 1
        pitch.bypass = true
        overlapGain = 1
        echoSendGain = 0
        delay.reset()
        delay.bypass = true
        updateOutputVolume()
        eq.bands[0].gain = 0
        eq.bands[1].gain = 0
        eq.bands[2].gain = 0
        eq.bands[3].frequency = Float(AutoMixStyles.openLow)
        eq.bands[3].bypass = true
        eq.bands[4].frequency = Float(AutoMixStyles.openHigh)
        eq.bands[4].bypass = true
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

        if outgoing && plan.style.echoes && plan.echoDelaySeconds > 0.02 {
            delay.reset()
            delay.delayTime = min(max(plan.echoDelaySeconds, 0.05), 2.0)
            delay.feedback = 50
            delay.lowPassCutoff = 3500
            delay.wetDryMix = 100
            delay.bypass = false
        } else {
            delay.reset()
            delay.bypass = true
        }
        echoSendGain = 0
    }

    func apply(_ plan: AutoMixTransitionPlan, deck: Deck, progress rawProgress: Double) {
        let progress = min(max(rawProgress, 0.0), 1.0)
        let outgoing = deck == .outgoing
        let style = plan.style

        // 1. Tempo envelope: incoming stays tempo-locked through the blend, then glides smoothly to 1.0 over the final 25%.
        let startRate = outgoing ? 1.0 : plan.incomingStartPlaybackRate
        let endRate = outgoing ? plan.outgoingEndPlaybackRate : 1.0
        let needsPitch = abs(startRate - 1.0) > 0.0001 || abs(endRate - 1.0) > 0.0001
        if needsPitch {
            let targetRate: Float
            if !outgoing && style.beatMatched {
                // Keep beat-locked across the blend (0..0.78), then glide gently back to 1.0 (0.78..1.0)
                let glideProgress = max(0.0, (progress - 0.78) / 0.22)
                targetRate = AutoMixTempoEnvelope.playbackRate(at: glideProgress, startRate: startRate, endRate: 1.0)
            } else {
                targetRate = AutoMixTempoEnvelope.playbackRate(at: progress, startRate: startRate, endRate: endRate)
            }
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

        // 2. Dry gain + loudness alignment
        let styleGain = Float(AutoMixStyles.value(style: style, outgoing: outgoing, lane: .gain, at: progress))
        let clampedProgress = Float(progress)
        let smooth = clampedProgress * clampedProgress * (3 - 2 * clampedProgress)
        let loudnessScale: Float = outgoing
            ? (1 + (plan.outgoingEndGainScale - 1) * smooth)
            : (plan.incomingStartGainScale + (1 - plan.incomingStartGainScale) * smooth)
        overlapGain = styleGain * loudnessScale

        // 3. Beat-synced echo send (outgoing only)
        if outgoing && style.echoes && !delay.bypass {
            let send = Float(AutoMixStyles.value(style: style, outgoing: true, lane: .echo, at: progress))
            echoSendGain = send * 0.75 * loudnessScale
        } else {
            echoSendGain = 0
        }
        updateOutputVolume()

        // 4. 3-band EQ + sweeping HPF / LPF filters
        let low = Float(AutoMixStyles.value(style: style, outgoing: outgoing, lane: .low, at: progress))
        let mid = Float(AutoMixStyles.value(style: style, outgoing: outgoing, lane: .mid, at: progress))
        let high = Float(AutoMixStyles.value(style: style, outgoing: outgoing, lane: .high, at: progress))
        let hp = Float(AutoMixStyles.value(style: style, outgoing: outgoing, lane: .hp, at: progress))
        let lp = Float(AutoMixStyles.value(style: style, outgoing: outgoing, lane: .lp, at: progress))

        let hpActive = hp > 25.0
        let lpActive = lp < 19_500.0
        let eqActive = abs(low) > 0.05 || abs(mid) > 0.05 || abs(high) > 0.05 || hpActive || lpActive

        if !eqActive {
            if !eq.bypass {
                eq.bands[0].gain = 0
                eq.bands[1].gain = 0
                eq.bands[2].gain = 0
                eq.bands[3].bypass = true
                eq.bands[4].bypass = true
                eq.bypass = true
            }
        } else {
            if eq.bypass { eq.bypass = false }
            eq.bands[0].gain = low
            eq.bands[1].gain = mid
            eq.bands[2].gain = high
            eq.bands[3].frequency = max(20, min(18_000, hp))
            eq.bands[3].bypass = !hpActive
            eq.bands[4].frequency = max(100, min(20_000, lp))
            eq.bands[4].bypass = !lpActive
        }
    }
}
