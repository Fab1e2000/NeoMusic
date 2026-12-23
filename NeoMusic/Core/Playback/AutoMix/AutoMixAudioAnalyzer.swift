// Adapted from MeloX (GPL-3.0). See AutoMixNotices.txt.
import CoreML
import Foundation

nonisolated struct AutoMixSpectralProfile: Sendable {
    let low: Float
    let mid: Float
    let high: Float
}

nonisolated struct AutoMixMusicalKey: Codable, Equatable, Sendable {
    /// Pitch class 0...11 (C = 0, C# = 1, ..., B = 11).
    let pitchClass: Int
    let isMajor: Bool
    let confidence: Double

    private static let majorCamelotNumbers = [8, 3, 10, 5, 12, 7, 2, 9, 4, 11, 6, 1]
    // Krumhansl-Schmuckler tonal key profiles (C = 0 ... B = 11).
    private static let majorTemplate: [Double] = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88]
    private static let minorTemplate: [Double] = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17]

    var camelotNumber: Int {
        let normalized = ((pitchClass % 12) + 12) % 12
        let majorIndex = isMajor ? normalized : (normalized + 3) % 12
        return Self.majorCamelotNumbers[majorIndex]
    }

    func camelotDistance(to other: AutoMixMusicalKey) -> Int {
        let step = abs(camelotNumber - other.camelotNumber)
        let ringDistance = min(step, 12 - step)
        let modeDistance = isMajor == other.isMajor ? 0 : 1
        return ringDistance + modeDistance
    }

    static func estimate(from chroma: [Double]) -> AutoMixMusicalKey? {
        guard chroma.count == 12 else { return nil }
        let total = chroma.reduce(0, +)
        guard total.isFinite, total > 0 else { return nil }
        let normalized = chroma.map { $0 / total }

        var bestPitchClass = 0
        var bestIsMajor = true
        var bestCorrelation = -Double.infinity

        for tonic in 0..<12 {
            let majorScore = pearsonCorrelation(normalized, rotatedTemplate: majorTemplate, shift: tonic)
            if majorScore > bestCorrelation {
                bestCorrelation = majorScore
                bestPitchClass = tonic
                bestIsMajor = true
            }
            let minorScore = pearsonCorrelation(normalized, rotatedTemplate: minorTemplate, shift: tonic)
            if minorScore > bestCorrelation {
                bestCorrelation = minorScore
                bestPitchClass = tonic
                bestIsMajor = false
            }
        }

        guard bestCorrelation.isFinite, bestCorrelation > 0.35 else { return nil }
        return AutoMixMusicalKey(
            pitchClass: bestPitchClass,
            isMajor: bestIsMajor,
            confidence: min(max(bestCorrelation, 0), 1)
        )
    }

    private static func pearsonCorrelation(_ values: [Double], rotatedTemplate template: [Double], shift: Int) -> Double {
        var meanX = 0.0
        var meanY = 0.0
        for i in 0..<12 {
            meanX += values[i]
            meanY += template[(i - shift + 12) % 12]
        }
        meanX /= 12
        meanY /= 12
        var num = 0.0
        var denomX = 0.0
        var denomY = 0.0
        for i in 0..<12 {
            let dx = values[i] - meanX
            let dy = template[(i - shift + 12) % 12] - meanY
            num += dx * dy
            denomX += dx * dx
            denomY += dy * dy
        }
        let denom = sqrt(denomX * denomY)
        guard denom > 1e-12 else { return 0 }
        return num / denom
    }
}

