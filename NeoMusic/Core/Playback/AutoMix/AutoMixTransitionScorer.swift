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

        // A beat's single-deck measurements are identical across all pairings.
        let overlap = AutoMixTransitionOverlapScorer(
            duration: transitionDuration, outgoingEndRate: outgoingEndRate, incomingStartRate: incomingStartRate)
        let incomingProfiles = incomingCandidates.map { beat in
            let quietPenalty = skipsQuietOpening ? max(
                0.2 - Double(AutoMixTransitionSignalMetrics.meanEnergy(
                    from: beat.time, duration: 1.5, analysis: incoming)), 0) / 0.2 : 0
            return CandidateProfile(
                beat: beat, analysis: incoming,
                contourPenalty: AutoMixTransitionSignalMetrics.incomingContourPenalty(at: beat.time, analysis: incoming),
                quietPenalty: quietPenalty,
                overlap: overlap.profile(for: incoming, start: beat.time, deck: .incoming))
        }
        let tempoPenalty = min(abs(incomingStartRate - 1) / 0.08, 1)

        var bestCandidate: AutoMixTransitionCandidate?
        for beat in outgoingCandidates {
            let timingPenalty = min(abs(beat.time - targetOutgoingStart) / max(transitionDuration * 1.75, 12), 1)
            let profile = CandidateProfile(
                beat: beat, analysis: outgoing,
                contourPenalty: AutoMixTransitionSignalMetrics.outgoingContourPenalty(at: beat.time, analysis: outgoing),
                quietPenalty: max(0.12 - Double(AutoMixTransitionSignalMetrics.meanEnergy(
                    from: beat.time, duration: 1.5, analysis: outgoing)), 0) / 0.12,
                overlap: overlap.profile(for: outgoing, start: beat.time, deck: .outgoing))
            for incoming in incomingProfiles {
                let phrasePenalty = (profile.phrasePenalty + incoming.phrasePenalty) / 2
                let boundaryPenalty = 1 - (profile.boundaryStrength + incoming.boundaryStrength) / 2
                let contourPenalty = (profile.contourPenalty + incoming.contourPenalty) / 2
                let overlapPenalty = overlap.penalty(outgoing: profile.overlap, incoming: incoming.overlap)
                let score = timingPenalty * 0.25 + phrasePenalty * 0.08 + boundaryPenalty * 0.19 + contourPenalty * 0.13
                    + incoming.quietPenalty * 0.09 + profile.quietPenalty * 0.05 + overlapPenalty * 0.17
                    + tempoPenalty * 0.04
                if let bestCandidate, score >= bestCandidate.score { continue }
                bestCandidate = AutoMixTransitionCandidate(
                    outgoingStartTime: beat.time, incomingStartTime: incoming.time, score: score)
            }
        }
        return bestCandidate
    }

    private struct CandidateProfile {
        let time: TimeInterval
        let phrasePenalty: Double
        let boundaryStrength: Double
        let contourPenalty: Double
        let quietPenalty: Double
        let overlap: AutoMixTransitionOverlapScorer.Profile

        init(beat: AutoMixBeatCandidate, analysis: AutoMixTrackAnalysis, contourPenalty: Double,
             quietPenalty: Double, overlap: AutoMixTransitionOverlapScorer.Profile) {
            time = beat.time
            phrasePenalty = AutoMixTransitionSignalMetrics.phrasePenalty(beatIndex: beat.index)
            boundaryStrength = AutoMixTransitionSignalMetrics.boundaryStrength(at: beat.time, analysis: analysis)
            self.contourPenalty = contourPenalty
            self.quietPenalty = quietPenalty
            self.overlap = overlap
        }
    }
}
