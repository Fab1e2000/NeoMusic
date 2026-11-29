import AVFoundation
import XCTest

enum AutoMixFixture {
    // Two independent local, stereo PCM songs. Beat grid, key and duration differ.
    static func write(at url: URL, bpm: Int, root: Double) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 22_050, channels: 2))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let frames = Int((format.sampleRate * 60 / Double(bpm)).rounded())
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = buffer.frameCapacity
        let channels = try XCTUnwrap(buffer.floatChannelData)
        let chordRoots = [0, 5, 7, 0]
        for beat in 0..<192 {
            let section = beat / 48
            let chord = root * pow(2, Double(chordRoots[(beat / 8 + section) % 4]) / 12)
            let melody = chord * (beat.isMultiple(of: 2) ? 2 : 2.5)
            for sample in 0..<frames {
                let t = Double(sample) / format.sampleRate
                let phase = 2 * Double.pi * t
                let kick = 0.5 * exp(-23 * t) * sin(phase * 48 + 14 * (1 - exp(-38 * t)))
                let hat = 0.12 * exp(-74 * t) * sin(phase * 5600) * sin(phase * 3900)
                let snare = beat.isMultiple(of: 2) ? 0 : 0.25 * exp(-32 * t) * sin(phase * 1246) * cos(phase * 3223)
                let bass = 0.18 * exp(-5 * t) * sin(phase * chord)
                let lead = (section == 1 ? 0.04 : 0.12) * exp(-7 * t) * sin(phase * melody)
                let fade = min(1, Double(frames - sample) / 100)
                let value = Float((kick + hat + snare + bass + lead) * fade)
                channels[0][sample] = value
                channels[1][sample] = value
            }
            try file.write(from: buffer)
        }
    }
}
