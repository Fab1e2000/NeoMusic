// Adapted from MeloX (GPL-3.0). See AutoMixNotices.txt.
import Foundation

enum AutoMixThreshold: String, CaseIterable, Sendable {
    case standard, relaxed

    var value: Double {
        switch self {
        case .standard: 0.42
        case .relaxed: 0.20
        }
    }
}

struct AutoMixTransitionPlan: Sendable {
    enum Kind: Sendable { case smart, fallback }
    let kind: Kind
    let outgoingStartTime: Double
    let incomingStartTime: Double
    let duration: Double
    let outgoingEndPlaybackRate: Double
    let incomingStartPlaybackRate: Double
    var outgoingEndGainScale: Float = 1
    var incomingStartGainScale: Float = 1
}

enum AutoMixTransitionPlanner {
    private static let keyConfidenceThreshold = 0.55

    static func plan(from outgoing: AnalyzedSong, to incoming: AnalyzedSong,
                     threshold: AutoMixThreshold) throws -> AutoMixTransitionPlan {
        let a = outgoing.track
        let b = incoming.track
        guard outgoing.duration > 1, incoming.duration > 1 else { throw AutoMixAnalysisError.noPlan }
        let fallback = fixedPlan(outgoing: outgoing, incoming: incoming)
        guard min(a.confidence, b.confidence) >= threshold.value, !a.beats.isEmpty, !b.beats.isEmpty,
              a.bpm.isFinite, a.bpm > 0, b.bpm.isFinite, b.bpm > 0 else { return fallback }

        let aligned = [b.bpm / 2, b.bpm, b.bpm * 2].min { abs($0 - a.bpm) < abs($1 - a.bpm) } ?? b.bpm
        let match = abs(a.bpm / aligned - 1) * 100 <= 5
        let outgoingRate = match ? min(max(aligned / a.bpm, 0.92), 1.08) : 1
        let incomingRate = match ? min(max(a.bpm / aligned, 0.92), 1.08) : 1
        let targetBeats = harmonicTargetBeats(outgoing: a.musicalKey, incoming: b.musicalKey)
        let beat = 60 / a.bpm
        let desiredEnd = min(max(outgoing.duration - min(16, targetBeats) * beat, 1), outgoing.duration)
        let duration = min(max(targetBeats * (beat + 60 / aligned) / 2, 3), 32,
                           (desiredEnd - 0.5) * 2 / (1 + outgoingRate),
                           (incoming.duration - 0.5) * 2 / (1 + incomingRate))
        guard duration >= 1, let cut = AutoMixTransitionScorer.bestCandidate(
            outgoing: a, incoming: b, outgoingDuration: outgoing.duration, incomingDuration: incoming.duration,
            desiredOutgoingEnd: desiredEnd, transitionDuration: duration, outgoingEndRate: outgoingRate,
            incomingStartRate: incomingRate, skipsQuietOpening: true
        ) else { return fallback }
        let gains = loudnessAlignmentScales(
            outgoing: a, outgoingStart: cut.outgoingStartTime,
            incoming: b, incomingStart: cut.incomingStartTime,
            duration: duration
        )
        return AutoMixTransitionPlan(kind: .smart, outgoingStartTime: cut.outgoingStartTime,
                                     incomingStartTime: cut.incomingStartTime, duration: duration,
                                     outgoingEndPlaybackRate: outgoingRate, incomingStartPlaybackRate: incomingRate,
                                     outgoingEndGainScale: gains.outgoingEnd, incomingStartGainScale: gains.incomingStart)
    }

    static func harmonicTargetBeats(outgoing: AutoMixMusicalKey?, incoming: AutoMixMusicalKey?) -> Double {
        guard let a = outgoing, let b = incoming,
              a.confidence >= keyConfidenceThreshold,
              b.confidence >= keyConfidenceThreshold else { return 32 }
        let distance = a.camelotDistance(to: b)
        if distance >= 3 { return 8 }
        if distance == 2 { return 16 }
        return 32
    }

