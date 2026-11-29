@preconcurrency import AVFoundation
import XCTest
@testable import NeoMusic

final class AutoMixLibraryAuditionTests: XCTestCase {
    /// The opt-in device run reads existing library files. The test bundle contains no personal music.
    @PlaybackAudioActor func testQueueTransitionsWithLocalFiles() async throws {
        guard let json = ProcessInfo.processInfo.environment["NEOMUSIC_AUDITION_TRACKS"] else {
            throw XCTSkip("Requires local tracks in the host app music directory")
        }
        let ids = try JSONDecoder().decode([String].self, from: Data(json.utf8))
        XCTAssertGreaterThanOrEqual(ids.count, 2)
        let urls = ids.map { AppStoragePaths.music.appendingPathComponent($0) }
        var songs: [AnalyzedSong] = []
        for (id, url) in zip(ids, urls) {
            let result = try await AutoMixAnalysisCache.shared.song(id: id, url: url)
            print("BeatNet track \(songs.count + 1) bpm=\(result.track.bpm) confidence=\(result.track.confidence)")
            songs.append(result)
        }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default)
        _ = try await session.activate()
        let selection = ProcessInfo.processInfo.environment["NEOMUSIC_AUDITION_THRESHOLD"]
        for threshold in AutoMixThreshold.allCases where selection == nil || selection == threshold.rawValue {
            for index in songs.indices.dropLast() {
                let plan = try AutoMixTransitionPlanner.plan(from: songs[index], to: songs[index + 1], threshold: threshold)
                print("BeatNet pair \(index + 1) \(threshold) \(plan.kind) out=\(plan.outgoingStartTime) in=\(plan.incomingStartTime) overlap=\(plan.duration) rates=\(plan.outgoingEndPlaybackRate),\(plan.incomingStartPlaybackRate)")
                let engine = PlaybackAudioBackend()
                engine.bootstrap(onSnapshot: { _ in }, onAdvanced: { _, _, _ in }, onFinished: { _, _ in })
                defer { engine.shutdown() }
                engine.graph.engine.mainMixerNode.outputVolume = 0
                engine.setAutoMixEnabled(true, sequence: 1)
                engine.setAutoMixThreshold(threshold)
                engine.load(url: urls[index], nextURL: urls[index + 1], songID: ids[index], nextSongID: ids[index + 1],
                            position: max(0, plan.outgoingStartTime - 3), generation: 1, sequence: 2)
                let next = engine.debugState(prepared: true).deckID
                try await engine.player.waitUntilReady()
                let readyBy = ContinuousClock.now + .seconds(3)
                while !engine.debugState(prepared: true).isReady && ContinuousClock.now < readyBy {
                    try await Task.sleep(for: .milliseconds(20))
                }
                XCTAssertTrue(engine.debugState(prepared: true).isReady)
                let limiter = try XCTUnwrap(engine.graph.engine.attachedNodes.compactMap { $0 as? AVAudioUnitEffect }
                    .first { $0.audioComponentDescription.componentSubType == kAudioUnitSubType_PeakLimiter })
                let format = limiter.outputFormat(forBus: 0)
                let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
                defer { try? FileManager.default.removeItem(at: url) }
                try Self.record(limiter, format: format, to: url)
                let splitTracks = ProcessInfo.processInfo.environment["NEOMUSIC_AUDITION_SPLIT"] == "1"
                var tracks: [(node: AVAudioMixerNode, url: URL, name: String)] = []
                var splitRecording = true
                defer {
                    for track in tracks {
                        if splitRecording { track.node.removeTap(onBus: 0) }
                        try? FileManager.default.removeItem(at: track.url)
                    }
                }
                if splitTracks {
                    for (prepared, name) in [(false, "Outgoing"), (true, "Incoming")] {
                        let node = try XCTUnwrap(engine.autoMixOutput(prepared: prepared))
                        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
                        try Self.record(node, format: node.outputFormat(forBus: 0), to: url)
                        tracks.append((node, url, name))
                    }
                }
                var recording = true
                defer { if recording { limiter.removeTap(onBus: 0) } }
                engine.play(generation: 1, sequence: 3)
                var overlapped = false
                let deadline = ContinuousClock.now + .seconds(plan.duration + 8)
                while engine.debugState().deckID != next && ContinuousClock.now < deadline {
                    overlapped = overlapped || engine.isCrossfading
                    try await Task.sleep(for: .milliseconds(30))
                }
                guard overlapped, engine.debugState().deckID == next else {
                    XCTFail("Expected both decks to overlap, then advance to the prepared deck")
                    continue
                }
                if let following = ProcessInfo.processInfo.environment["NEOMUSIC_AUDITION_FOLLOWING_TRACK"] {
                    let url = AppStoragePaths.music.appendingPathComponent(following)
                    engine.prepareNext(resource: PlaybackResource(url: url, songID: following), generation: 2, sequence: 4)
                    print("Preparing the third deck input after handoff")
                }
                let elapsed = try XCTUnwrap(engine.debugState().currentPlaybackTime)
                let expected = plan.incomingStartTime + plan.duration * (1 + plan.incomingStartPlaybackRate) / 2
                XCTAssertEqual(elapsed, expected, accuracy: 0.7)
                try await Task.sleep(for: .seconds(2))
                if ProcessInfo.processInfo.environment["NEOMUSIC_AUDITION_FOLLOWING_TRACK"] != nil {
                    XCTAssertTrue(engine.debugState(prepared: true).isReady)
                }
                limiter.removeTap(onBus: 0)
                recording = false
                for track in tracks { track.node.removeTap(onBus: 0) }
                splitRecording = false
                for track in tracks {
                    if track.name == "Outgoing", ProcessInfo.processInfo.environment["NEOMUSIC_AUDITION_FOLLOWING_TRACK"] != nil {
                        let peak = try Self.peakInTail(of: track.url, seconds: 2.15)
                        print("Reused standby slot peak near and after handoff: \(peak)")
                        XCTAssertLessThan(peak, 0.02, "Preparing the third song must not reopen the outgoing DSP slot")
                    }
                    let clip = track.url.deletingPathExtension().appendingPathExtension("m4a")
                    defer { try? FileManager.default.removeItem(at: clip) }
                    try Self.encodeExcerpt(from: track.url, to: clip)
                    let attachment = XCTAttachment(contentsOfFile: clip)
                    attachment.name = "\(track.name)-\(threshold.rawValue)-\(index + 1).m4a"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
                let excerpt = url.deletingPathExtension().appendingPathExtension("m4a")
                defer { try? FileManager.default.removeItem(at: excerpt) }
                try Self.encodeExcerpt(from: url, to: excerpt)
                let attachment = XCTAttachment(contentsOfFile: excerpt)
                attachment.name = "AutoMix-\(threshold.rawValue)-\(index + 1).m4a"
                attachment.lifetime = .keepAlways
                add(attachment)
                if ProcessInfo.processInfo.environment["NEOMUSIC_AUDITION_REFERENCE"] == "1" {
                    let reference = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
                    defer { try? FileManager.default.removeItem(at: reference) }
                    let start = max(0, expected - 3)
                    try Self.encodeExcerpt(from: urls[index + 1], to: reference, range: start..<(expected + 3))
                    let original = XCTAttachment(contentsOfFile: reference)
                    original.name = "Reference-\(threshold.rawValue)-\(index + 1).m4a"
                    original.lifetime = .keepAlways
                    add(original)
                }
                print("BeatNet handoff \(index + 1) \(threshold) elapsed=\(elapsed) expected=\(expected)")
            }
        }
    }

