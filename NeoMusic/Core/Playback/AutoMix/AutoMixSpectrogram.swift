// Native Accelerate/vDSP spectrograms and audio feature extraction for Beat This! and Open-Unmix.
import Accelerate
import Foundation

nonisolated enum AutoMixBeatSpectrogram {
    static let sampleRate: Double = 22_050.0
    static let fftSize: Int = 1024
    static let hop: Int = 441
    static let melCount: Int = 128
    static let frameRate: Double = sampleRate / Double(hop) // 50.0 Hz
    static let chunkFrames: Int = 1500
    static let borderFrames: Int = 6

    private struct SparseMelFilter: Sendable {
        let firstBin: Int
        let weights: [Float]
    }

    private static let filterbank: [SparseMelFilter] = buildFilterbank()
    private static let window: [Float] = makePeriodicHann(size: fftSize)

    private static func hzToMel(_ hz: Double) -> Double {
        let fSp = 200.0 / 3.0
        let minLogHz = 1000.0
        let minLogMel = minLogHz / fSp
        let logStep = log(6.4) / 27.0
        return hz >= minLogHz ? (minLogMel + log(hz / minLogHz) / logStep) : (hz / fSp)
    }

    private static func melToHz(_ mel: Double) -> Double {
        let fSp = 200.0 / 3.0
        let minLogHz = 1000.0
        let minLogMel = minLogHz / fSp
        let logStep = log(6.4) / 27.0
        return mel >= minLogMel ? (minLogHz * exp(logStep * (mel - minLogMel))) : (fSp * mel)
    }

    private static func buildFilterbank() -> [SparseMelFilter] {
        let bins = fftSize / 2 + 1
        let melMin = hzToMel(30.0)
        let melMax = hzToMel(11_000.0)
        var edges = [Double](repeating: 0, count: melCount + 2)
        for i in 0..<(melCount + 2) {
            edges[i] = melToHz(melMin + (melMax - melMin) * Double(i) / Double(melCount + 1))
        }
        var filters: [SparseMelFilter] = []
        filters.reserveCapacity(melCount)
        for m in 0..<melCount {
            let left = edges[m]
            let centre = edges[m + 1]
            let right = edges[m + 2]
            let first = max(0, Int(floor(left * Double(fftSize) / sampleRate)))
            let last = min(bins - 1, Int(ceil(right * Double(fftSize) / sampleRate)))
            if last < first {
                filters.append(SparseMelFilter(firstBin: 0, weights: []))
                continue
            }
            var weights: [Float] = []
            weights.reserveCapacity(last - first + 1)
            for bin in first...last {
                let hz = Double(bin) * sampleRate / Double(fftSize)
                let rising = centre > left ? (hz - left) / (centre - left) : 0.0
                let falling = right > centre ? (right - hz) / (right - centre) : 0.0
                weights.append(Float(max(0.0, min(rising, falling))))
            }
            filters.append(SparseMelFilter(firstBin: first, weights: weights))
        }
        return filters
    }

    static func makePeriodicHann(size: Int) -> [Float] {
        var win = [Float](repeating: 0, count: size)
        let scale = 2.0 * Double.pi / Double(size)
        for i in 0..<size {
            win[i] = Float(0.5 - 0.5 * cos(scale * Double(i)))
        }
        return win
    }

    static func reflectPad(_ input: [Float], pad: Int) -> [Float] {
        let n = input.count
        var out = [Float](repeating: 0, count: n + 2 * pad)
        for i in 0..<pad {
            out[i] = input[pad - i]
        }
        out.replaceSubrange(pad..<(pad + n), with: input)
        for i in 0..<pad {
            out[pad + n + i] = input[n - 2 - i]
        }
        return out
    }

    /// Computes flattened `[frames, 128]` log-mel spectrogram matching Beat This! (`log1p(1000 * mag)`).
    static func compute(mono22k: [Float]) -> (values: [Float], frames: Int)? {
        let pad = fftSize / 2
        guard mono22k.count > pad + 1 else { return nil }
        let padded = reflectPad(mono22k, pad: pad)
        let frameCount = 1 + (padded.count - fftSize) / hop
        guard frameCount > 0 else { return nil }

        let log2n = vDSP_Length(10) // 2^10 = 1024
        guard let fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return nil }
        defer { vDSP_destroy_fftsetup(fftSetup) }

        let halfN = fftSize / 2
        let bins = halfN + 1
        var windowed = [Float](repeating: 0, count: fftSize)
        var real = [Float](repeating: 0, count: halfN)
        var imag = [Float](repeating: 0, count: halfN)
        var mag = [Float](repeating: 0, count: bins)
        var output = [Float](repeating: 0, count: frameCount * melCount)

        let filters = filterbank
        let win = window

        for f in 0..<frameCount {
            let offset = f * hop
            padded.withUnsafeBufferPointer { pBuf in
                win.withUnsafeBufferPointer { wBuf in
                    vDSP_vmul(pBuf.baseAddress! + offset, 1, wBuf.baseAddress!, 1, &windowed, 1, vDSP_Length(fftSize))
                }
            }
            real.withUnsafeMutableBufferPointer { rBuf in
                imag.withUnsafeMutableBufferPointer { iBuf in
                    var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                    windowed.withUnsafeBytes { raw in
                        let complexPtr = raw.bindMemory(to: DSPComplex.self)
                        vDSP_ctoz(complexPtr.baseAddress!, 2, &split, 1, vDSP_Length(halfN))
                    }
                    vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                    // vDSP_fft_zrip outputs 2 * DFT; DC is in real[0], Nyquist is in imag[0]
                    mag[0] = abs(rBuf[0]) * 0.5
                    mag[halfN] = abs(iBuf[0]) * 0.5
                    for k in 1..<halfN {
                        let rk = rBuf[k]
                        let ik = iBuf[k]
                        mag[k] = hypot(rk, ik) * 0.5
                    }
                }
            }
            let rowBase = f * melCount
            for m in 0..<melCount {
                let filt = filters[m]
                var acc: Float = 0
                let first = filt.firstBin
                for (j, w) in filt.weights.enumerated() {
                    acc += mag[first + j] * w
                }
                output[rowBase + m] = log1pf(1000.0 * max(acc, 1e-10))
            }
        }
        return (output, frameCount)
    }
}