    static func fixedPlan(outgoing: AnalyzedSong, incoming: AnalyzedSong) -> AutoMixTransitionPlan {
        let outgoingEnd = outgoing.track.trailingAudibleTime(duration: outgoing.duration)
        let incomingStart = incoming.track.leadingAudibleTime()
        let incomingAvailable = max(1, incoming.duration - incomingStart)
        let duration = min(8, max(1, outgoingEnd - 0.5), max(1, incomingAvailable - 0.5))
        let outgoingStart = max(0, outgoingEnd - duration)
        let gains = loudnessAlignmentScales(
            outgoing: outgoing.track, outgoingStart: outgoingStart,
            incoming: incoming.track, incomingStart: incomingStart,
            duration: duration
        )
        return AutoMixTransitionPlan(kind: .fallback, outgoingStartTime: outgoingStart,
                                     incomingStartTime: incomingStart, duration: duration,
                                     outgoingEndPlaybackRate: 1, incomingStartPlaybackRate: 1,
                                     outgoingEndGainScale: gains.outgoingEnd, incomingStartGainScale: gains.incomingStart)
    }

    static func fixedPlan(outgoingDuration: Double, incomingDuration: Double) -> AutoMixTransitionPlan {
        let end = min(max(outgoingDuration - 8, 1), outgoingDuration)
        let duration = min(8, end, max(incomingDuration - 1, 1))
        return AutoMixTransitionPlan(kind: .fallback, outgoingStartTime: max(0, end - duration),
                                     incomingStartTime: 0, duration: duration,
                                     outgoingEndPlaybackRate: 1, incomingStartPlaybackRate: 1)
    }

    static func loudnessAlignmentScales(
        outgoing: AutoMixTrackAnalysis, outgoingStart: TimeInterval,
        incoming: AutoMixTrackAnalysis, incomingStart: TimeInterval,
        duration: TimeInterval
    ) -> (outgoingEnd: Float, incomingStart: Float) {
        let window = min(max(duration, 2), 8)
        guard let outDB = meanAudibleLoudness(in: outgoing, from: max(0, outgoingStart - 4), duration: window),
              let inDB = meanAudibleLoudness(in: incoming, from: incomingStart, duration: window) else {
            return (1, 1)
        }
        let deltaDB = outDB - inDB
        guard abs(deltaDB) >= 0.75 else { return (1, 1) }
        if deltaDB < 0 {
            // Incoming track is louder: enter attenuated to match outgoing loudness, then smoothly bloom to 1.0.
            let attenuation = max(deltaDB, -6.0)
            return (1, Float(pow(10.0, attenuation / 20.0)))
        } else {
            // Outgoing track is louder: gently tuck outgoing down toward incoming loudness during handoff.
            let attenuation = max(-deltaDB, -6.0)
            return (Float(pow(10.0, attenuation / 20.0)), 1)
        }
    }

    private static func meanAudibleLoudness(in analysis: AutoMixTrackAnalysis, from start: TimeInterval,
                                            duration: TimeInterval) -> Double? {
        let steps = max(8, Int((duration * 10).rounded()))
        guard steps > 0 else { return nil }
        var sum = 0.0
        var count = 0
        for i in 0..<steps {
            let t = start + duration * (Double(i) + 0.5) / Double(steps)
            let db = Double(analysis.loudness(at: t))
            if db.isFinite, db > -55 {
                sum += db
                count += 1
            }
        }
        guard count >= 4 else { return nil }
        return sum / Double(count)
    }
}

enum AutoMixFadeEnvelope {
    static func gains(at progress: Double) -> (outgoing: Float, incoming: Float) {
        let p = min(max(progress, 0), 1)
        let angle = p * p * (3 - 2 * p) * .pi / 2
        return (Float(cos(angle)), Float(sin(angle)))
    }
}
