import AVFoundation

nonisolated private final class ConverterInput: @unchecked Sendable {
    let file: AVAudioFile
    let buffer: AVAudioPCMBuffer
    let endFrame: AVAudioFramePosition
    var readError: Error?

    init(file: AVAudioFile, buffer: AVAudioPCMBuffer, endFrame: AVAudioFramePosition? = nil) {
        self.endFrame = min(endFrame ?? file.length, file.length)
        self.file = file
        self.buffer = buffer
    }

    func read(_ count: AVAudioPacketCount, _ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        let remaining = endFrame - file.framePosition
        guard remaining > 0 else {
            status.pointee = .endOfStream
            return nil
        }
        do {
            let frames = min(count, buffer.frameCapacity, AVAudioFrameCount(clamping: remaining))
            try file.read(into: buffer, frameCount: frames)
            if buffer.frameLength > 0 {
                status.pointee = .haveData
                return buffer
            }
        } catch {
            if !Self.isRecoverableTrailingEOF(
                error,
                framePosition: file.framePosition,
                endFrame: file.length,
                sampleRate: file.processingFormat.sampleRate,
                chunkCapacity: AVAudioFramePosition(buffer.frameCapacity)
            ) {
                readError = error
            }
        }
        status.pointee = .endOfStream
        return nil
    }

    static func isRecoverableTrailingEOF(
        _ error: Error,
        framePosition: AVAudioFramePosition,
        endFrame: AVAudioFramePosition,
        sampleRate: Double,
        chunkCapacity: AVAudioFramePosition
    ) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == NSOSStatusErrorDomain,
              nsError.code == Int(kAudioFileEndOfFileError),
              framePosition > 0 else { return false }
        let trailingTolerance = max(chunkCapacity, AVAudioFramePosition(max(1, sampleRate) * 2.0))
        return endFrame - framePosition <= trailingTolerance
    }
}

