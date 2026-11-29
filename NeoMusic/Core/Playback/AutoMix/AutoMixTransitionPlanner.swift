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
}

enum AutoMixTransitionPlanner {
    static func plan(from outgoing: AnalyzedSong, to incoming: AnalyzedSong,
                     threshold: AutoMixThreshold) throws -> AutoMixTransitionPlan {
        let a = outgoing.track
        let b = incoming.track
        guard outgoing.duration > 1, incoming.duration > 1 else { throw AutoMixAnalysisError.noPlan }
        let fallback = fixedPlan(outgoingDuration: outgoing.duration, incomingDuration: incoming.duration)
        guard min(a.confidence, b.confidence) >= threshold.value, !a.beats.isEmpty, !b.beats.isEmpty,
              a.bpm.isFinite, a.bpm > 0, b.bpm.isFinite, b.bpm > 0 else { return fallback }

        let aligned = [b.bpm / 2, b.bpm, b.bpm * 2].min { abs($0 - a.bpm) < abs($1 - a.bpm) } ?? b.bpm
        let match = abs(a.bpm / aligned - 1) * 100 <= 5
        let outgoingRate = match ? min(max(aligned / a.bpm, 0.92), 1.08) : 1
        let incomingRate = match ? min(max(a.bpm / aligned, 0.92), 1.08) : 1
        let beat = 60 / a.bpm
        let desiredEnd = min(max(outgoing.duration - 16 * beat, 1), outgoing.duration)
        let duration = min(max(32 * (beat + 60 / aligned) / 2, 3), 32,
                           (desiredEnd - 0.5) * 2 / (1 + outgoingRate),
                           (incoming.duration - 0.5) * 2 / (1 + incomingRate))
        guard duration >= 1, let cut = AutoMixTransitionScorer.bestCandidate(
            outgoing: a, incoming: b, outgoingDuration: outgoing.duration, incomingDuration: incoming.duration,
            desiredOutgoingEnd: desiredEnd, transitionDuration: duration, outgoingEndRate: outgoingRate,
            incomingStartRate: incomingRate, skipsQuietOpening: true
        ) else { return fallback }
        return AutoMixTransitionPlan(kind: .smart, outgoingStartTime: cut.outgoingStartTime,
                                     incomingStartTime: cut.incomingStartTime, duration: duration,
                                     outgoingEndPlaybackRate: outgoingRate, incomingStartPlaybackRate: incomingRate)
    }

    static func fixedPlan(outgoingDuration: Double, incomingDuration: Double) -> AutoMixTransitionPlan {
        // MeloX reserves four bars at the estimated 120 BPM when it cannot select a beat grid.
        let end = min(max(outgoingDuration - 8, 1), outgoingDuration)
        let duration = min(8, end, max(incomingDuration - 1, 1))
        return AutoMixTransitionPlan(kind: .fallback, outgoingStartTime: max(0, end - duration),
                                     incomingStartTime: 0, duration: duration,
                                     outgoingEndPlaybackRate: 1, incomingStartPlaybackRate: 1)
    }
}

enum AutoMixFadeEnvelope {
    static func gains(at progress: Double) -> (outgoing: Float, incoming: Float) {
        let p = min(max(progress, 0), 1)
        let angle = p * p * (3 - 2 * p) * .pi / 2
        return (Float(cos(angle)), Float(sin(angle)))
    }
}
