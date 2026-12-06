// Adapted from MeloX (GPL-3.0). See AutoMixNotices.txt.
import Foundation

nonisolated struct AutoMixTransitionOverlapScorer {
    enum Deck { case outgoing, incoming }

    struct Profile {
        let referenceEnergy: Double
        let samples: [Sample]
    }

    struct Sample {
        let weightedEnergy: Double
        let weightedLow: Double
        let weightedMidPresence: Double
        let low: Double
        let mid: Double
        let high: Double
        let loudness: Double
    }

    private struct Step {
        let progress: Double
        let outgoingOffset: TimeInterval
        let incomingOffset: TimeInterval
        let outgoingGain: Double
        let incomingGain: Double
        let overlapGain: Double
    }

    private let steps: [Step]
    private let incomingDuration: TimeInterval

    init(duration: TimeInterval, outgoingEndRate: Double, incomingStartRate: Double) {
        let subdivisions = 16
        steps = (0...subdivisions).map { index in
            let progress = Double(index) / Double(subdivisions)
            let gains = AutoMixFadeEnvelope.gains(at: progress)
            let outGain = Double(gains.outgoing)
            let inGain = Double(gains.incoming)
            return Step(
                progress: progress,
                outgoingOffset: AutoMixTempoEnvelope.contentDuration(
                    wallClockDuration: duration, startRate: 1, endRate: outgoingEndRate, through: progress),
                incomingOffset: AutoMixTempoEnvelope.contentDuration(
                    wallClockDuration: duration, startRate: incomingStartRate, endRate: 1, through: progress),
                outgoingGain: outGain, incomingGain: inGain, overlapGain: min(outGain, inGain))
        }
        incomingDuration = AutoMixTempoEnvelope.contentDuration(
            wallClockDuration: duration, startRate: incomingStartRate, endRate: 1)
    }

    func profile(for analysis: AutoMixTrackAnalysis, start: TimeInterval, deck: Deck) -> Profile {
        let referenceTime = deck == .outgoing ? start : max(start + incomingDuration - 1, start)
        return Profile(
            referenceEnergy: Double(AutoMixTransitionSignalMetrics.meanEnergy(from: referenceTime, duration: 1, analysis: analysis)),
            samples: steps.map { step in
                let isOutgoing = deck == .outgoing
                let time = start + (isOutgoing ? step.outgoingOffset : step.incomingOffset)
                let gain = isOutgoing ? step.outgoingGain : step.incomingGain
                let energy = Double(analysis.energy(at: time))
                let spectrum = analysis.spectralProfile(at: time)
                let low = Double(spectrum.low)
                let mid = Double(spectrum.mid)
                let high = Double(spectrum.high)
                let midPresence = max(mid - 0.3, 0) * energy
                return Sample(
                    weightedEnergy: energy * gain,
                    weightedLow: low * gain,
                    weightedMidPresence: midPresence * gain,
                    low: low, mid: mid, high: high,
                    loudness: Double(analysis.loudness(at: time)))
            })
    }

    func penalty(outgoing: Profile, incoming: Profile, maxPenalty: Double = .infinity) -> Double {
        let divisor = Double(steps.count)
        let threshold = maxPenalty * divisor
        let refStart = outgoing.referenceEnergy
        let refDelta = incoming.referenceEnergy - refStart
        var weightedSum = 0.0

        for index in steps.indices {
            let step = steps[index]
            let outS = outgoing.samples[index]
            let inS = incoming.samples[index]
            let combinedEnergy = outS.weightedEnergy + inS.weightedEnergy
            let expectedEnergy = refStart + refDelta * step.progress
            let continuity = min(abs(combinedEnergy - expectedEnergy), 1)
            let lowCrowding = min(outS.weightedLow, inS.weightedLow)
            let midCrowding = min(outS.weightedMidPresence, inS.weightedMidPresence)
            let overlapGain = step.overlapGain
            let spectralDiff = (abs(outS.low - inS.low) + abs(outS.mid - inS.mid) + abs(outS.high - inS.high)) * overlapGain
            let loudnessDiff: Double
            if outS.loudness.isFinite && inS.loudness.isFinite {
                loudnessDiff = min(abs(outS.loudness - inS.loudness) / 18, 1) * overlapGain
            } else {
                loudnessDiff = 0
            }
            weightedSum += continuity * 0.36 + lowCrowding * 0.22 + midCrowding * 0.17
                + spectralDiff * 0.1 + loudnessDiff * 0.15
            if weightedSum >= threshold {
                return min(weightedSum / divisor, 1)
            }
        }

        return min(weightedSum / divisor, 1)
    }
}