nonisolated struct AutoMixTrackAnalysis: Codable, Equatable, Sendable {
    let bpm: Double
    let confidence: Double
    let beats: [TimeInterval]
    let downbeats: [TimeInterval]
    let regionStart: TimeInterval
    let normalizedEnergy: [Float]
    let loudnessDecibels: [Float]
    let lowFrequencyRatios: [Float]
    let midFrequencyRatios: [Float]
    let highFrequencyRatios: [Float]
    let spectralNovelty: [Float]
    let modelBeatActivations: [Float]
    let modelDownbeatActivations: [Float]
    var musicalKey: AutoMixMusicalKey? = nil

    func energy(at absoluteTime: TimeInterval) -> Float { value(in: normalizedEnergy, at: absoluteTime) }

    func loudness(at absoluteTime: TimeInterval) -> Float {
        value(in: loudnessDecibels, at: absoluteTime, fallback: -120)
    }

    func spectralProfile(at absoluteTime: TimeInterval) -> AutoMixSpectralProfile {
        AutoMixSpectralProfile(
            low: value(in: lowFrequencyRatios, at: absoluteTime),
            mid: value(in: midFrequencyRatios, at: absoluteTime),
            high: value(in: highFrequencyRatios, at: absoluteTime))
    }

    func novelty(at absoluteTime: TimeInterval) -> Float { value(in: spectralNovelty, at: absoluteTime) }

    func leadingAudibleTime(thresholdDB: Float = -50, maxTrim: TimeInterval = 15) -> TimeInterval {
        guard !loudnessDecibels.isEmpty else { return 0 }
        let framesPerSecond = 50.0
        let requiredConsecutive = 3
        var run = 0
        for (index, db) in loudnessDecibels.enumerated() {
            if db >= thresholdDB {
                run += 1
                if run >= requiredConsecutive {
                    let firstAudibleFrame = index - requiredConsecutive + 1
                    let rawTime = regionStart + Double(firstAudibleFrame) / framesPerSecond
                    return min(max(0, rawTime - 0.1), maxTrim)
                }
            } else {
                run = 0
            }
        }
        return 0
    }

    func trailingAudibleTime(duration: TimeInterval, thresholdDB: Float = -50, maxTrim: TimeInterval = 20) -> TimeInterval {
        guard !loudnessDecibels.isEmpty, duration > 1 else { return duration }
        let framesPerSecond = 50.0
        let lastFrame = min(loudnessDecibels.count - 1, max(0, Int(((duration - regionStart) * framesPerSecond).rounded(.down))))
        let requiredConsecutive = 3
        var run = 0
        for index in stride(from: lastFrame, through: 0, by: -1) {
            if loudnessDecibels[index] >= thresholdDB {
                run += 1
                if run >= requiredConsecutive {
                    let lastAudibleFrame = index + requiredConsecutive - 1
                    let rawTime = regionStart + Double(lastAudibleFrame) / framesPerSecond
                    let minEnd = max(1, duration - maxTrim)
                    return min(duration, max(minEnd, rawTime + 0.15))
                }
            } else {
                run = 0
            }
        }
        return duration
    }

    private func value(in values: [Float], at absoluteTime: TimeInterval, fallback: Float = 0) -> Float {
        let relativeTime = absoluteTime - regionStart
        let frame = Int((relativeTime * 50).rounded())
        guard values.indices.contains(frame) else { return fallback }
        return values[frame]
    }
}

nonisolated struct AnalyzedSong: Codable, Sendable {
    let duration: TimeInterval
    let track: AutoMixTrackAnalysis
}

nonisolated enum AutoMixAnalysisError: Error {
    case modelMissing, invalidModelOutput, invalidAudioBuffer, unsupportedFile, noPlan, graphUnavailable
}

nonisolated private final class SendableMLModel: @unchecked Sendable {
    let model: MLModel
    init(_ model: MLModel) { self.model = model }
}

