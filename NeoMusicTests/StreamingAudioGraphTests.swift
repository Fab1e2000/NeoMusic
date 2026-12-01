import AVFoundation
import Synchronization
import XCTest
@testable import NeoMusic

final class StreamingAudioGraphTests: XCTestCase {
    func testDelayedSlicePreservesStereoSamplesAndSilence() {
        // Two silent frames precede three requested frames. Simulate the decoder supplying two.
        var samples: [Float] = Array(repeating: 0, count: 10)
        let frameBytes = 2 * MemoryLayout<Float>.size
        samples.withUnsafeMutableBytes { output in
            var buffers = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: 2, mDataByteSize: UInt32(output.count), mData: output.baseAddress))
            let status = StreamRenderGate.renderDelayedSlice(into: &buffers, frameCount: 3, skipping: 2,
                                                             bytesPerFrame: frameBytes) { frames, input in
                XCTAssertEqual(frames, 3)
                XCTAssertEqual(input.pointee.mBuffers.mDataByteSize, UInt32(3 * frameBytes))
                let channelPairs = input.pointee.mBuffers.mData!.assumingMemoryBound(to: Float.self)
                channelPairs[0] = 0.125
                channelPairs[1] = -0.125
                channelPairs[2] = 0.25
                channelPairs[3] = -0.25
                return noErr
            }
            XCTAssertEqual(status, noErr)
            XCTAssertEqual(buffers.mBuffers.mDataByteSize, UInt32(output.count))
        }
        XCTAssertEqual(samples, [0, 0, 0, 0, 0.125, -0.125, 0.25, -0.25, 0, 0])
    }

    func testLongFileSchedulesConsecutiveSegmentsAndOnlyLastCompletes() {
        let cap = Int64(UInt32.max)
        var starts: [Int64] = []
        var lengths: [UInt32] = []
        var ends: [Bool] = []
        LocalFilePlaybackNode.forEachSegment(from: 100, to: 2 * cap + 103) { start, count, last in
            starts.append(start)
            lengths.append(count)
            ends.append(last)
        }
        XCTAssertEqual(starts, [100, cap + 100, 2 * cap + 100])
        XCTAssertEqual(lengths, [UInt32.max, UInt32.max, 3])
        XCTAssertEqual(ends, [false, false, true])
        LocalFilePlaybackNode.forEachSegment(from: 42, to: 42) { _, _, _ in XCTFail("EOF cannot schedule a segment") }
    }

    @PlaybackAudioActor
    func testAutoMixConnectionFailureFallsBackAndDoubleFailureDetaches() async throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let attempts = Atomic<Int>(0)
        let graph = SharedAudioGraph(connectPlaybackNode: { engine, node, destination, format in
            attempts.wrappingAdd(1, ordering: .relaxed)
            guard destination === engine.mainMixerNode, attempts.load(ordering: .relaxed) == 2 else {
                throw CocoaError(.featureUnsupported)
            }
            try engine.connectNode(node, to: destination, format: format)
        })
        defer { graph.stop() }
        graph.autoMixEnabled = true
        let fallback = AVAudioPlayerNode()
        XCTAssertNil(try graph.attachPlaybackNode(fallback, format: format, volume: 1))
        XCTAssertTrue(fallback.engine === graph.engine)
        XCTAssertEqual(attempts.load(ordering: .relaxed), 2)
        graph.detach(fallback)

        let failed = AVAudioPlayerNode()
        XCTAssertThrowsError(try graph.attachPlaybackNode(failed, format: format, volume: 1))
        XCTAssertNil(failed.engine)
        XCTAssertEqual(attempts.load(ordering: .relaxed), 4)
    }

    @PlaybackAudioActor
    func testWaitingDeckGetsStartupErrorAndDoesNotReportPlaying() async throws {
        let file = try PlayerTestFixtures.silentAudio(seconds: 8)
        defer { try? FileManager.default.removeItem(at: file) }
        let graph = SharedAudioGraph(startEngine: { _ in throw CocoaError(.featureUnsupported) })
        let deck = StreamingPlaybackDeck(graph: graph)
        defer { deck.clear(); graph.stop() }
        deck.load(url: file)
        deck.play()
        do {
            try await deck.waitUntilReady()
            XCTFail("A failing engine cannot mark the deck ready")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .featureUnsupported)
        }
        XCTAssertEqual(deck.rate, 0)
        XCTAssertFalse(deck.isLoading)
        XCTAssertNotNil(deck.error)
    }

    @PlaybackAudioActor
    func testPromotedFileKeepsTheSameActiveRackAndReleasesItsSlot() async throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let graph = SharedAudioGraph()
        let sourceCallbacks = Atomic<Int>(0)
        let source = AVAudioSourceNode(format: format) { _, _, _, rawBuffers in
            sourceCallbacks.wrappingAdd(1, ordering: .relaxed)
            for buffer in UnsafeMutableAudioBufferListPointer(rawBuffers) {
                if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            }
            return noErr
        }
        graph.engine.attach(source)
        let effects = try graph.connectAutoMix(source, format: format, volume: 0.75)
        try graph.engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        defer { graph.stop() }

        let url = URL.temporaryDirectory.appendingPathComponent("\(UUID()).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let fixture = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
        fixture.frameLength = fixture.frameCapacity
        let fixtureChannels = try XCTUnwrap(fixture.floatChannelData)
        fixtureChannels[0].initialize(repeating: 0.25, count: Int(fixture.frameLength))
        fixtureChannels[1].initialize(repeating: -0.125, count: Int(fixture.frameLength))
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: fixture)
        let file = try AVAudioFile(forReading: url)
        let node = try LocalFilePlaybackNode(file: file, graph: graph, volume: 0.75, initialPosition: 0,
                                              sharedEffects: effects)
        defer { node.stopAndClean() }
        node.play()
        XCTAssertTrue(node.isPlaying)

        let rendered = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
        for _ in 0..<10 {
            XCTAssertEqual(try graph.engine.renderOffline(512, to: rendered), .success)
        }
        let channels = try XCTUnwrap(rendered.floatChannelData)
        let leftBefore = channels[0][511]
        let rightBefore = channels[1][511]
        let countBefore = sourceCallbacks.load(ordering: .relaxed)
        XCTAssertGreaterThan(leftBefore, 0.1)
        XCTAssertLessThan(rightBefore, -0.05)
        XCTAssertGreaterThan(countBefore, 0)

        XCTAssertTrue(node.takeOverAutoMixEffects(replacing: source))
        XCTAssertNil(source.engine)
        XCTAssertTrue(node.effects === effects)
        XCTAssertEqual(try graph.engine.renderOffline(512, to: rendered), .success)
        XCTAssertEqual(sourceCallbacks.load(ordering: .relaxed), countBefore)
        for index in 0..<512 {
            XCTAssertEqual(channels[0][index], leftBefore, accuracy: 0.000_01)
            XCTAssertEqual(channels[1][index], rightBefore, accuracy: 0.000_01)
        }

        node.stopAndClean()
        let next = AVAudioPlayerNode()
        graph.engine.attach(next)
        defer { graph.detach(next); graph.releaseAutoMix(next) }
        let reusedEffects = try graph.connectAutoMix(next, format: format, volume: 0)
        XCTAssertTrue(reusedEffects === effects)
    }
}