nonisolated final class AutoMixPCMReader {
    // Two tracks can be analyzed concurrently. Limit each mono Float32 buffer to ~76 MiB.
    static let maxAnalysisDuration: TimeInterval = 15 * 60
    private static let maxAnalysisSamples = Int(maxAnalysisDuration * AutoMixBeatSpectrogram.sampleRate)

    let duration: TimeInterval
    private let converter: AVAudioConverter
    private let input: ConverterInput
    private let output: AVAudioPCMBuffer
    private var ended = false

    init(url: URL) throws {
        guard url.isFileURL else { throw AutoMixAnalysisError.unsupportedFile }
        let file = try AVAudioFile(forReading: url)
        let source = file.processingFormat
        guard source.sampleRate > 0, file.length > 0,
              let mono = AVAudioFormat(standardFormatWithSampleRate: Double(BeatNetFeatureExtractor.sampleRate), channels: 1),
              let converter = AVAudioConverter(from: source, to: mono),
              let inputBuffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 8820),
              let output = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: 8820) else {
            throw AutoMixAnalysisError.invalidAudioBuffer
        }
        duration = Double(file.length) / source.sampleRate
        converter.downmix = true
        self.converter = converter
        input = ConverterInput(file: file, buffer: inputBuffer)
        self.output = output
    }

    func nextWindow() throws -> [Float] {
        var samples: [Float] = []
        _ = try nextWindow(into: &samples)
        return samples
    }

    func nextWindow(into samples: inout [Float]) throws -> Bool {
        let size = BeatNetFeatureExtractor.sampleRate * Int(BeatNetFeatureExtractor.windowDuration)
        samples.removeAll(keepingCapacity: true)
        if samples.capacity < size { samples.reserveCapacity(size) }
        while !ended && samples.count < size {
            try Task.checkCancellation()
            let capacity = min(Int(output.frameCapacity), size - samples.count)
            let block: AVAudioPCMBuffer
            if capacity == Int(output.frameCapacity) {
                block = output
            } else if let tail = AVAudioPCMBuffer(pcmFormat: output.format, frameCapacity: AVAudioFrameCount(capacity)) {
                block = tail
            } else { throw AutoMixAnalysisError.invalidAudioBuffer }
            var error: NSError?
            let status = converter.convert(to: block, error: &error) { [input] count, status in
                input.read(count, status)
            }
            if let error = input.readError ?? error { throw error }
            guard status != .error, let channel = block.floatChannelData?[0] else { throw AutoMixAnalysisError.invalidAudioBuffer }
            ended = status == .endOfStream
            guard ended || block.frameLength > 0 else { throw AutoMixAnalysisError.invalidAudioBuffer }
            samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(block.frameLength)))
        }
        return !samples.isEmpty
    }

    /// Reads the entire track as mono Float32 PCM at `targetSampleRate` (default 22,050 Hz for Beat This!).
    static func readFullMono(url: URL, targetSampleRate: Double = AutoMixBeatSpectrogram.sampleRate) throws -> (samples: [Float], duration: TimeInterval) {
        guard url.isFileURL else { throw AutoMixAnalysisError.unsupportedFile }
        let file = try AVAudioFile(forReading: url)
        let source = file.processingFormat
        guard source.sampleRate > 0, file.length > 0,
              let mono = AVAudioFormat(standardFormatWithSampleRate: targetSampleRate, channels: 1),
              let converter = AVAudioConverter(from: source, to: mono),
              let inputBuffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 8820),
              let output = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: 8820) else {
            throw AutoMixAnalysisError.invalidAudioBuffer
        }
        let duration = Double(file.length) / source.sampleRate
        let expectedSamples = ceil(duration * targetSampleRate)
        guard duration <= maxAnalysisDuration, expectedSamples <= Double(maxAnalysisSamples) else {
            throw AutoMixAnalysisError.trackTooLong
        }
        converter.downmix = true
        let input = ConverterInput(file: file, buffer: inputBuffer)

        var samples: [Float] = []
        samples.reserveCapacity(min(Int(expectedSamples) + 1024, maxAnalysisSamples))
        var ended = false
        while !ended {
            try Task.checkCancellation()
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { count, status in
                input.read(count, status)
            }
            if let error = input.readError ?? error { throw error }
            guard status != .error, let channel = output.floatChannelData?[0] else {
                throw AutoMixAnalysisError.invalidAudioBuffer
            }
            ended = status == .endOfStream
            let count = Int(output.frameLength)
            if count > 0 {
                guard count <= maxAnalysisSamples - samples.count else { throw AutoMixAnalysisError.trackTooLong }
                samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: count))
            } else if !ended {
                break
            }
        }
        guard !samples.isEmpty else { throw AutoMixAnalysisError.invalidAudioBuffer }
        return (samples, duration)
    }

    /// Reads a stereo time range at `targetSampleRate` (44,100 Hz for Open-Unmix vocals).
    static func readStereoWindow(
        url: URL,
        startSeconds: TimeInterval,
        durationSeconds: TimeInterval,
        targetSampleRate: Double = AutoMixVocalSpectrogram.sampleRate
    ) throws -> (left: [Float], right: [Float]) {
        guard url.isFileURL else { throw AutoMixAnalysisError.unsupportedFile }
        let file = try AVAudioFile(forReading: url)
        let source = file.processingFormat
        guard source.sampleRate > 0, file.length > 0,
              let stereo = AVAudioFormat(standardFormatWithSampleRate: targetSampleRate, channels: 2),
              let converter = AVAudioConverter(from: source, to: stereo),
              let inputBuffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 8192),
              let output = AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: 8192) else {
            throw AutoMixAnalysisError.invalidAudioBuffer
        }
        let startFrame = max(0, min(file.length, AVAudioFramePosition(floor(startSeconds * source.sampleRate))))
        let endFrame = max(startFrame, min(file.length, AVAudioFramePosition(ceil((startSeconds + durationSeconds) * source.sampleRate))))
        guard endFrame > startFrame else { return ([], []) }
        file.framePosition = startFrame
        let input = ConverterInput(file: file, buffer: inputBuffer, endFrame: endFrame)

        let expected = Int(ceil(durationSeconds * targetSampleRate)) + 1024
        var left: [Float] = []
        var right: [Float] = []
        left.reserveCapacity(expected)
        right.reserveCapacity(expected)

        var ended = false
        while !ended {
            try Task.checkCancellation()
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { count, status in
                input.read(count, status)
            }
            if let error = input.readError ?? error { throw error }
            guard status != .error, let channels = output.floatChannelData else {
                throw AutoMixAnalysisError.invalidAudioBuffer
            }
            ended = status == .endOfStream
            let count = Int(output.frameLength)
            if count > 0 {
                left.append(contentsOf: UnsafeBufferPointer(start: channels[0], count: count))
                if output.format.channelCount >= 2 {
                    right.append(contentsOf: UnsafeBufferPointer(start: channels[1], count: count))
                } else {
                    right.append(contentsOf: UnsafeBufferPointer(start: channels[0], count: count))
                }
            } else if !ended {
                break
            }
        }
        return (left, right)
    }
}