actor AutoMixAudioAnalyzer {
    static let shared = AutoMixAudioAnalyzer()
    private var model: SendableMLModel?

    static func analyzeLocalFile(_ url: URL) async throws -> AnalyzedSong {
        let box = try await shared.loadModel()
        return try await analyzeConcurrently(url, box: box)
    }

    @concurrent
    private static func analyzeConcurrently(_ url: URL, box: SendableMLModel) async throws -> AnalyzedSong {
        let model = box.model
        let reader = try AutoMixPCMReader(url: url)
        let featureExtractor = try BeatNetFeatureExtractor()
        let expectedCount = BeatNetFeatureExtractor.frameCount * BeatNetFeatureExtractor.featureCount
        let inputArray = try MLMultiArray(
            shape: [
                1, NSNumber(value: BeatNetFeatureExtractor.frameCount),
                NSNumber(value: BeatNetFeatureExtractor.featureCount),
            ], dataType: .float32)
        let inputPointer = inputArray.dataPointer.bindMemory(to: Float.self, capacity: expectedCount)
        let provider = try MLDictionaryFeatureProvider(dictionary: ["features": inputArray])

        var sampleBuffer: [Float] = []
        sampleBuffer.reserveCapacity(BeatNetFeatureExtractor.sampleRate * Int(BeatNetFeatureExtractor.windowDuration))
        var segments: [AutoMixTrackAnalysis] = []
        var trackChroma = [Double](repeating: 0, count: 12)
        while try reader.nextWindow(into: &sampleBuffer) {
            try Task.checkCancellation()
            let start = Double(segments.count) * BeatNetFeatureExtractor.windowDuration
            let features = try featureExtractor.extract(from: sampleBuffer, intoFeatureBuffer: inputPointer)
            guard features.validFrameCount > 0 else { break }
            if features.chromaTotals.count == 12 {
                for i in 0..<12 { trackChroma[i] += features.chromaTotals[i] }
            }
            try Task.checkCancellation()
            let (beats, downbeats) = try activations(from: model, provider: provider)
            segments.append(BeatNetTemporalDecoder.decode(
                beatActivations: beats, downbeatActivations: downbeats,
                energy: features.normalizedEnergy, loudnessDecibels: features.loudnessDecibels,
                lowFrequencyRatios: features.lowFrequencyRatios, midFrequencyRatios: features.midFrequencyRatios,
                highFrequencyRatios: features.highFrequencyRatios, spectralNovelty: features.spectralNovelty,
                regionStart: start, validFrameCount: features.validFrameCount))
        }
        guard !segments.isEmpty else { throw AutoMixAnalysisError.invalidAudioBuffer }
        try Task.checkCancellation()
        var merged = mergeFullTrackSegments(segments, duration: reader.duration)
        merged.musicalKey = AutoMixMusicalKey.estimate(from: trackChroma)
        return AnalyzedSong(duration: reader.duration, track: merged)
    }

    nonisolated static func foldSegmentBPM(_ bpm: Double, toAnchor anchor: Double) -> Double {
        guard bpm > 0, anchor > 0 else { return bpm }
        var best = bpm
        var bestDistance = abs(bpm - anchor)
        for multiplier in [2.0, 0.5] {
            let candidate = bpm * multiplier
            guard candidate >= 50, candidate <= 220 else { continue }
            let distance = abs(candidate - anchor)
            if distance < bestDistance && (distance / anchor) <= 0.18 {
                best = candidate
                bestDistance = distance
            }
        }
        return best
    }

    private static func mergeFullTrackSegments(_ segments: [AutoMixTrackAnalysis], duration: TimeInterval)
        -> AutoMixTrackAnalysis
    {
        let framesPerSecond = 50.0
        let frameCount = max(Int(ceil(max(duration, 0.02) * framesPerSecond)), 1)
        var energy = Array(repeating: Float.zero, count: frameCount)
        var loudnessDecibels = Array(repeating: Float(-120), count: frameCount)
        var lowFrequencyRatios = energy
        var midFrequencyRatios = energy
        var highFrequencyRatios = energy
        var spectralNovelty = energy
        var modelBeatActivations = energy
        var modelDownbeatActivations = energy
        var beats: [TimeInterval] = []
        var downbeats: [TimeInterval] = []
        var bpmWeightedSum = 0.0
        var bpmWeight = 0.0
        var confidenceWeightedSum = 0.0
        var confidenceWeight = 0.0

        var dominantBPM = segments.first?.bpm ?? 120
        var dominantWeight = -1.0
        for segment in segments where segment.bpm > 0 {
            let segmentEnd = min(segment.regionStart + BeatNetFeatureExtractor.windowDuration, duration)
            let coveredDuration = max(segmentEnd - segment.regionStart, 0)
            let confidence = min(max(segment.confidence, 0), 1)
            let weight = coveredDuration * (0.25 + confidence * 0.75)
            if weight > dominantWeight {
                dominantWeight = weight
                dominantBPM = segment.bpm
            }
        }

        for segment in segments {
            let startFrame = Int((segment.regionStart * framesPerSecond).rounded())
            copy(segment.normalizedEnergy, into: &energy, at: startFrame)
            copy(segment.loudnessDecibels, into: &loudnessDecibels, at: startFrame)
            copy(segment.lowFrequencyRatios, into: &lowFrequencyRatios, at: startFrame)
            copy(segment.midFrequencyRatios, into: &midFrequencyRatios, at: startFrame)
            copy(segment.highFrequencyRatios, into: &highFrequencyRatios, at: startFrame)
            copy(segment.spectralNovelty, into: &spectralNovelty, at: startFrame)
            copy(segment.modelBeatActivations, into: &modelBeatActivations, at: startFrame)
            copy(segment.modelDownbeatActivations, into: &modelDownbeatActivations, at: startFrame)
            let segmentEnd = min(segment.regionStart + BeatNetFeatureExtractor.windowDuration, duration)
            for beat in segment.beats where beat >= segment.regionStart && beat < segmentEnd {
                beats.append(beat)
            }
            for downbeat in segment.downbeats where downbeat >= segment.regionStart && downbeat < segmentEnd {
                downbeats.append(downbeat)
            }

            let coveredDuration = max(segmentEnd - segment.regionStart, 0)
            let confidence = min(max(segment.confidence, 0), 1)
            let localBPMWeight = coveredDuration * (0.25 + confidence * 0.75)
            let alignedBPM = foldSegmentBPM(segment.bpm, toAnchor: dominantBPM)
            bpmWeightedSum += alignedBPM * localBPMWeight
            bpmWeight += localBPMWeight
            confidenceWeightedSum += confidence * coveredDuration
            confidenceWeight += coveredDuration
        }

        return AutoMixTrackAnalysis(
            bpm: bpmWeight > 0 ? bpmWeightedSum / bpmWeight : dominantBPM,
            confidence: confidenceWeight > 0
                ? confidenceWeightedSum / confidenceWeight : segments.first?.confidence ?? 0,
            beats: beats, downbeats: downbeats, regionStart: 0, normalizedEnergy: energy,
            loudnessDecibels: loudnessDecibels, lowFrequencyRatios: lowFrequencyRatios,
            midFrequencyRatios: midFrequencyRatios, highFrequencyRatios: highFrequencyRatios,
            spectralNovelty: spectralNovelty, modelBeatActivations: modelBeatActivations,
            modelDownbeatActivations: modelDownbeatActivations)
    }

    private static func copy(_ source: [Float], into destination: inout [Float], at startIndex: Int) {
        guard startIndex >= 0, startIndex < destination.count else { return }
        let count = min(source.count, destination.count - startIndex)
        guard count > 0 else { return }
        destination.replaceSubrange(startIndex..<(startIndex + count), with: source.prefix(count))
    }

    private func loadModel() throws -> SendableMLModel {
        if let model { return model }
        guard let modelURL = Bundle.main.url(forResource: "BeatNetBDA", withExtension: "mlmodelc") else {
            throw AutoMixAnalysisError.modelMissing
        }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        let loadedModel = SendableMLModel(try MLModel(contentsOf: modelURL, configuration: configuration))
        model = loadedModel
        return loadedModel
    }

    private static func activations(from model: MLModel, provider: MLFeatureProvider) throws -> (
        beats: [Float], downbeats: [Float]
    ) {
        try Task.checkCancellation()
        let prediction = try model.prediction(from: provider)
        let frameCount = BeatNetFeatureExtractor.frameCount
        guard let output = prediction.featureValue(for: "activations")?.multiArrayValue,
            output.shape.count == 3,
            output.shape[0].intValue == 1,
            output.shape[1].intValue == frameCount,
            output.shape[2].intValue == 2
        else { throw AutoMixAnalysisError.invalidModelOutput }

        let frameStride = output.strides[1].intValue
        let channelStride = output.strides[2].intValue
        var beats = [Float](repeating: 0, count: frameCount)
        var downbeats = [Float](repeating: 0, count: frameCount)

        switch output.dataType {
        case .float32:
            let ptr = output.dataPointer.assumingMemoryBound(to: Float.self)
            for frame in 0..<frameCount {
                let base = frame * frameStride
                beats[frame] = ptr[base]
                downbeats[frame] = ptr[base + channelStride]
            }
        case .float16:
            let ptr = output.dataPointer.assumingMemoryBound(to: Float16.self)
            for frame in 0..<frameCount {
                let base = frame * frameStride
                beats[frame] = Float(ptr[base])
                downbeats[frame] = Float(ptr[base + channelStride])
            }
        case .double:
            let ptr = output.dataPointer.assumingMemoryBound(to: Double.self)
            for frame in 0..<frameCount {
                let base = frame * frameStride
                beats[frame] = Float(ptr[base])
                downbeats[frame] = Float(ptr[base + channelStride])
            }
        default:
            for frame in 0..<frameCount {
                beats[frame] = output[[0, NSNumber(value: frame), 0]].floatValue
                downbeats[frame] = output[[0, NSNumber(value: frame), 1]].floatValue
            }
        }
        return (beats, downbeats)
    }

}

