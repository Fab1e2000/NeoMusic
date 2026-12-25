import AVFoundation
import XCTest
@testable import NeoMusic

final class AudioSpectrumAnalyzerTests: XCTestCase {
    private let sampleRate = 48_000.0
    private let windowSize = 2048

    private func sineData(frequency: Double, amplitude: Double = 0.5, sampleRate: Double = 48_000.0, count: Int = 2048) -> Data {
        var samples = [Float](repeating: 0, count: count)
        for i in 0..<count {
            samples[i] = Float(amplitude * sin(2.0 * .pi * frequency * Double(i) / sampleRate))
        }
        return samples.withUnsafeBytes { Data($0) }
    }

    private func makePCMBuffer(samples: [Float], sampleRate: Double) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            buffer.floatChannelData![0].update(from: src.baseAddress!, count: samples.count)
        }
        return buffer
    }

    private func levels(for frequency: Double, amplitude: Double = 0.4) -> [Double] {
        let pcm = sineData(frequency: frequency, amplitude: amplitude, sampleRate: sampleRate, count: windowSize)
        return AudioSpectrumAnalyzer.levels(forPCM: pcm, sampleRate: sampleRate).map(\.doubleValue)
    }

    func testSilenceAndInvalidInputsReturnFiveZeros() {
        let silence = Data(repeating: 0, count: windowSize * MemoryLayout<Float>.size)
        XCTAssertEqual(AudioSpectrumAnalyzer.levels(forPCM: silence, sampleRate: sampleRate).map(\.doubleValue), [0, 0, 0, 0, 0])

        let shortData = Data(repeating: 0, count: 16 * MemoryLayout<Float>.size)
        XCTAssertEqual(AudioSpectrumAnalyzer.levels(forPCM: shortData, sampleRate: sampleRate).map(\.doubleValue), [0, 0, 0, 0, 0])

        let tone = sineData(frequency: 440)
        XCTAssertEqual(AudioSpectrumAnalyzer.levels(forPCM: tone, sampleRate: 0).map(\.doubleValue), [0, 0, 0, 0, 0])
        XCTAssertEqual(AudioSpectrumAnalyzer.levels(forPCM: tone, sampleRate: .nan).map(\.doubleValue), [0, 0, 0, 0, 0])
    }

    func testFrequencyBandsMapToExpectedFiveBars() {
        // 60 Hz & 120 Hz both fall inside the merged bass bar (20-170 Hz).
        let subBass = levels(for: 60)
        let bass = levels(for: 120)
        let lowMid = levels(for: 300)
        let mid = levels(for: 900)
        let presence = levels(for: 2500)
        let highs = levels(for: 7000)

        let cases: [(name: String, values: [Double], expectedPeakIndex: Int)] = [
            ("60 Hz", subBass, 0),
            ("120 Hz", bass, 0),
            ("300 Hz", lowMid, 1),
            ("900 Hz", mid, 2),
            ("2500 Hz", presence, 3),
            ("7000 Hz", highs, 4),
        ]

        for entry in cases {
            XCTAssertEqual(entry.values.count, 5, entry.name)
            for value in entry.values {
                XCTAssertTrue(value.isFinite, entry.name)
                XCTAssertGreaterThanOrEqual(value, 0.0, entry.name)
                XCTAssertLessThanOrEqual(value, 1.0, entry.name)
            }
            let peakIndex = entry.values.enumerated().max(by: { $0.element < $1.element })?.offset
            XCTAssertEqual(peakIndex, entry.expectedPeakIndex, "\(entry.name) values=\(entry.values)")
            XCTAssertGreaterThan(entry.values[entry.expectedPeakIndex], 0.2, "\(entry.name) peak too low: \(entry.values)")
        }
    }

    func testStreamingSpringRampsSmoothlyAndResetsOnUnsubscribe() {
        let analyzer = AudioSpectrumAnalyzer()
        analyzer.addConsumer()

        let hopSamples = 800 // 48 kHz / 60 Hz
        let frameCount = hopSamples * 24
        var samples = [Float](repeating: 0, count: frameCount)
        for i in 0..<frameCount {
            samples[i] = Float(0.35 * sin(2.0 * .pi * 900.0 * Double(i) / sampleRate))
        }

        // First window fills the 2048 ring buffer and steps the spring once.
        let initialChunk = Array(samples[0..<windowSize])
        analyzer.consume(makePCMBuffer(samples: initialChunk, sampleRate: sampleRate))
        let firstMid = analyzer.level(at: 2)
        XCTAssertGreaterThan(firstMid, 0.0)
        XCTAssertLessThan(firstMid, 1.0)

        // Feed remaining samples as a single large burst; spring still ramps smoothly
        // across display reads rather than jumping instantaneously inside the audio callback.
        analyzer.consume(makePCMBuffer(samples: Array(samples[windowSize..<frameCount]), sampleRate: sampleRate))
        var settledMid = firstMid
        for _ in 0..<8 {
            Thread.sleep(forTimeInterval: 0.016)
            settledMid = analyzer.level(at: 2)
        }
        XCTAssertGreaterThan(settledMid, firstMid)
        XCTAssertLessThanOrEqual(settledMid, 1.0)
        for index in 0..<5 {
            let value = analyzer.level(at: index)
            XCTAssertTrue(value.isFinite)
            XCTAssertGreaterThanOrEqual(value, 0.0)
            XCTAssertLessThanOrEqual(value, 1.0)
        }

        // Unsubscribing invalidates displayed generation immediately.
        analyzer.removeConsumer()
        for index in 0..<5 {
            XCTAssertEqual(analyzer.level(at: index), 0.0)
        }
    }

    func testSampleRateChangeResetsAnalyzerCleanly() {
        let analyzer = AudioSpectrumAnalyzer()
        analyzer.addConsumer()

        let tone44 = (0..<2048).map { Float(0.35 * sin(2.0 * .pi * 900.0 * Double($0) / 44_100.0)) }
        analyzer.consume(makePCMBuffer(samples: tone44, sampleRate: 44_100.0))
        XCTAssertGreaterThan(analyzer.level(at: 2), 0.0)

        // Sending a short chunk at a new rate must clear stale levels until the new window fills.
        let short48 = [Float](repeating: 0, count: 256)
        analyzer.consume(makePCMBuffer(samples: short48, sampleRate: 48_000.0))
        for index in 0..<5 {
            XCTAssertEqual(analyzer.level(at: index), 0.0)
        }

        analyzer.removeConsumer()
    }
}
