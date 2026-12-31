// Core ML Beat This! + Open-Unmix audio analysis for NeoMusic AutoMix.
// Musical key estimation adapted from MeloX (GPL-3.0); beat/vocal tracking adapted from BitChord (GPL-3.0). See AutoMixNotices.txt.
import CoreML
import Foundation

nonisolated struct AutoMixSpectralProfile: Sendable {
    let low: Float
    let mid: Float
    let high: Float
}

nonisolated struct AutoMixBeatSide: Codable, Equatable, Sendable {
    let beats: [TimeInterval]
    let downbeats: [TimeInterval]
    let bpm: Double
    let confidence: Double
}

nonisolated struct AutoMixCurveWindow: Codable, Equatable, Sendable {
    let startTime: TimeInterval
    let frameRate: Double
    let values: [Float]

    var endTime: TimeInterval { startTime + Double(values.count) / frameRate }
}

nonisolated struct AutoMixEnergySample: Codable, Equatable, Sendable {
    let time: TimeInterval
    let energy: Double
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

    /// BitChord Camelot compatibility score: 3 same key, 2.5 neighbor or relative, 1 two steps, 0 clash.
    func camelotScore(to other: AutoMixMusicalKey) -> Double {
        let a = camelotNumber
        let b = other.camelotNumber
        let dist = min((a - b + 12) % 12, (b - a + 12) % 12)
        if isMajor == other.isMajor {
            switch dist {
            case 0: return 3.0
            case 1: return 2.5
            case 2: return 1.0
            default: return 0.0
            }
        }
        return dist == 0 ? 2.5 : 0.0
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

        guard bestCorrelation.isFinite, bestCorrelation > 0.25 else { return nil }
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
    var headBeats: AutoMixBeatSide? = nil
    var tailBeats: AutoMixBeatSide? = nil
    var vocalWindows: [AutoMixCurveWindow] = []
    var levelWindows: [AutoMixCurveWindow] = []
    var energyCurve: [AutoMixEnergySample] = []
    var introEndTime: TimeInterval = 0
    var outroStartTime: TimeInterval = 0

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
    case modelMissing, invalidModelOutput, invalidAudioBuffer, unsupportedFile, trackTooLong, noPlan, graphUnavailable
}

nonisolated private final class SendableMLModel: @unchecked Sendable {
    let model: MLModel
    init(_ model: MLModel) { self.model = model }
}

actor AutoMixAudioAnalyzer {
    static let shared = AutoMixAudioAnalyzer()
    private var beatModel: SendableMLModel?
    private var vocalModel: SendableMLModel?

    static func analyzeLocalFile(_ url: URL) async throws -> AnalyzedSong {
        let beatBox = try await shared.loadBeatModel()
        let vocalBox = try? await shared.loadVocalModel()
        return try await analyzeConcurrently(url, beatBox: beatBox, vocalBox: vocalBox)
    }

    @concurrent
    private static func analyzeConcurrently(
        _ url: URL,
        beatBox: SendableMLModel,
        vocalBox: SendableMLModel?
    ) async throws -> AnalyzedSong {
        try Task.checkCancellation()
        let (mono22k, duration) = try AutoMixPCMReader.readFullMono(url: url, targetSampleRate: AutoMixBeatSpectrogram.sampleRate)
        try Task.checkCancellation()

        // 1. Beat This! over opening 60s and closing 60s
        let beatWindowSec = 60.0
        let beatWindowSamples = Int(beatWindowSec * AutoMixBeatSpectrogram.sampleRate)
        let headSlice = Array(mono22k.prefix(min(mono22k.count, beatWindowSamples)))
        let headBeats = try runBeatThis(model: beatBox.model, mono22k: headSlice, offsetSeconds: 0.0)
        try Task.checkCancellation()

        let tailStartSec = max(0.0, duration - beatWindowSec)
        let tailStartIdx = min(mono22k.count, Int(tailStartSec * AutoMixBeatSpectrogram.sampleRate))
        let tailBeats: AutoMixBeatSide?
        if tailStartIdx == 0 {
            tailBeats = headBeats
        } else {
            let tailSlice = Array(mono22k[tailStartIdx...])
            tailBeats = try runBeatThis(model: beatBox.model, mono22k: tailSlice, offsetSeconds: tailStartSec)
        }
        try Task.checkCancellation()

        // 2. Open-Unmix vocals over opening 44s (2x22s) and closing 66s (3x22s)
        var vocalWindows: [AutoMixCurveWindow] = []
        if let vocalBox {
            let vWinSec = 22.0
            var ranges: [(Double, Double)] = []
            for s in [0.0, 22.0] where s < duration - 2.0 {
                ranges.append((s, min(duration, s + vWinSec)))
            }
            for k in [3, 2, 1] {
                let s = max(0.0, duration - Double(k) * vWinSec)
                let e = min(duration, s + vWinSec)
                if e - s > 2.0 && !ranges.contains(where: { abs($0.0 - s) < 1.0 }) {
                    ranges.append((s, e))
                }
            }
            ranges.sort { $0.0 < $1.0 }
            for (rs, re) in ranges {
                try Task.checkCancellation()
                if let (left, right) = try? AutoMixPCMReader.readStereoWindow(
                    url: url, startSeconds: rs, durationSeconds: re - rs,
                    targetSampleRate: AutoMixVocalSpectrogram.sampleRate
                ), let curve = try runVocalModel(model: vocalBox.model, left: left, right: right) {
                    vocalWindows.append(AutoMixCurveWindow(
                        startTime: rs,
                        frameRate: AutoMixVocalSpectrogram.frameRate,
                        values: curve
                    ))
                }
            }
        }
        try Task.checkCancellation()

        // 3. Whole-track 10 Hz level curve, 50 Hz loudness/energy curves, 240-pt energyCurve, intro/outro, and key
        let levelWindow = computeLevelWindow(mono22k: mono22k, sampleRate: AutoMixBeatSpectrogram.sampleRate)
        let (loudness50Hz, energy50Hz) = compute50HzCurves(mono22k: mono22k, sampleRate: AutoMixBeatSpectrogram.sampleRate)
        let (energyCurve, introEndTime, outroStartTime) = computeEnergyStructure(mono22k: mono22k, duration: duration)
        let musicalKey = AutoMixChromaExtractor.estimateKey(mono22k: mono22k)

        let primary = tailBeats ?? headBeats
        let bpm = primary?.bpm ?? 0
        let confidence = primary?.confidence ?? 0
        let beats = mergeSideTimes(head: headBeats?.beats ?? [], tail: tailBeats?.beats ?? [])
        let downbeats = mergeSideTimes(head: headBeats?.downbeats ?? [], tail: tailBeats?.downbeats ?? [])

        let track = AutoMixTrackAnalysis(
            bpm: bpm,
            confidence: confidence,
            beats: beats,
            downbeats: downbeats,
            regionStart: 0,
            normalizedEnergy: energy50Hz,
            loudnessDecibels: loudness50Hz,
            lowFrequencyRatios: [],
            midFrequencyRatios: [],
            highFrequencyRatios: [],
            spectralNovelty: [],
            modelBeatActivations: [],
            modelDownbeatActivations: [],
            musicalKey: musicalKey,
            headBeats: headBeats,
            tailBeats: tailBeats,
            vocalWindows: vocalWindows,
            levelWindows: levelWindow.map { [$0] } ?? [],
            energyCurve: energyCurve,
            introEndTime: introEndTime,
            outroStartTime: outroStartTime
        )
        return AnalyzedSong(duration: duration, track: track)
    }

    // MARK: - Core ML Model Loading

    private func loadBeatModel() throws -> SendableMLModel {
        if let beatModel { return beatModel }
        guard let url = Bundle.main.url(forResource: "BeatThis", withExtension: "mlmodelc") else {
            throw AutoMixAnalysisError.modelMissing
        }
        let config = MLModelConfiguration()
        config.computeUnits = .all
        let loaded = SendableMLModel(try MLModel(contentsOf: url, configuration: config))
        beatModel = loaded
        return loaded
    }

    private func loadVocalModel() throws -> SendableMLModel {
        if let vocalModel { return vocalModel }
        guard let url = Bundle.main.url(forResource: "VocalsUMXHQ", withExtension: "mlmodelc") else {
            throw AutoMixAnalysisError.modelMissing
        }
        let config = MLModelConfiguration()
        config.computeUnits = .all
        let loaded = SendableMLModel(try MLModel(contentsOf: url, configuration: config))
        vocalModel = loaded
        return loaded
    }

    // MARK: - Beat This! Inference & Peak Picking

    private static func runBeatThis(
        model: MLModel,
        mono22k: [Float],
        offsetSeconds: TimeInterval
    ) throws -> AutoMixBeatSide? {
        guard let spec = AutoMixBeatSpectrogram.compute(mono22k: mono22k), spec.frames > 0 else { return nil }
        let chunkFrames = AutoMixBeatSpectrogram.chunkFrames
        let border = AutoMixBeatSpectrogram.borderFrames
        let mels = AutoMixBeatSpectrogram.melCount
        let stride = chunkFrames - 2 * border

        var beatLogits = [Float](repeating: -10, count: spec.frames)
        var downbeatLogits = [Float](repeating: -10, count: spec.frames)

        let inputArray = try MLMultiArray(
            shape: [1, NSNumber(value: chunkFrames), NSNumber(value: mels)],
            dataType: .float32
        )
        let inputPtr = inputArray.dataPointer.bindMemory(to: Float.self, capacity: chunkFrames * mels)
        let provider = try MLDictionaryFeatureProvider(dictionary: ["input_spectrogram": inputArray])

        var start = 0
        while start < spec.frames {
            try Task.checkCancellation()
            let length = min(chunkFrames, spec.frames - start)
            if length <= 2 * border && start > 0 { break }

            inputPtr.initialize(repeating: 0, count: chunkFrames * mels)
            spec.values.withUnsafeBufferPointer { buf in
                inputPtr.update(from: buf.baseAddress! + start * mels, count: length * mels)
            }

            let prediction = try model.prediction(from: provider)
            guard let beatArr = prediction.featureValue(for: "beat")?.multiArrayValue,
                  let downbeatArr = prediction.featureValue(for: "downbeat")?.multiArrayValue else {
                throw AutoMixAnalysisError.invalidModelOutput
            }

            let keepFrom = start == 0 ? 0 : border
            let keepTo = (start + length >= spec.frames) ? length : (length - border)
            let bValues = read1DMultiArray(beatArr, count: length)
            let dValues = read1DMultiArray(downbeatArr, count: length)
            for idx in keepFrom..<keepTo {
                let target = start + idx
                if target < spec.frames {
                    beatLogits[target] = bValues[idx]
                    downbeatLogits[target] = dValues[idx]
                }
            }
            if start + length >= spec.frames { break }
            start += stride
        }

        let fps = AutoMixBeatSpectrogram.frameRate
        let beatFrames = pickPeaks(beatLogits)
        let beats = beatFrames.map { $0 / fps + offsetSeconds }
        guard beats.count >= 8 else { return nil }
        let bpm = tempoFromBeats(beats)
        guard bpm > 0 else { return nil }

        let rawDownbeats = pickPeaks(downbeatLogits).map { $0 / fps + offsetSeconds }
        var downbeatSet: [TimeInterval] = []
        for t in rawDownbeats {
            if let snapped = beats.min(by: { abs($0 - t) < abs($1 - t) }) {
                if !downbeatSet.contains(where: { abs($0 - snapped) < 1e-6 }) {
                    downbeatSet.append(snapped)
                }
            }
        }
        downbeatSet.sort()

        let peakLogits = beatFrames.map { frame -> Double in
            let idx = min(max(Int(frame.rounded()), 0), beatLogits.count - 1)
            return Double(beatLogits[idx])
        }
        let confidence = gridConfidence(beats: beats, peakLogits: peakLogits)
        return AutoMixBeatSide(beats: beats, downbeats: downbeatSet, bpm: bpm, confidence: confidence)
    }

    private static func read1DMultiArray(_ array: MLMultiArray, count: Int) -> [Float] {
        let n = min(count, array.count)
        var out = [Float](repeating: 0, count: n)
        switch array.dataType {
        case .float32:
            let ptr = array.dataPointer.bindMemory(to: Float.self, capacity: array.count)
            for i in 0..<n { out[i] = ptr[i] }
        case .float16:
            let ptr = array.dataPointer.bindMemory(to: Float16.self, capacity: array.count)
            for i in 0..<n { out[i] = Float(ptr[i]) }
        case .double:
            let ptr = array.dataPointer.bindMemory(to: Double.self, capacity: array.count)
            for i in 0..<n { out[i] = Float(ptr[i]) }
        default:
            for i in 0..<n { out[i] = array[i].floatValue }
        }
        return out
    }

    nonisolated static func pickPeaks(_ logits: [Float]) -> [Double] {
        let half = 3
        let n = logits.count
        var peaks: [Int] = []
        for i in 0..<n {
            let v = logits[i]
            if v <= 0 { continue }
            var isMax = true
            let lo = max(0, i - half)
            let hi = min(n - 1, i + half)
            for j in lo...hi where logits[j] > v {
                isMax = false
                break
            }
            if isMax { peaks.append(i) }
        }
        var deduped: [Int] = []
        var idx = 0
        while idx < peaks.count {
            var mean = Double(peaks[idx])
            var count = 1
            while idx + 1 < peaks.count && Double(peaks[idx + 1]) - mean <= 1.0 {
                idx += 1
                count += 1
                mean += (Double(peaks[idx]) - mean) / Double(count)
            }
            deduped.append(Int(mean.rounded()))
            idx += 1
        }
        return deduped.map { frame in
            guard frame > 0, frame + 1 < n else { return Double(frame) }
            let left = Double(logits[frame - 1])
            let centre = Double(logits[frame])
            let right = Double(logits[frame + 1])
            let denom = left - 2 * centre + right
            guard abs(denom) > 1e-9 else { return Double(frame) }
            let delta = min(max(0.5 * (left - right) / denom, -0.5), 0.5)
            return Double(frame) + delta
        }
    }

    nonisolated static func tempoFromBeats(_ beats: [Double]) -> Double {
        guard beats.count >= 8 else { return 0 }
        let gaps = zip(beats, beats.dropFirst()).map { $1 - $0 }
        let rough = median(gaps)
        guard rough > 0 else { return 0 }
        let kept = gaps.filter { abs($0 - rough) <= rough * 0.2 }
        let interval = median(kept.count >= 4 ? kept : gaps)
        guard interval > 0 else { return 0 }
        let bpm = 60.0 / interval
        return (40.0...220.0).contains(bpm) ? bpm : 0
    }

    nonisolated static func gridConfidence(beats: [Double], peakLogits: [Double]) -> Double {
        guard beats.count >= 8 else { return 0 }
        let gaps = zip(beats, beats.dropFirst()).map { $1 - $0 }
        let interval = median(gaps)
        guard interval > 0 else { return 0 }
        let regular = Double(gaps.filter { abs($0 - interval) <= interval * 0.1 }.count) / Double(gaps.count)
        let strength = 1.0 / (1.0 + exp(-(median(peakLogits) - 0.5)))
        return min(max(0.35 + 0.4 * regular + 0.25 * strength, 0), 0.95)
    }

    private static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }

    // MARK: - Open-Unmix Vocal Inference

    private static func runVocalModel(model: MLModel, left: [Float], right: [Float]) throws -> [Float]? {
        let bins = AutoMixVocalSpectrogram.bins
        let frames = AutoMixVocalSpectrogram.fixedFrames
        let total = 2 * bins * frames
        let inputArray = try MLMultiArray(
            shape: [1, 2, NSNumber(value: bins), NSNumber(value: frames)],
            dataType: .float32
        )
        let inputPtr = inputArray.dataPointer.bindMemory(to: Float.self, capacity: total)
        guard let usableFrames = AutoMixVocalSpectrogram.compute(left: left, right: right, into: inputPtr) else {
            return nil
        }
        let provider = try MLDictionaryFeatureProvider(dictionary: ["mix_magnitude": inputArray])
        let prediction = try model.prediction(from: provider)
        guard let targetArr = prediction.featureValue(for: "target_magnitude")?.multiArrayValue else {
            throw AutoMixAnalysisError.invalidModelOutput
        }
        if targetArr.dataType == .float32 {
            let targetPtr = targetArr.dataPointer.bindMemory(to: Float.self, capacity: total)
            return AutoMixVocalSpectrogram.reduceBandCurve(mix: inputPtr, target: targetPtr, usableFrames: usableFrames)
        } else {
            var targetFloat = [Float](repeating: 0, count: total)
            if targetArr.dataType == .float16 {
                let src = targetArr.dataPointer.bindMemory(to: Float16.self, capacity: total)
                for i in 0..<total { targetFloat[i] = Float(src[i]) }
            } else {
                for i in 0..<total { targetFloat[i] = targetArr[i].floatValue }
            }
            return targetFloat.withUnsafeBufferPointer { tBuf in
                AutoMixVocalSpectrogram.reduceBandCurve(mix: inputPtr, target: tBuf.baseAddress!, usableFrames: usableFrames)
            }
        }
    }

    // MARK: - Level, Loudness & Energy Structure

    nonisolated static func levelFromRms(_ rms: Double) -> Float {
        if rms <= 1e-3 { return 0 }
        return Float(min(max((20.0 * log10(rms) + 60.0) / 60.0, 0), 1))
    }

    private static func computeLevelWindow(mono22k: [Float], sampleRate: Double) -> AutoMixCurveWindow? {
        let fps = 10.0
        let step = max(1, Int((sampleRate / fps).rounded()))
        let count = mono22k.count / step
        guard count > 0 else { return nil }
        var vals = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let base = i * step
            var sumSq = 0.0
            for j in 0..<step {
                let s = Double(mono22k[base + j])
                sumSq += s * s
            }
            vals[i] = levelFromRms(sqrt(sumSq / Double(step)))
        }
        return AutoMixCurveWindow(startTime: 0, frameRate: fps, values: vals)
    }

    private static func compute50HzCurves(mono22k: [Float], sampleRate: Double) -> (loudness: [Float], energy: [Float]) {
        let fps = 50.0
        let step = max(1, Int((sampleRate / fps).rounded()))
        let count = mono22k.count / step
        guard count > 0 else { return ([], []) }
        var rms = [Float](repeating: 0, count: count)
        var peak: Float = 1e-6
        for i in 0..<count {
            let base = i * step
            var sumSq: Float = 0
            for j in 0..<step {
                let s = mono22k[base + j]
                sumSq += s * s
            }
            let r = sqrt(sumSq / Float(step))
            rms[i] = r
            if r > peak { peak = r }
        }
        var loudness = [Float](repeating: -120, count: count)
        var energy = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let r = rms[i]
            loudness[i] = r > 1e-6 ? max(-120, 20 * log10f(r)) : -120
            energy[i] = min(max(r / peak, 0), 1)
        }
        return (loudness, energy)
    }

    private static func computeEnergyStructure(
        mono22k: [Float],
        duration: TimeInterval
    ) -> (curve: [AutoMixEnergySample], introEnd: TimeInterval, outroStart: TimeInterval) {
        let nPts = 240
        let segLen = max(1, mono22k.count / nPts)
        let sr = AutoMixBeatSpectrogram.sampleRate
        var curve: [AutoMixEnergySample] = []
        curve.reserveCapacity(nPts)
        var peak = 0.0
        for i in 0..<nPts {
            let start = i * segLen
            let end = min(mono22k.count, start + segLen)
            if start >= end { break }
            var sumSq = 0.0
            for j in start..<end {
                let s = Double(mono22k[j])
                sumSq += s * s
            }
            let r = sqrt(sumSq / Double(end - start))
            if r > peak { peak = r }
            curve.append(AutoMixEnergySample(time: (Double(start) + Double(end - start) * 0.5) / sr, energy: r))
        }
        let refPeak = peak > 0 ? peak : 1.0
        var introEnd: TimeInterval = 0
        for sample in curve {
            if sample.time > duration * 0.35 { break }
            if sample.energy >= refPeak * 0.55 {
                introEnd = sample.time
                break
            }
        }
        var outroStart: TimeInterval = duration
        for sample in curve.reversed() {
            if sample.time < duration * 0.75 { break }
            if sample.energy >= refPeak * 0.55 {
                outroStart = sample.time
                break
            }
        }
        return (curve, introEnd, outroStart)
    }

    private static func mergeSideTimes(head: [TimeInterval], tail: [TimeInterval]) -> [TimeInterval] {
        var combined = head
        for t in tail where !combined.contains(where: { abs($0 - t) < 0.05 }) {
            combined.append(t)
        }
        return combined.sorted()
    }

    /// Kept for compatibility with tests verifying segment BPM folding.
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
}
