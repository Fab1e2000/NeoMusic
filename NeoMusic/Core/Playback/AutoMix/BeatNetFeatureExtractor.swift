// Adapted from MeloX (GPL-3.0). See AutoMixNotices.txt.
import Accelerate
import Foundation

nonisolated struct BeatNetFeatures: Sendable {
    let values: [Float]
    let normalizedEnergy: [Float]
    let loudnessDecibels: [Float]
    let lowFrequencyRatios: [Float]
    let midFrequencyRatios: [Float]
    let highFrequencyRatios: [Float]
    let spectralNovelty: [Float]
    let chromaTotals: [Double]
    var validFrameCount: Int = BeatNetFeatureExtractor.frameCount
}

nonisolated enum BeatNetFeatureExtractorError: Error { case unableToCreateFFT }

nonisolated final class BeatNetFeatureExtractor {
    static let sampleRate = 22_050
    static let frameCount = 1_600
    static let featureCount = 272
    static let windowDuration: TimeInterval = 32

    private static let frameSize = 1_411
    private static let hopSize = 441
    private static let fftSize = 2_048
    private static let fftLog2Size = vDSP_Length(11)
    private static let fftBinCount = fftSize / 2
    private static let bandCount = featureCount / 2

    private struct FlatFilterBank {
        let bandStarts: [Int]
        let bandCounts: [Int]
        let weightOffsets: [Int]
        let flatWeights: [Float]
        let lowRange: Range<Int>
        let midRange: Range<Int>
        let highRange: Range<Int>
    }

    private struct ChromaBinWeight {
        let bin: Int
        let pitchClass: Int
        let weight: Float
    }

    private let fftSetup: FFTSetup
    private let window: [Float]
    private let filterBank: FlatFilterBank
    private let chromaBins: [ChromaBinWeight]

    init() throws {
        guard let fftSetup = vDSP_create_fftsetup(Self.fftLog2Size, FFTRadix(kFFTRadix2)) else {
            throw BeatNetFeatureExtractorError.unableToCreateFFT
        }
        self.fftSetup = fftSetup
        window = vDSP.window(
            ofType: Float.self, usingSequence: .hanningDenormalized, count: Self.frameSize, isHalfWindow: false)
        filterBank = Self.makeFilters()
        chromaBins = Self.makeChromaBins()
    }

    deinit { vDSP_destroy_fftsetup(fftSetup) }

    static func autocorrelationScores(values: [Float], lagRange: ClosedRange<Int>) -> [Float] {
        let n = values.count
        var prefixSquares = [Float](repeating: 0, count: n + 1)
        if n > 0 {
            var squared = [Float](repeating: 0, count: n)
            vDSP.square(values, result: &squared)
            var sum: Float = 0
            for i in 0..<n {
                sum += squared[i]
                prefixSquares[i + 1] = sum
            }
        }
        let totalEnergy = prefixSquares[n]
        var scores: [Float] = []
        scores.reserveCapacity(lagRange.count)
        values.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else {
                for _ in lagRange { scores.append(0) }
                return
            }
            for lag in lagRange {
                guard n > lag else {
                    scores.append(0)
                    continue
                }
                let length = vDSP_Length(n - lag)
                var numerator: Float = 0
                vDSP_dotpr(base + lag, 1, base, 1, &numerator, length)
                let leftEnergy = totalEnergy - prefixSquares[lag]
                let rightEnergy = prefixSquares[n - lag]
                scores.append(numerator / max(sqrt(leftEnergy * rightEnergy), .leastNonzeroMagnitude))
            }
        }
        return scores
    }

    func extract(from inputSamples: [Float], checkCancellation: () throws -> Void = Task.checkCancellation) throws -> BeatNetFeatures {
        var featureValues = [Float](repeating: 0, count: Self.frameCount * Self.featureCount)
        return try featureValues.withUnsafeMutableBufferPointer { featureBuf in
            try extractCore(
                from: inputSamples, featureDestination: featureBuf.baseAddress!,
                checkCancellation: checkCancellation)
        }
    }

    func extract(
        from inputSamples: [Float], intoFeatureBuffer destination: UnsafeMutablePointer<Float>,
        checkCancellation: () throws -> Void = Task.checkCancellation
    ) throws -> BeatNetFeatures {
        destination.initialize(repeating: 0, count: Self.frameCount * Self.featureCount)
        return try extractCore(
            from: inputSamples, featureDestination: destination,
            includeValuesCopy: false, checkCancellation: checkCancellation)
    }

    private func extractCore(
        from inputSamples: [Float], featureDestination: UnsafeMutablePointer<Float>,
        includeValuesCopy: Bool = true, checkCancellation: () throws -> Void
    ) throws -> BeatNetFeatures {
        let requiredSamples = Self.sampleRate * Int(Self.windowDuration)
        let sampleCount = min(inputSamples.count, requiredSamples)

        var rawEnergy = [Float](repeating: 0, count: Self.frameCount)
        var lowFrequencyRatios = [Float](repeating: 0, count: Self.frameCount)
        var midFrequencyRatios = [Float](repeating: 0, count: Self.frameCount)
        var highFrequencyRatios = [Float](repeating: 0, count: Self.frameCount)
        var rawSpectralFlux = [Float](repeating: 0, count: Self.frameCount)
        var previousBands = [Float](repeating: 0, count: Self.bandCount)
        var filteredBands = [Float](repeating: 0, count: Self.bandCount)
        var logBands = [Float](repeating: 0, count: Self.bandCount)
        var positiveDeltas = [Float](repeating: 0, count: Self.bandCount)
        var fftInput = [Float](repeating: 0, count: Self.fftSize)
        var real = [Float](repeating: 0, count: Self.fftBinCount)
        var imaginary = [Float](repeating: 0, count: Self.fftBinCount)
        var magnitudes = [Float](repeating: 0, count: Self.fftBinCount)
        var chromaTotals = [Double](repeating: 0, count: 12)
        var validFrameCount = 0
        let chromaBins = self.chromaBins

        let bandCount = Self.bandCount
        let bandCountLength = vDSP_Length(bandCount)
        var bandCountInt32 = Int32(bandCount)
        var one: Float = 1
        var zero: Float = 0
        let invFrameSize = 1.0 / Float(Self.frameSize)
        let lowStart = filterBank.lowRange.lowerBound
        let lowLen = vDSP_Length(filterBank.lowRange.count)
        let midStart = filterBank.midRange.lowerBound
        let midLen = vDSP_Length(filterBank.midRange.count)
        let highStart = filterBank.highRange.lowerBound
        let highLen = vDSP_Length(filterBank.highRange.count)
        let bandStarts = filterBank.bandStarts
        let bandCounts = filterBank.bandCounts
        let weightOffsets = filterBank.weightOffsets

        try inputSamples.withUnsafeBufferPointer { inputBuf in
            try window.withUnsafeBufferPointer { windowBuf in
                try filterBank.flatWeights.withUnsafeBufferPointer { flatWeightsBuf in
                    try fftInput.withUnsafeMutableBufferPointer { fftBuf in
                        try real.withUnsafeMutableBufferPointer { realBuf in
                            try imaginary.withUnsafeMutableBufferPointer { imagBuf in
                                try magnitudes.withUnsafeMutableBufferPointer { magBuf in
                                    guard let inputBase = inputBuf.baseAddress,
                                          let windowBase = windowBuf.baseAddress,
                                          let weightsBase = flatWeightsBuf.baseAddress,
                                          let fftBase = fftBuf.baseAddress,
                                          let realBase = realBuf.baseAddress,
                                          let imagBase = imagBuf.baseAddress,
                                          let magBase = magBuf.baseAddress
                                    else { return }

                                    var split = DSPSplitComplex(realp: realBase, imagp: imagBase)

                                    for frameIndex in 0..<Self.frameCount {
                                        if frameIndex.isMultiple(of: 16) { try checkCancellation() }
                                        let startSample = frameIndex * Self.hopSize - Self.frameSize / 2
                                        guard sampleCount > 0, startSample < sampleCount else { break }
                                        validFrameCount = frameIndex + 1
                                        let winLower = max(0, -startSample)
                                        let winUpper = min(Self.frameSize, sampleCount - startSample)
                                        let copyLen = winUpper - winLower
                                        if winLower > 0 {
                                            fftBase.update(repeating: 0, count: winLower)
                                        }
                                        if winUpper < Self.frameSize {
                                            (fftBase + winUpper).update(repeating: 0, count: Self.frameSize - winUpper)
                                        }
                                        let srcPtr = inputBase + (startSample + winLower)
                                        vDSP_vmul(srcPtr, 1, windowBase + winLower, 1, fftBase + winLower, 1, vDSP_Length(copyLen))

                                        var energy: Float = 0
                                        vDSP_svesq(srcPtr, 1, &energy, vDSP_Length(copyLen))
                                        guard energy.isFinite else { throw AutoMixAnalysisError.invalidAudioBuffer }
                                        rawEnergy[frameIndex] = sqrt(energy * invFrameSize)

                                        fftBase.withMemoryRebound(to: DSPComplex.self, capacity: Self.fftBinCount) { complexInput in
                                            vDSP_ctoz(complexInput, 2, &split, 1, vDSP_Length(Self.fftBinCount))
                                        }
                                        vDSP_fft_zrip(fftSetup, &split, 1, Self.fftLog2Size, FFTDirection(FFT_FORWARD))
                                        vDSP_zvabs(&split, 1, magBase, 1, vDSP_Length(Self.fftBinCount))
                                        // Factor of 0.5 is pre-folded into filterBank.flatWeights; bin 0 is unused by filters.
                                        if rawEnergy[frameIndex] > 1e-4 {
                                            for entry in chromaBins {
                                                let mag = magBase[entry.bin]
                                                chromaTotals[entry.pitchClass] += Double(mag * mag * entry.weight)
                                            }
                                        }

                                        for bandIndex in 0..<bandCount {
                                            var filteredMagnitude: Float = 0
                                            let count = bandCounts[bandIndex]
                                            if count > 0 {
                                                vDSP_dotpr(
                                                    magBase + bandStarts[bandIndex], 1,
                                                    weightsBase + weightOffsets[bandIndex], 1,
                                                    &filteredMagnitude, vDSP_Length(count))
                                            }
                                            filteredBands[bandIndex] = filteredMagnitude
                                        }

                                        vDSP_vsadd(filteredBands, 1, &one, &filteredBands, 1, bandCountLength)
                                        vvlog10f(&logBands, filteredBands, &bandCountInt32)

                                        var logSum: Float = 0
                                        vDSP_sve(logBands, 1, &logSum, bandCountLength)
                                        guard logSum.isFinite else { throw AutoMixAnalysisError.invalidAudioBuffer }

                                        // positiveDeltas = max(logBands - previousBands, 0)
                                        // Note: vDSP_vsub computes C = B - A
                                        vDSP_vsub(previousBands, 1, logBands, 1, &positiveDeltas, 1, bandCountLength)
                                        vDSP_vthres(positiveDeltas, 1, &zero, &positiveDeltas, 1, bandCountLength)

                                        let featureOffset = frameIndex * Self.featureCount
                                        logBands.withUnsafeBufferPointer { logBuf in
                                            guard let logPtr = logBuf.baseAddress else { return }
                                            (featureDestination + featureOffset).update(from: logPtr, count: bandCount)
                                            var lowAverage: Float = 0
                                            var midAverage: Float = 0
                                            var highAverage: Float = 0
                                            if lowLen > 0 { vDSP_meanv(logPtr + lowStart, 1, &lowAverage, lowLen) }
                                            if midLen > 0 { vDSP_meanv(logPtr + midStart, 1, &midAverage, midLen) }
                                            if highLen > 0 { vDSP_meanv(logPtr + highStart, 1, &highAverage, highLen) }
                                            let spectralTotal = max(lowAverage + midAverage + highAverage, .leastNonzeroMagnitude)
                                            lowFrequencyRatios[frameIndex] = lowAverage / spectralTotal
                                            midFrequencyRatios[frameIndex] = midAverage / spectralTotal
                                            highFrequencyRatios[frameIndex] = highAverage / spectralTotal
                                        }
                                        positiveDeltas.withUnsafeBufferPointer { deltaBuf in
                                            guard let deltaPtr = deltaBuf.baseAddress else { return }
                                            (featureDestination + featureOffset + bandCount).update(from: deltaPtr, count: bandCount)
                                        }

                                        swap(&previousBands, &logBands)

                                        if frameIndex > 0 {
                                            var spectralFlux: Float = 0
                                            vDSP_sve(positiveDeltas, 1, &spectralFlux, bandCountLength)
                                            rawSpectralFlux[frameIndex] = spectralFlux
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        let normalizedEnergy = Self.normalizeEnergy(rawEnergy, validCount: validFrameCount)
        let loudnessDecibels = Self.vectorDecibels(rawEnergy)
        let valuesCopy = includeValuesCopy
            ? Array(UnsafeBufferPointer(start: featureDestination, count: Self.frameCount * Self.featureCount))
            : []
        return BeatNetFeatures(
            values: valuesCopy, normalizedEnergy: normalizedEnergy, loudnessDecibels: loudnessDecibels,
            lowFrequencyRatios: lowFrequencyRatios, midFrequencyRatios: midFrequencyRatios,
            highFrequencyRatios: highFrequencyRatios,
            spectralNovelty: Self.makeSpectralNovelty(
                spectralFlux: rawSpectralFlux, normalizedEnergy: normalizedEnergy, validCount: validFrameCount),
            chromaTotals: chromaTotals,
            validFrameCount: validFrameCount)
    }

    private static func makeChromaBins() -> [ChromaBinWeight] {
        let binSpacing = Double(sampleRate) / Double(fftSize)
        var result: [ChromaBinWeight] = []
        for bin in 1..<fftBinCount {
            let frequency = Double(bin) * binSpacing
            guard frequency >= 65.4, frequency <= 2_093.0 else { continue }
            let midi = 69.0 + 12.0 * log2(frequency / 440.0)
            let nearest = midi.rounded()
            let delta = midi - nearest
            let weight = Float(exp(-0.5 * (delta / 0.35) * (delta / 0.35)))
            guard weight > 0.1 else { continue }
            let pitchClass = ((Int(nearest) % 12) + 12) % 12
            result.append(ChromaBinWeight(bin: bin, pitchClass: pitchClass, weight: weight))
        }
        return result
    }

    private static func makeFilters() -> FlatFilterBank {
        let originalBinCount = 705
        let originalFFTSize = originalBinCount * 2
        let originalBinSpacing = Double(sampleRate) / Double(originalFFTSize)
        let left = Int(floor(log2(30.0 / 440.0) * 24))
        let right = Int(ceil(log2(17_000.0 / 440.0) * 24))
        let centerFrequencies = (left..<right).map { exponent in 440 * pow(2, Double(exponent) / 24) }.filter {
            $0 >= 30 && $0 <= 17_000
        }
        var originalBins: [Int] = []
        for frequency in centerFrequencies {
            let bin = min(max(Int((frequency / originalBinSpacing).rounded()), 1), originalBinCount - 1)
            if originalBins.last != bin { originalBins.append(bin) }
        }

        let fftBinSpacing = Double(sampleRate) / Double(fftSize)
        var bandStarts: [Int] = []
        var bandCounts: [Int] = []
        var weightOffsets: [Int] = []
        var flatWeights: [Float] = []
        var filterCenterFrequencies: [Double] = []
        bandStarts.reserveCapacity(bandCount)
        bandCounts.reserveCapacity(bandCount)
        weightOffsets.reserveCapacity(bandCount)
        filterCenterFrequencies.reserveCapacity(bandCount)

        for index in 0..<(originalBins.count - 2) {
            let originalStart = originalBins[index]
            let originalCenter = originalBins[index + 1]
            let originalStop = originalBins[index + 2]
            let start = Int((Double(originalStart) * originalBinSpacing / fftBinSpacing).rounded())
            let center = Int((Double(originalCenter) * originalBinSpacing / fftBinSpacing).rounded())
            let stop = Int((Double(originalStop) * originalBinSpacing / fftBinSpacing).rounded())
            var weights: [(bin: Int, weight: Float)] = []
            for bin in start..<stop where bin > 0 && bin < fftBinCount {
                let value: Float
                if bin < center {
                    value = Float(bin - start) / Float(max(center - start, 1))
                } else {
                    value = Float(stop - bin) / Float(max(stop - center, 1))
                }
                if value > 0 { weights.append((bin, value)) }
            }
            let weightSum = weights.reduce(Float.zero) { $0 + $1.weight }
            let scale = 0.5 / max(weightSum, .leastNonzeroMagnitude)
            weightOffsets.append(flatWeights.count)
            if let first = weights.first, let last = weights.last {
                bandStarts.append(first.bin)
                let span = last.bin - first.bin + 1
                bandCounts.append(span)
                let baseOffset = flatWeights.count
                flatWeights.append(contentsOf: repeatElement(Float.zero, count: span))
                for entry in weights {
                    flatWeights[baseOffset + (entry.bin - first.bin)] = entry.weight * scale
                }
            } else {
                bandStarts.append(0)
                bandCounts.append(0)
            }
            filterCenterFrequencies.append(Double(originalCenter) * originalBinSpacing)
        }
        precondition(bandStarts.count == bandCount)
        precondition(filterCenterFrequencies.count == bandCount)

        let lowEnd = filterCenterFrequencies.firstIndex(where: { $0 >= 250 }) ?? bandCount
        let midEnd = filterCenterFrequencies.firstIndex(where: { $0 >= 4_000 }) ?? bandCount
        return FlatFilterBank(
            bandStarts: bandStarts, bandCounts: bandCounts, weightOffsets: weightOffsets,
            flatWeights: flatWeights, lowRange: 0..<lowEnd, midRange: lowEnd..<midEnd,
            highRange: midEnd..<bandCount)
    }

    private static func makeSpectralNovelty(spectralFlux: [Float], normalizedEnergy: [Float], validCount: Int) -> [Float] {
        let activeCount = min(max(validCount, 0), spectralFlux.count)
        guard activeCount > 0 else { return [Float](repeating: 0, count: spectralFlux.count) }
        let normalizedFlux = normalizeEnergy(spectralFlux, validCount: activeCount)
        let activeEnergy = Array(normalizedEnergy.prefix(activeCount))
        let smoothedEnergy = movingAverage(activeEnergy, radius: 10)
        let comparisonOffset = 25
        var combined = [Float](repeating: 0, count: spectralFlux.count)
        for index in 0..<activeCount {
            let previousIndex = max(index - comparisonOffset, 0)
            let energyChange = abs(smoothedEnergy[index] - smoothedEnergy[previousIndex])
            combined[index] = normalizedFlux[index] * 0.72 + energyChange * 0.28
        }
        return normalizeEnergy(combined, validCount: activeCount)
    }

    private static func movingAverage(_ values: [Float], radius: Int) -> [Float] {
        guard !values.isEmpty else { return [] }
        var prefix = [Float](repeating: 0, count: values.count + 1)
        for index in values.indices { prefix[index + 1] = prefix[index] + values[index] }
        return values.indices.map { index in
            let lowerBound = max(index - radius, 0)
            let upperBound = min(index + radius + 1, values.count)
            return (prefix[upperBound] - prefix[lowerBound]) / Float(max(upperBound - lowerBound, 1))
        }
    }

    private static func vectorDecibels(_ rmsValues: [Float]) -> [Float] {
        guard !rmsValues.isEmpty else { return [] }
        let count = rmsValues.count
        var clamped = [Float](repeating: 0, count: count)
        var minRMS: Float = 0.000_001
        var maxRMS = Float.greatestFiniteMagnitude
        vDSP_vclip(rmsValues, 1, &minRMS, &maxRMS, &clamped, 1, vDSP_Length(count))
        var result = [Float](repeating: 0, count: count)
        var count32 = Int32(count)
        vvlog10f(&result, clamped, &count32)
        var twenty: Float = 20
        vDSP_vsmul(result, 1, &twenty, &result, 1, vDSP_Length(count))
        var minDB: Float = -120
        var maxDB = Float.greatestFiniteMagnitude
        vDSP_vclip(result, 1, &minDB, &maxDB, &result, 1, vDSP_Length(count))
        return result
    }

    private static func normalizeEnergy(_ values: [Float], validCount: Int? = nil) -> [Float] {
        let activeCount = min(max(validCount ?? values.count, 0), values.count)
        guard activeCount > 0 else { return [Float](repeating: 0, count: values.count) }
        let sorted = values.prefix(activeCount).sorted()
        guard let maximum = sorted.last, maximum > 0 else { return values }
        let highIndex = min(Int(Double(sorted.count - 1) * 0.9), sorted.count - 1)
        let reference = max(sorted[highIndex], maximum * 0.25, .leastNonzeroMagnitude)
        var result = [Float](repeating: 0, count: values.count)
        var invRef = 1.0 / reference
        vDSP_vsmul(values, 1, &invRef, &result, 1, vDSP_Length(activeCount))
        var lo: Float = 0
        var hi: Float = 1
        vDSP_vclip(result, 1, &lo, &hi, &result, 1, vDSP_Length(activeCount))
        return result
    }
}