nonisolated private enum BeatNetTemporalDecoder {
    private static let framesPerSecond = 50.0

    static func decode(
        beatActivations: [Float], downbeatActivations: [Float], energy: [Float], loudnessDecibels: [Float],
        lowFrequencyRatios: [Float], midFrequencyRatios: [Float], highFrequencyRatios: [Float],
        spectralNovelty: [Float], regionStart: TimeInterval, validFrameCount: Int? = nil
    ) -> AutoMixTrackAnalysis {
        let activeCount = min(max(validFrameCount ?? beatActivations.count, 1), min(beatActivations.count, downbeatActivations.count))
        let activeBeats = Array(beatActivations.prefix(activeCount))
        let activeDownbeats = Array(downbeatActivations.prefix(activeCount))

        let lagRange = 12...55
        let correlationScores = BeatNetFeatureExtractor.autocorrelationScores(
            values: activeBeats, lagRange: lagRange)
        var bestLag = lagRange.lowerBound
        var bestScore: Float = -.infinity
        for (offset, score) in correlationScores.enumerated() where score > bestScore {
            bestScore = score
            bestLag = lagRange.lowerBound + offset
        }
        bestLag = correctedLag(bestLag, scores: correlationScores, lagRange: lagRange)

        let phase = strongestPhase(values: activeBeats, period: bestLag)
        let beatFrames = refinedBeatFrames(values: activeBeats, phase: phase, period: bestLag)
        let downbeatPhase = strongestDownbeatPhase(values: activeDownbeats, beatFrames: beatFrames)
        let downbeatFrames = beatFrames.enumerated().compactMap { index, frame in
            index % 4 == downbeatPhase ? frame : nil
        }
        let confidence = confidence(
            beatActivations: activeBeats, downbeatActivations: activeDownbeats, beatFrames: beatFrames,
            downbeatFrames: downbeatFrames, correlationScore: bestScore)
        return AutoMixTrackAnalysis(
            bpm: framesPerSecond * 60 / Double(bestLag), confidence: confidence,
            beats: beatFrames.map { regionStart + Double($0) / framesPerSecond },
            downbeats: downbeatFrames.map { regionStart + Double($0) / framesPerSecond }, regionStart: regionStart,
            normalizedEnergy: Array(energy.prefix(activeCount)),
            loudnessDecibels: Array(loudnessDecibels.prefix(activeCount)),
            lowFrequencyRatios: Array(lowFrequencyRatios.prefix(activeCount)),
            midFrequencyRatios: Array(midFrequencyRatios.prefix(activeCount)),
            highFrequencyRatios: Array(highFrequencyRatios.prefix(activeCount)),
            spectralNovelty: Array(spectralNovelty.prefix(activeCount)),
            modelBeatActivations: activeBeats,
            modelDownbeatActivations: activeDownbeats)
    }

    private static func correctedLag(_ lag: Int, scores: [Float], lagRange: ClosedRange<Int>) -> Int {
        let bpm = framesPerSecond * 60 / Double(lag)
        if bpm > 180 {
            let slowerLag = lag * 2
            if lagRange.contains(slowerLag),
                score(for: slowerLag, scores: scores, lagRange: lagRange) >= score(
                    for: lag, scores: scores, lagRange: lagRange) * 0.86
            {
                return slowerLag
            }
        } else if bpm < 75 {
            let fasterLag = lag / 2
            if lagRange.contains(fasterLag),
                score(for: fasterLag, scores: scores, lagRange: lagRange) >= score(
                    for: lag, scores: scores, lagRange: lagRange) * 0.9
            {
                return fasterLag
            }
        }
        return lag
    }

    private static func score(for lag: Int, scores: [Float], lagRange: ClosedRange<Int>) -> Float {
        scores[lag - lagRange.lowerBound]
    }

    private static func strongestPhase(values: [Float], period: Int) -> Int {
        var bestPhase = 0
        var bestScore: Float = -.infinity
        for phase in 0..<period {
            var score: Float = 0
            var frame = phase
            while frame < values.count {
                score += values[frame]
                frame += period
            }
            if score > bestScore {
                bestScore = score
                bestPhase = phase
            }
        }
        return bestPhase
    }

    private static func refinedBeatFrames(values: [Float], phase: Int, period: Int) -> [Int] {
        var frames: [Int] = []
        var nominalFrame = phase
        while nominalFrame < values.count {
            let lowerBound = max(nominalFrame - 2, 0)
            let upperBound = min(nominalFrame + 2, values.count - 1)
            let range = lowerBound...upperBound
            if let frame = range.max(by: { values[$0] < values[$1] }), frames.last != frame { frames.append(frame) }
            nominalFrame += period
        }
        return frames
    }

    private static func strongestDownbeatPhase(values: [Float], beatFrames: [Int]) -> Int {
        guard !beatFrames.isEmpty else { return 0 }
        return (0..<4).max { left, right in
            let leftScore = stride(from: left, to: beatFrames.count, by: 4).reduce(Float.zero) {
                $0 + values[beatFrames[$1]]
            }
            let rightScore = stride(from: right, to: beatFrames.count, by: 4).reduce(Float.zero) {
                $0 + values[beatFrames[$1]]
            }
            return leftScore < rightScore
        } ?? 0
    }

    private static func confidence(
        beatActivations: [Float], downbeatActivations: [Float], beatFrames: [Int], downbeatFrames: [Int],
        correlationScore: Float
    ) -> Double {
        let background = beatActivations.reduce(0, +) / Float(max(beatActivations.count, 1))
        let beatMean = beatFrames.reduce(Float.zero) { $0 + beatActivations[$1] } / Float(max(beatFrames.count, 1))
        let downbeatMean =
            downbeatFrames.reduce(Float.zero) { $0 + downbeatActivations[$1] } / Float(max(downbeatFrames.count, 1))
        let contrast = max((beatMean - background) / max(1 - background, 0.01), 0)
        let value = contrast * 0.5 + max(correlationScore, 0) * 0.35 + downbeatMean * 0.15
        return Double(min(max(value, 0), 1))
    }
}
