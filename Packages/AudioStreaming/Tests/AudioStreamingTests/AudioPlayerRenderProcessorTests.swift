import AVFoundation
import XCTest
@testable import AudioStreaming

final class AudioPlayerRenderProcessorTests: XCTestCase {
    func testFinalPartialSliceCompletesWithoutBuffering() throws {
        let output = try renderPartialSlice(lastFrameQueued: 2)
        XCTAssertEqual(output.samples, [0.25, 0.5, 0, 0])
        XCTAssertEqual(output.states, [])
        XCTAssertEqual(output.finishedEntries, ["render-test"])
    }

    func testPartialSliceBeforeEndStillBuffers() throws {
        let output = try renderPartialSlice(lastFrameQueued: -1)
        XCTAssertEqual(output.samples, [0.25, 0.5, 0, 0])
        XCTAssertEqual(output.states, [.bufferring])
        XCTAssertEqual(output.finishedEntries, [])
    }

    private func renderPartialSlice(lastFrameQueued: Int) throws
        -> (samples: [Float], states: [AudioPlayerState], finishedEntries: [String])
    {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 8_000,
                                                 channels: 1, interleaved: true))
        let queue = DispatchQueue(label: "AudioPlayerRenderProcessorTests")
        let source = FileAudioSource(url: URL(fileURLWithPath: "/unused.caf"), underlyingQueue: queue)
        let entry = AudioEntry(source: source, entryId: AudioEntryId(id: "render-test"), outputAudioFormat: format)
        entry.framesState.queued = 2
        entry.framesState.lastFrameQueued = lastFrameQueued
        let context = AudioPlayerContext()
        context.audioPlayingEntry = entry
        context.setInternalState(to: .playing)
        let renderer = AudioRendererContext(configuration: .init(bufferSizeInSeconds: 0.01), outputAudioFormat: format)
        renderer.lock.withLock {
            [Float(0.25), 0.5].withUnsafeBytes { renderer.appendFrames(from: $0.baseAddress!, count: 2) }
        }
        let processor = AudioPlayerRenderProcessor(playerContext: context, rendererContext: renderer,
                                                   outputAudioFormat: format.basicStreamDescription)
        var states: [AudioPlayerState] = []
        var finishedEntries: [String] = []
        context.stateChanged = { _, state in states.append(state) }
        processor.audioFinishedPlaying = { entry in
            if let entry { finishedEntries.append(entry.id.id) }
        }

        let output = try XCTUnwrap(processor.inRender(inNumberFrames: 4)).pointee.mBuffers
        XCTAssertEqual(Int(output.mDataByteSize), 4 * MemoryLayout<Float>.size)
        let data = try XCTUnwrap(output.mData).assumingMemoryBound(to: Float.self)
        let samples = withExtendedLifetime(renderer) {
            Array(UnsafeBufferPointer(start: data, count: 4))
        }
        return (samples, states, finishedEntries)
    }
}