    // Compress the completed recording off the audio callback before transferring it over Wi-Fi.
    private static func encodeExcerpt(from source: URL, to destination: URL, range: Range<Double>? = nil) throws {
        let input = try AVAudioFile(forReading: source)
        let format = input.processingFormat
        let output = try AVAudioFile(forWriting: destination, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channelCount, AVEncoderBitRateKey: 256_000
        ])
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192))
        if let range { input.framePosition = min(input.length, AVAudioFramePosition(range.lowerBound * format.sampleRate)) }
        let end = range.map { min(input.length, AVAudioFramePosition($0.upperBound * format.sampleRate)) } ?? input.length
        while input.framePosition < end {
            let remaining = AVAudioFrameCount(clamping: end - input.framePosition)
            try input.read(into: buffer, frameCount: min(remaining, buffer.frameCapacity))
            XCTAssertGreaterThan(buffer.frameLength, 0)
            guard buffer.frameLength > 0 else { break }
            try output.write(from: buffer)
        }
    }

    private static func peakInTail(of url: URL, seconds: Double) throws -> Float {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let frames = min(file.length, AVAudioFramePosition(seconds * format.sampleRate))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        file.framePosition = file.length - frames
        try file.read(into: buffer)
        let channels = try XCTUnwrap(buffer.floatChannelData)
        return (0..<Int(format.channelCount)).map { channel in
            UnsafeBufferPointer(start: channels[channel], count: Int(buffer.frameLength)).reduce(0) { max($0, abs($1)) }
        }.max() ?? 0
    }

    private static func record(_ node: AVAudioNode, format: AVAudioFormat, to url: URL) throws {
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try node.installAudioTap(onBus: 0, bufferSize: AVAudioFrameCount(format.sampleRate / 10), format: format) { buffer, _ in
            try? file.write(from: buffer)
        }
    }
}
