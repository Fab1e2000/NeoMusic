// Adapted from MeloX (GPL-3.0). See AutoMixNotices.txt.
import Foundation

nonisolated struct AutoMixTransitionOverlapScorer {
    enum Deck { case outgoing, incoming }

    struct Profile {
        let referenceEnergy: Double
        let samples: [Sample]
    }

    struct Sample {
        let energy: Double
        let spectrum: AutoMixSpectralProfile
        let loudness: Double
    }

    private struct Step {
        let progress: Double
        let outgoingOffset: TimeInterval
        let incomingOffset: TimeInterval
        let outgoingGain: Double
        let incomingGain: Double
    }

    private let steps: [Step]
    private let incomingDuration: TimeInterval

    init(duration: TimeInterval, outgoingEndRate: Double, incomingStartRate: Double) {
        let subdivisions = 16
        steps = (0...subdivisions).map { index in
            let progress = Double(index) / Double(subdivisions)
            let gains = AutoMixFadeEnvelope.gains(at: progress)
            return Step(
                progress: progress,
                outgoingOffset: AutoMixTempoEnvelope.contentDuration(
                    wallClockDuration: duration, startRate: 1, endRate: outgoingEndRate, through: progress),
                incomingOffset: AutoMixTempoEnvelope.contentDuration(
                    wallClockDuration: duration, startRate: incomingStartRate, endRate: 1, through: progress),
                outgoingGain: Double(gains.outgoing), incomingGain: Double(gains.incoming))
        }
        incomingDuration = AutoMixTempoEnvelope.contentDuration(
            wallClockDuration: duration, startRate: incomingStartRate, endRate: 1)
    }

    func profile(for analysis: AutoMixTrackAnalysis, start: TimeInterval, deck: Deck) -> Profile {
        let referenceTime = deck == .outgoing ? start : max(start + incomingDuration - 1, start)
        return Profile(
            referenceEnergy: Double(AutoMixTransitionSignalMetrics.meanEnergy(from: referenceTime, duration: 1, analysis: analysis)),
            samples: steps.map { step in
                let time = start + (deck == .outgoing ? step.outgoingOffset : step.incomingOffset)
                return Sample(energy: Double(analysis.energy(at: time)), spectrum: analysis.spectralProfile(at: time),
                              loudness: Double(analysis.loudness(at: time)))
            })
    }

    func penalty(outgoing: Profile, incoming: Profile) -> Double {
        var continuityPenalty = 0.0
        var lowFrequencyCrowding = 0.0
        var midFrequencyCrowding = 0.0
        var spectralMismatch = 0.0
        var loudnessMismatch = 0.0

        for index in steps.indices {
            let step = steps[index]
            let outgoingSample = outgoing.samples[index]
            let incomingSample = incoming.samples[index]
            let outgoingGain = step.outgoingGain
            let incomingGain = step.incomingGain
            let combinedEnergy = outgoingSample.energy * outgoingGain + incomingSample.energy * incomingGain
            let expectedEnergy = outgoing.referenceEnergy
                + (incoming.referenceEnergy - outgoing.referenceEnergy) * step.progress
            continuityPenalty += min(abs(combinedEnergy - expectedEnergy), 1)

            let outgoingProfile = outgoingSample.spectrum
            let incomingProfile = incomingSample.spectrum
            let overlapGain = min(outgoingGain, incomingGain)
            lowFrequencyCrowding += min(
                Double(outgoingProfile.low) * outgoingGain, Double(incomingProfile.low) * incomingGain)
            let outgoingMidPresence = max(Double(outgoingProfile.mid) - 0.3, 0) * outgoingSample.energy
            let incomingMidPresence = max(Double(incomingProfile.mid) - 0.3, 0) * incomingSample.energy
            midFrequencyCrowding += min(outgoingMidPresence * outgoingGain, incomingMidPresence * incomingGain)
            spectralMismatch += Self.spectralDifference(outgoingProfile, incomingProfile) * overlapGain
            loudnessMismatch += Self.loudnessDifference(outgoingSample.loudness, incomingSample.loudness) * overlapGain
        }

        let divisor = Double(steps.count)
        return min(
            continuityPenalty / divisor * 0.36 + lowFrequencyCrowding / divisor * 0.22 + midFrequencyCrowding
                / divisor * 0.17 + spectralMismatch / divisor * 0.1 + loudnessMismatch / divisor * 0.15, 1)
    }

    private static func spectralDifference(_ outgoing: AutoMixSpectralProfile, _ incoming: AutoMixSpectralProfile)
        -> Double
    {
        abs(Double(outgoing.low) - Double(incoming.low)) + abs(Double(outgoing.mid) - Double(incoming.mid))
            + abs(Double(outgoing.high) - Double(incoming.high))
    }

    private static func loudnessDifference(_ outgoing: Double, _ incoming: Double) -> Double {
        guard outgoing.isFinite, incoming.isFinite else { return 0 }
        return min(abs(outgoing - incoming) / 18, 1)
    }
}