nonisolated enum AutoMixVocalSpectrogram {
    static let sampleRate: Double = 44_100.0
    static let fftSize: Int = 4096
    static let hop: Int = 1024
    static let bins: Int = fftSize / 2 + 1 // 2049
    static let fixedFrames: Int = 960
    static let frameRate: Double = sampleRate / Double(hop)
    static let lowHz: Double = 200.0
    static let highHz: Double = 4000.0

    private static let window: [Float] = AutoMixBeatSpectrogram.makePeriodicHann(size: fftSize)

    /// Computes `[1, 2, 2049, 960]` magnitude STFT flattened in bin-major order, returning usable frame count.
    static func compute(left: [Float], right: [Float], into destination: UnsafeMutablePointer<Float>) -> Int? {
        let pad = fftSize / 2
        let count = min(left.count, right.count)
        guard count > pad + 1 else { return nil }
        let maxSamples = (fixedFrames - 1) * hop
        let clampedCount = min(count, maxSamples)
        let leftSlice = clampedCount == left.count ? left : Array(left.prefix(clampedCount))
        let rightSlice = clampedCount == right.count ? right : Array(right.prefix(clampedCount))

        let log2n = vDSP_Length(12) // 2^12 = 4096
        guard let fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return nil }
        defer { vDSP_destroy_fftsetup(fftSetup) }

        let totalCount = 2 * bins * fixedFrames
        destination.initialize(repeating: 0, count: totalCount)

        let halfN = fftSize / 2
        var windowed = [Float](repeating: 0, count: fftSize)
        var real = [Float](repeating: 0, count: halfN)
        var imag = [Float](repeating: 0, count: halfN)
        let win = window
        var usableFrames = 0

        for (ch, channelSamples) in [leftSlice, rightSlice].enumerated() {
            let padded = AutoMixBeatSpectrogram.reflectPad(channelSamples, pad: pad)
            let frameCount = min(fixedFrames, 1 + (padded.count - fftSize) / hop)
            usableFrames = frameCount
            let chOffset = ch * bins * fixedFrames

            for f in 0..<frameCount {
                let offset = f * hop
                padded.withUnsafeBufferPointer { pBuf in
                    win.withUnsafeBufferPointer { wBuf in
                        vDSP_vmul(pBuf.baseAddress! + offset, 1, wBuf.baseAddress!, 1, &windowed, 1, vDSP_Length(fftSize))
                    }
                }
                real.withUnsafeMutableBufferPointer { rBuf in
                    imag.withUnsafeMutableBufferPointer { iBuf in
                        var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                        windowed.withUnsafeBytes { raw in
                            let complexPtr = raw.bindMemory(to: DSPComplex.self)
                            vDSP_ctoz(complexPtr.baseAddress!, 2, &split, 1, vDSP_Length(halfN))
                        }
                        vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                        destination[chOffset + f] = abs(rBuf[0]) * 0.5
                        destination[chOffset + halfN * fixedFrames + f] = abs(iBuf[0]) * 0.5
                        for k in 1..<halfN {
                            destination[chOffset + k * fixedFrames + f] = hypot(rBuf[k], iBuf[k]) * 0.5
                        }
                    }
                }
            }
        }
        return usableFrames > 0 ? usableFrames : nil
    }

    static func reduceBandCurve(
        mix: UnsafePointer<Float>,
        target: UnsafePointer<Float>,
        usableFrames: Int
    ) -> [Float] {
        let lowBin = max(0, Int(floor(lowHz * Double(fftSize) / sampleRate)))
        let highBin = min(bins - 1, Int(ceil(highHz * Double(fftSize) / sampleRate)))
        guard highBin > lowBin, usableFrames > 0 else { return [] }

        var curve = [Float](repeating: 0, count: usableFrames)
        for f in 0..<usableFrames {
            var sum = 0.0
            var count = 0
            for ch in 0..<2 {
                let chBase = ch * bins * fixedFrames
                for b in lowBin...highBin {
                    let idx = chBase + b * fixedFrames + f
                    let m = mix[idx]
                    if m <= 1e-6 { continue }
                    let ratio = min(max(target[idx] / m, 0), 1)
                    sum += Double(ratio)
                    count += 1
                }
            }
            curve[f] = count > 0 ? Float(sum / Double(count)) : 0
        }
        return curve
    }
}

