// Adapted from MeloX (GPL-3.0). See AutoMixNotices.txt.
import Foundation

nonisolated struct AutoMixBeatCandidate: Sendable {
    let time: TimeInterval
    let index: Int
}

nonisolated enum AutoMixTransitionSignalMetrics {
    static func boundaryStrength(at time: TimeInterval, analysis: AutoMixTrackAnalysis) -> Double {
        let after = Double(meanEnergy(from: time, duration: 1.5, analysis: analysis))
        return boundaryStrength(at: time, after15: after, analysis: analysis)
    }

    static func boundaryStrength(at time: TimeInterval, after15: Double, analysis: AutoMixTrackAnalysis) -> Double {
        var novelty = 0.0
        for step in 0...16 {
            let offset = -0.8 + Double(step) * 0.1
            let value = Double(analysis.novelty(at: max(time + offset, 0)))
            if value > novelty { novelty = value }
        }
        let before = Double(meanEnergy(from: max(time - 1.5, 0), duration: 1.5, analysis: analysis))
        return min(novelty * 0.75 + abs(after15 - before) * 0.25, 1)
    }

    static func outgoingContourPenalty(at time: TimeInterval, analysis: AutoMixTrackAnalysis) -> Double {
        let before = Double(meanEnergy(from: max(time - 2, 0), duration: 2, analysis: analysis))
        let after = Double(meanEnergy(from: time, duration: 2, analysis: analysis))
        return min(max(after - before, 0), 1)
    }

    static func incomingContourPenalty(at time: TimeInterval, analysis: AutoMixTrackAnalysis) -> Double {
        let opening = Double(meanEnergy(from: time, duration: 1.5, analysis: analysis))
        return incomingContourPenalty(at: time, openingEnergy: opening, analysis: analysis)
    }

    static func incomingContourPenalty(at time: TimeInterval, openingEnergy: Double, analysis: AutoMixTrackAnalysis) -> Double {
        let following = Double(meanEnergy(from: time + 2, duration: 1.5, analysis: analysis))
        return min(max(openingEnergy - following, 0), 1)
    }

    static func phrasePenalty(beatIndex: Int) -> Double {
        let remainder = beatIndex % 16
        return Double(min(remainder, 16 - remainder)) / 8
    }

    static func meanEnergy(from startTime: TimeInterval, duration: TimeInterval, analysis: AutoMixTrackAnalysis)
        -> Float
    {
        let sampleCount = max(Int((duration / 0.1).rounded()), 1)
        let step = duration / Double(sampleCount)
        var sum: Float = 0
        for index in 0...sampleCount {
            sum += analysis.energy(at: startTime + Double(index) * step)
        }
        return sum / Float(sampleCount + 1)
    }

    static func beatCandidates(in analysis: AutoMixTrackAnalysis) -> [AutoMixBeatCandidate] {
        let sorted = (analysis.beats + analysis.downbeats).filter(\.isFinite).sorted()
        let boundaries = sorted.reduce(into: [TimeInterval]()) { result, time in
            guard let previous = result.last, abs(time - previous) < 0.08 else {
                result.append(time)
                return
            }
        }
        return boundaries.enumerated().map { AutoMixBeatCandidate(time: $0.element, index: $0.offset) }
    }
}
