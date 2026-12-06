// Adapted from MeloX (GPL-3.0). See AutoMixNotices.txt.
import Foundation

nonisolated struct AutoMixTransitionCandidate: Sendable {
    let outgoingStartTime: TimeInterval
    let incomingStartTime: TimeInterval
    let score: Double
}

nonisolated enum AutoMixTransitionScorer {
    static func bestCandidate(
        outgoing: AutoMixTrackAnalysis, incoming: AutoMixTrackAnalysis, outgoingDuration: TimeInterval,
        incomingDuration: TimeInterval, desiredOutgoingEnd: TimeInterval, transitionDuration: TimeInterval,
        outgoingEndRate: Double, incomingStartRate: Double, skipsQuietOpening: Bool
    ) -> AutoMixTransitionCandidate? {
        let outgoingContentDuration = AutoMixTempoEnvelope.contentDuration(
            wallClockDuration: transitionDuration, startRate: 1, endRate: outgoingEndRate)
        let incomingContentDuration = AutoMixTempoEnvelope.contentDuration(
            wallClockDuration: transitionDuration, startRate: incomingStartRate, endRate: 1)
        let latestOutgoingStart = desiredOutgoingEnd - outgoingContentDuration
        let latestIncomingStart = min(incomingDuration * 0.25, 48, incomingDuration - incomingContentDuration - 0.25)
        guard latestOutgoingStart > 0, latestIncomingStart >= 0 else { return nil }

        let outgoingBeats = AutoMixTransitionSignalMetrics.beatCandidates(in: outgoing)
        let incomingBeats = AutoMixTransitionSignalMetrics.beatCandidates(in: incoming)
        guard !outgoingBeats.isEmpty, !incomingBeats.isEmpty else { return nil }

        let targetOutgoingStart = latestOutgoingStart
        let earliestOutgoingStart = max(
            outgoingDuration * 0.52, targetOutgoingStart - max(transitionDuration * 2, 24), outgoing.regionStart)
        var outgoingCandidates = outgoingBeats.filter {
            $0.time >= earliestOutgoingStart && $0.time <= latestOutgoingStart + 0.08
        }
        if outgoingCandidates.isEmpty {
            outgoingCandidates = outgoingBeats.filter { $0.time <= latestOutgoingStart + 0.08 }.suffix(48)
        }

        var incomingCandidates = incomingBeats.filter { $0.time >= 0 && $0.time <= latestIncomingStart + 0.08 }
        if incomingCandidates.isEmpty, latestIncomingStart >= 0 {
            incomingCandidates = [AutoMixBeatCandidate(time: 0, index: 0)]
        }
        guard !outgoingCandidates.isEmpty, !incomingCandidates.isEmpty else { return nil }

        let overlap = AutoMixTransitionOverlapScorer(
            duration: transitionDuration, outgoingEndRate: outgoingEndRate, incomingStartRate: incomingStartRate)
        let incomingProfiles = incomingCandidates.map { beat -> CandidateProfile in
            let after15 = Double(AutoMixTransitionSignalMetrics.meanEnergy(
                from: beat.time, duration: 1.5, analysis: incoming))
            let quietPenalty = skipsQuietOpening ? max(0.2 - after15, 0) / 0.2 : 0
            let phrasePenalty = AutoMixTransitionSignalMetrics.phrasePenalty(beatIndex: beat.index)
            let boundaryStrength = AutoMixTransitionSignalMetrics.boundaryStrength(
                at: beat.time, after15: after15, analysis: incoming)
            let contourPenalty = AutoMixTransitionSignalMetrics.incomingContourPenalty(
                at: beat.time, openingEnergy: after15, analysis: incoming)
            let baseTerm = phrasePenalty * 0.04 - boundaryStrength * 0.095 + contourPenalty * 0.065 + quietPenalty * 0.09
            return CandidateProfile(
                time: beat.time, baseTerm: baseTerm,
                overlap: overlap.profile(for: incoming, start: beat.time, deck: .incoming))
        }.sorted { $0.baseTerm < $1.baseTerm }
        let tempoTerm = min(abs(incomingStartRate - 1) / 0.08, 1) * 0.04
        let timingDivisor = max(transitionDuration * 1.75, 12)
        let minIncomingBase = incomingProfiles[0].baseTerm

        var bestCandidate: AutoMixTransitionCandidate?
        var bestScore = Double.infinity
        for beat in outgoingCandidates {
            let timingPenalty = min(abs(beat.time - targetOutgoingStart) / timingDivisor, 1)
            let after15 = Double(AutoMixTransitionSignalMetrics.meanEnergy(
                from: beat.time, duration: 1.5, analysis: outgoing))
            let quietPenalty = max(0.12 - after15, 0) / 0.12
            let phrasePenalty = AutoMixTransitionSignalMetrics.phrasePenalty(beatIndex: beat.index)
            let boundaryStrength = AutoMixTransitionSignalMetrics.boundaryStrength(
                at: beat.time, after15: after15, analysis: outgoing)
            let contourPenalty = AutoMixTransitionSignalMetrics.outgoingContourPenalty(
                at: beat.time, analysis: outgoing)
            let outgoingBase = timingPenalty * 0.25 + phrasePenalty * 0.04 + 0.19 - boundaryStrength * 0.095
                + contourPenalty * 0.065 + quietPenalty * 0.05 + tempoTerm
            if outgoingBase + minIncomingBase >= bestScore { continue }

            let outgoingOverlap = overlap.profile(for: outgoing, start: beat.time, deck: .outgoing)
            for incoming in incomingProfiles {
                let baseScore = outgoingBase + incoming.baseTerm
                if baseScore >= bestScore { break }
                let maxOverlapPenalty = (bestScore - baseScore) / 0.17
                let overlapPenalty = overlap.penalty(
                    outgoing: outgoingOverlap, incoming: incoming.overlap, maxPenalty: maxOverlapPenalty)
                let score = baseScore + overlapPenalty * 0.17
                if score < bestScore {
                    bestScore = score
                    bestCandidate = AutoMixTransitionCandidate(
                        outgoingStartTime: beat.time, incomingStartTime: incoming.time, score: score)
                }
            }
        }
        return bestCandidate
    }

    private struct CandidateProfile {
        let time: TimeInterval
        let baseTerm: Double
        let overlap: AutoMixTransitionOverlapScorer.Profile
    }
}