nonisolated enum AutoMixChromaExtractor {
    static func estimateKey(mono22k: [Float]) -> AutoMixMusicalKey? {
        let fftSize = 4096
        let hop = 2048
        let sr = 22_050.0
        guard mono22k.count >= fftSize else { return nil }

        // Sample up to 90s from the middle of the track
        let maxLen = Int(90.0 * sr)
        let startIdx = max(0, (mono22k.count - maxLen) / 2)
        let endIdx = min(mono22k.count, startIdx + maxLen)
        let segLen = endIdx - startIdx
        guard segLen >= fftSize else { return nil }

        let nFrames = 1 + (segLen - fftSize) / hop
        let log2n = vDSP_Length(12)
        guard let fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return nil }
        defer { vDSP_destroy_fftsetup(fftSetup) }

        let halfN = fftSize / 2
        let win = AutoMixBeatSpectrogram.makePeriodicHann(size: fftSize)
        var windowed = [Float](repeating: 0, count: fftSize)
        var real = [Float](repeating: 0, count: halfN)
        var imag = [Float](repeating: 0, count: halfN)
        var specAccum = [Double](repeating: 0, count: halfN + 1)

        for f in 0..<nFrames {
            let offset = startIdx + f * hop
            mono22k.withUnsafeBufferPointer { pBuf in
                win.withUnsafeBufferPointer { wBuf in
                    vDSP_vmul(pBuf.baseAddress! + offset, 1, wBuf.baseAddress!, 1, &windowed, 1, vDSP_Length(fftSize))
                }
            }
            real.withUnsafeMutableBufferPointer { rBuf in
                imag.withUnsafeMutableBufferPointer { iBuf in
                    var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                    windowed.withUnsafeBytes { raw in
                        let complexPtr = raw.bindMemory(to: DSPComplex.self)
                        vDSP_ctoz(complexPtr.baseAddress!, 2, &split, 1, vDSP_Length(halfN))
                    }
                    vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                    for k in 1..<halfN {
                        specAccum[k] += Double(hypot(rBuf[k], iBuf[k]) * 0.5)
                    }
                }
            }
        }

        var chroma = [Double](repeating: 0, count: 12)
        for k in 1..<halfN {
            let hz = Double(k) * sr / Double(fftSize)
            if hz < 65.0 || hz > 2000.0 { continue }
            let midi = Int(round(69.0 + 12.0 * log2(hz / 440.0)))
            let pc = ((midi % 12) + 12) % 12
            chroma[pc] += specAccum[k] / Double(nFrames)
        }
        return AutoMixMusicalKey.estimate(from: chroma)
    }
}
