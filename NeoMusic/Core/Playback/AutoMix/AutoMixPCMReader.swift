import AVFoundation

nonisolated private final class ConverterInput: @unchecked Sendable {
    let file: AVAudioFile
    let buffer: AVAudioPCMBuffer
    let endFrame: AVAudioFramePosition
    var readError: Error?

    init(file: AVAudioFile, buffer: AVAudioPCMBuffer) {
        endFrame = file.length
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
                endFrame: endFrame,
                sampleRate: file.processingFormat.sampleRate,
                chunkCapacity: AVAudioFramePosition(buffer.frameCapacity)
            ) {
                readError = error
            }
        }
        status.pointee = .endOfStream
        return nil
    }

    private static func isRecoverableTrailingEOF(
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
}
