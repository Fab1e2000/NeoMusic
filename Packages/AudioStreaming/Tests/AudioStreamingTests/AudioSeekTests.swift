import AVFoundation
import XCTest
@testable import AudioStreaming

final class AudioSeekTests: XCTestCase {
    func testDurationFallsBackToBitrateWhenPacketCountOverflowsAndClampsShortSource() {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 8_000, channels: 1, interleaved: true)!
        let source = MemorySource(length: 32_044, hint: kAudioFileWAVEType)
        let entry = AudioEntry(source: source, entryId: AudioEntryId(id: "duration"), outputAudioFormat: format)
        entry.sampleRate = Float(format.sampleRate)
        entry.audioStreamFormat = format.basicStreamDescription
        entry.audioStreamFormat.mFramesPerPacket = 2
        entry.audioStreamState.dataOffset = 44

        entry.audioStreamState.dataPacketOffset = 2_000
        XCTAssertEqual(entry.duration(), 0.5)
        entry.audioStreamState.dataPacketOffset = UInt64.max
        XCTAssertEqual(entry.duration(), 1)
        entry.audioStreamState.dataOffset = 32_045
        XCTAssertEqual(entry.duration(), 0)
    }

    func testRingCopiesAndConsumesLinearAndWrappedSamplesAndSeekReset() {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 8_000, channels: 1, interleaved: true)!
        let renderer = AudioRendererContext(configuration: .init(bufferSizeInSeconds: 8.0 / 8_000), outputAudioFormat: format)
        var output = [Float](repeating: -1, count: 8)
        renderer.lock.withLock {
            [Float(1), 2, 3, 4, 5, 6].withUnsafeBytes { renderer.appendFrames(from: $0.baseAddress!, count: 6) }
            let linear = output.withUnsafeMutableBytes { renderer.copyFrames(to: $0.baseAddress!, count: 5, muted: false) }
            XCTAssertEqual(linear, 5)
            XCTAssertEqual(Array(output.prefix(5)), [1, 2, 3, 4, 5])
            [Float(7), 8, 9, 10, 11, 12, 13].withUnsafeBytes { renderer.appendFrames(from: $0.baseAddress!, count: 7) }
            XCTAssertEqual(renderer.bufferContext.frameUsedCount, 8)
            let wrapped = output.withUnsafeMutableBytes { renderer.copyFrames(to: $0.baseAddress!, count: 8, muted: false) }
            XCTAssertEqual(wrapped, 8)
            XCTAssertEqual(output, [6, 7, 8, 9, 10, 11, 12, 13])
            XCTAssertEqual(renderer.bufferContext.frameUsedCount, 0)
            [Float(40), 41].withUnsafeBytes { renderer.appendFrames(from: $0.baseAddress!, count: 2) }
        }
        renderer.resetBuffers()
        renderer.lock.withLock {
            [Float(21), 22].withUnsafeBytes { renderer.appendFrames(from: $0.baseAddress!, count: 2) }
            let afterReset = output.withUnsafeMutableBytes { renderer.copyFrames(to: $0.baseAddress!, count: 8, muted: false) }
            XCTAssertEqual(afterReset, 2)
            XCTAssertEqual(Array(output.prefix(2)), [21, 22])
            XCTAssertEqual(renderer.bufferContext.frameUsedCount, 0)
        }
    }

    func testFullBufferWaiterStopsWhenCancellationRacesItsRegistration() {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 8_000, channels: 1, interleaved: true)!
        let renderer = AudioRendererContext(configuration: .init(bufferSizeInSeconds: 1.0 / 8_000), outputAudioFormat: format)
        renderer.lock.withLock {
            [Float(1)].withUnsafeBytes { renderer.appendFrames(from: $0.baseAddress!, count: 1) }
        }
        let checkedStop = DispatchSemaphore(value: 0)
        let registerWaiter = DispatchSemaphore(value: 0)
        let stopped = Atomic(false)
        let exited = expectation(description: "full decoder exits after stop")
        DispatchQueue.global().async {
            let result = renderer.waitForFreeFrames {
                if stopped.value { return true }
                checkedStop.signal()
                XCTAssertEqual(registerWaiter.wait(timeout: .now() + 3), .success)
                return false
            }
            XCTAssertNil(result)
            exited.fulfill()
        }
        XCTAssertEqual(checkedStop.wait(timeout: .now() + 3), .success)
        stopped.write { $0 = true }
        registerWaiter.signal()
        renderer.wakeDecoder()
        wait(for: [exited], timeout: 3)
    }

    func testStopReturnsFromFullBackupDecodeWithoutRendering() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "cbr", withExtension: "mp3", subdirectory: "Fixtures"))
        let data = try Data(contentsOf: url)
        let player = AudioPlayer(configuration: .init(bufferSizeInSeconds: 0.025), externalRenderOutput: true)
        let source = MemorySource(length: data.count, hint: kAudioFileMP3Type)
        let full = expectation(description: "backup decoder filled its output capacity")
        let closed = expectation(description: "blocked source queue exits and closes the backup")
        let observedFull = Atomic(false)
        player.bufferedFramesDidChange = { duration in
            if duration >= Double(Int(44_100 * 0.025)) / 44_100, !observedFull.value {
                observedFull.write { $0 = true }
                full.fulfill()
            }
        }
        source.onOpen = { source in
            source.delegate?.dataAvailable(source: source, data: data)
        }
        source.onClose = { closed.fulfill() }
        player.play(source: source, entryId: "backup", format: player.renderAudioFormat)
        wait(for: [full], timeout: 3)
        player.stop()
        wait(for: [closed], timeout: 3)
        let queueDrained = expectation(description: "backup parser and converter released")
        player.sourceQueue.async {
            XCTAssertFalse(player.hasActiveDecoderResources)
            queueDrained.fulfill()
        }
        wait(for: [queueDrained], timeout: 3)
    }

    @MainActor func testDecodedPCMNotificationOccursAfterSamplesAreCommitted() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "cbr", withExtension: "mp3", subdirectory: "Fixtures"))
        let data = try Data(contentsOf: url)
        let decoder = try Decoder(data: data, hint: kAudioFileMP3Type)
        let firstReady = Atomic(0.0)
        let renderer = decoder.renderer
        let verifyCommit: @MainActor @Sendable (TimeInterval) -> Void = { [weak renderer] duration in
            guard let renderer else { return }
            let frames = renderer.lock.withLock { renderer.bufferContext.frameUsedCount }
            XCTAssertEqual(duration, Double(frames) / 44_100)
            firstReady.write { if $0 == 0 { $0 = duration } }
        }
        renderer.bufferedFramesDidChange = { duration in
            // The fixture feeds the decoder synchronously on the main actor.
            MainActor.assumeIsolated { verifyCommit(duration) }
        }
        XCTAssertEqual(firstReady.value, 0)
        try decoder.feed(data.prefix(8192), final: false)
        XCTAssertGreaterThan(firstReady.value, 0)
    }

    func testPlayerReleasesParserAndConverterAfterNormalEOF() throws {
        let (player, source, data) = try makePlayerAndSource()
        source.onOpen = { source in
            source.delegate?.dataAvailable(source: source, data: data.prefix(8192))
            XCTAssertTrue(player.hasActiveDecoderResources)
            source.delegate?.endOfFileOccurred(source: source)
            XCTAssertFalse(player.hasActiveDecoderResources)
        }
        let opened = expectation(description: "normal input finished")
        source.onClose = { opened.fulfill() }
        player.play(source: source, entryId: "finite", format: player.renderAudioFormat)
        wait(for: [opened], timeout: 3)
        player.stop()
    }

    func testPlayerReleasesSkippedDecoderBeforeOpeningReplacement() throws {
        let (player, source, data) = try makePlayerAndSource()
        let decoded = expectation(description: "first converter is active")
        source.onOpen = { source in
            source.delegate?.dataAvailable(source: source, data: data.prefix(8192))
            XCTAssertTrue(player.hasActiveDecoderResources)
            decoded.fulfill()
        }
        player.play(source: source, entryId: "skipped", format: player.renderAudioFormat)
        wait(for: [decoded], timeout: 3)
        let next = MemorySource(length: data.count, hint: kAudioFileMP3Type)
        let opened = expectation(description: "replacement starts after releasing old resources")
        next.onOpen = { _ in
            XCTAssertFalse(player.hasActiveDecoderResources)
            opened.fulfill()
        }
        player.play(source: next, entryId: "replacement", format: player.renderAudioFormat)
        wait(for: [opened], timeout: 3)
        player.stop()
    }

    func testRemovingDuplicateOfCurrentURLStopsWithoutDroppingNextItem() throws {
        let (player, current, data) = try makePlayerAndSource()
        let url = URL(fileURLWithPath: "/duplicate.mp3")
        let decoded = expectation(description: "current source decoded")
        let closed = expectation(description: "current source closed")
        current.onOpen = { source in
            source.delegate?.dataAvailable(source: source, data: data.prefix(8192))
            decoded.fulfill()
        }
        current.onClose = { [weak player] in
            XCTAssertEqual(player?.stopReason, .userAction)
            closed.fulfill()
        }
        player.play(source: current, entryId: url.absoluteString, format: player.renderAudioFormat)
        wait(for: [decoded], timeout: 3)

        let duplicate = MemorySource(length: data.count, hint: kAudioFileMP3Type)
        duplicate.onOpen = { _ in XCTFail("The removed entry must not open") }
        let next = MemorySource(length: data.count, hint: kAudioFileMP3Type)
        let openedNext = expectation(description: "retained next source opened")
        next.onOpen = { _ in openedNext.fulfill() }
        player.queue(source: duplicate, entryId: url.absoluteString, format: player.renderAudioFormat)
        player.queue(source: next, entryId: "next", format: player.renderAudioFormat)
        player.sourceQueue.sync {}
        XCTAssertEqual(Set(player.entriesQueue.pendingEntriesId().map(\.id)), [url.absoluteString, "next"])

        player.removeFromQueue(url: url)

        wait(for: [closed, openedNext], timeout: 3, enforceOrder: true)
        player.stop()
        player.sourceQueue.sync {}
    }

    func testPlaybackDelegateIsWeakAfterReplacement() {
        let player = AudioPlayer(externalRenderOutput: true)
        let previous = CompletionObserver { _, _, _ in }
        player.delegate = previous
        XCTAssertTrue(player.delegate === previous)

        var replacement: CompletionObserver? = CompletionObserver { _, _, _ in }
        player.delegate = replacement
        XCTAssertNotNil(replacement)
        XCTAssertTrue(player.delegate === replacement)
        replacement = nil
        XCTAssertNil(player.delegate)
        withExtendedLifetime(previous) {}
    }

    func testStoppingWithRetainedQueueReportsUserActionForPreviousEntry() throws {
        let (player, current, data) = try makePlayerAndSource()
        let decoded = expectation(description: "current source decoded")
        let openedNext = expectation(description: "retained source opened")
        let finished = expectation(description: "previous entry reported its stop reason")
        let observer = CompletionObserver { entryID, reason, _ in
            XCTAssertEqual(entryID.id, "current")
            XCTAssertEqual(reason, .userAction)
            XCTAssertTrue(Thread.isMainThread)
            player.delegate = nil
            XCTAssertNil(player.delegate)
            finished.fulfill()
        }
        player.delegate = observer
        defer {
            player.delegate = nil
            player.stop()
            player.sourceQueue.sync {}
            withExtendedLifetime(observer) {}
        }
        current.onOpen = { source in
            source.delegate?.dataAvailable(source: source, data: data.prefix(8192))
            decoded.fulfill()
        }
        player.play(source: current, entryId: "current", format: player.renderAudioFormat)
        wait(for: [decoded], timeout: 3)

        let next = MemorySource(length: data.count, hint: kAudioFileMP3Type)
        next.onOpen = { _ in openedNext.fulfill() }
        player.queue(source: next, entryId: "next", format: player.renderAudioFormat)
        player.sourceQueue.sync {}

        player.stop(clearQueue: false)

        wait(for: [openedNext, finished], timeout: 3, enforceOrder: true)
        XCTAssertEqual(player.stopReason, AudioPlayerStopReason.none)
    }

    func testFinishProgressAfterSeekUsesOutputSampleRate() throws {
        let data = try m4aFixture()
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                                channels: 2, interleaved: true))
        let player = AudioPlayer(outputFormat: format, externalRenderOutput: true)
        let source = MemorySource(length: data.count, hint: kAudioFileM4AType, canSeek: false)
        let opened = expectation(description: "44.1 kHz source opened")
        let seekReachedSource = expectation(description: "seek reached the source")
        let finished = expectation(description: "playback reported the finish position")
        let observer = CompletionObserver { entryID, reason, progress in
            XCTAssertEqual(entryID.id, "resampled")
            XCTAssertEqual(reason, .eof)
            XCTAssertEqual(progress, 6, accuracy: 0.02)
            finished.fulfill()
        }
        player.delegate = observer
        defer {
            player.delegate = nil
            player.stop()
            player.sourceQueue.sync {}
            withExtendedLifetime(observer) {}
        }
        source.onOpen = { source in
            source.delegate?.dataAvailable(source: source, data: data.prefix(8192))
            opened.fulfill()
        }
        source.onSeek = { _ in seekReachedSource.fulfill() }
        player.play(source: source, entryId: "resampled", format: format)
        wait(for: [opened], timeout: 3)
        player.seek(to: 4)
        wait(for: [seekReachedSource], timeout: 3)
        player.sourceQueue.sync {
            source.delegate?.dataAvailable(source: source, data: data)
            source.delegate?.endOfFileOccurred(source: source)
        }
        XCTAssertEqual(player.progress, 4, accuracy: 0.00001)
        XCTAssertGreaterThan(player.bufferedDuration, 1.9)

        let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
        for _ in 0..<32 {
            output.frameLength = output.frameCapacity
            XCTAssertEqual(player.renderExternal(inNumberFrames: output.frameLength, ioData: output.mutableAudioBufferList), noErr)
            if player.progress == 0 { break }
        }
        wait(for: [finished], timeout: 3)
    }

    func testPlayerReleasesDecoderAfterFormatFailure() throws {
        let (player, _, _) = try makePlayerAndSource()
        let source = MemorySource(length: 6, hint: kAudioFileWAVEType)
        let closed = expectation(description: "invalid source closed")
        source.onClose = { closed.fulfill() }
        source.onOpen = { source in
            source.delegate?.dataAvailable(source: source, data: Data("broken".utf8))
            XCTAssertTrue(player.hasActiveDecoderResources)
            source.delegate?.endOfFileOccurred(source: source)
            XCTAssertFalse(player.hasActiveDecoderResources)
        }
        player.play(source: source, entryId: "broken", format: player.renderAudioFormat)
        wait(for: [closed], timeout: 3)
        player.stop()
    }

    private func makePlayerAndSource() throws -> (AudioPlayer, MemorySource, Data) {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "cbr", withExtension: "mp3", subdirectory: "Fixtures"))
        let data = try Data(contentsOf: url)
        let player = AudioPlayer(externalRenderOutput: true)
        return (player, MemorySource(length: data.count, hint: kAudioFileMP3Type), data)
    }

    func testM4AProbeMatchesWholeFileAtEveryHeaderByteBoundary() throws {
        let fixture = try m4aFixture()
        let expected: Mp4ProbeResult = .streamable
        XCTAssertEqual(try Mp4Restructure().probe(fixture, totalLength: fixture.count), expected)
        let decisionOffset = 36
        for boundary in 0...decisionOffset {
            let parser = Mp4Restructure()
            let outcome = try parser.probe(fixture.prefix(boundary), totalLength: fixture.count)
            XCTAssertEqual(outcome, boundary < decisionOffset ? .needsMoreData : expected, "boundary \(boundary)")
            XCTAssertEqual(try parser.probe(fixture, totalLength: fixture.count), expected)
        }
        let remoteProbe = Mp4Restructure()
        for length in 0..<decisionOffset {
            XCTAssertEqual(try remoteProbe.probe(fixture.prefix(length), totalLength: nil), .needsMoreData)
        }
        XCTAssertEqual(try remoteProbe.probe(fixture.prefix(decisionOffset), totalLength: nil), expected)
    }

    func testM4ARelocationPreservesAACAndHandlesEveryTailBoundary() throws {
        let fixture = try m4aFixture()
        let movieRange = 28..<1831
        var movie = fixture.subdata(in: movieRange)
        let chunkTable = try XCTUnwrap(movie.range(of: Data("stco".utf8))).lowerBound
        let entryCount = Int(readBE32(movie, chunkTable + 8))
        for entry in 0..<entryCount {
            let index = chunkTable + 12 + entry * 4
            let shifted = readBE32(movie, index) - UInt32(movie.count)
            movie.replaceSubrange(index..<(index + 4), with: withUnsafeBytes(of: shifted.bigEndian) { Array($0) })
        }
        let tailOffset = fixture.count - movie.count
        let prefix = fixture.prefix(movieRange.lowerBound) + fixture.suffix(from: movieRange.upperBound)
        let tailFile = prefix + movie
        let decisionOffset = 44
        for boundary in 0...decisionOffset {
            let parser = Mp4Restructure()
            XCTAssertEqual(try parser.probe(tailFile.prefix(boundary), totalLength: tailFile.count),
                           boundary < decisionOffset ? .needsMoreData : .relocateMoov(searchOffset: tailOffset))
            XCTAssertEqual(try parser.probe(tailFile, totalLength: tailFile.count), .relocateMoov(searchOffset: tailOffset))
        }
        let parser = Mp4Restructure()
        _ = try parser.probe(tailFile, totalLength: tailFile.count)
        for length in 0..<movie.count {
            XCTAssertNil(try parser.restructureMoov(data: movie.prefix(length), tailLength: movie.count))
        }
        let relocated = try XCTUnwrap(parser.restructureMoov(data: movie, tailLength: movie.count))
        let stream = relocated.initialData + tailFile.suffix(from: relocated.mdatOffset)
        let baseline = try Decoder(data: fixture, hint: kAudioFileM4AType)
        let decoder = try Decoder(data: stream, hint: kAudioFileM4AType)
        try baseline.feed(fixture)
        try decoder.feed(stream)
        XCTAssertEqual(decoder.samples, baseline.samples)
    }

    func testM4AProbeRejectsInvalidSizesAndWaitsForExtendedAndUUIDHeaders() throws {
        let fixture = try m4aFixture()
        let extended = Data([0, 0, 0, 1]) + Data("uuid".utf8) + Data([0, 0, 0, 0, 0, 0, 0, 32])
            + Data(repeating: 0, count: 16)
        let stream = extended + fixture
        for boundary in 0..<68 {
            XCTAssertEqual(try Mp4Restructure().probe(stream.prefix(boundary), totalLength: stream.count), .needsMoreData)
        }
        XCTAssertEqual(try Mp4Restructure().probe(stream.prefix(68), totalLength: stream.count), .streamable)
        let undersized = Data([0, 0, 0, 7]) + Data("free".utf8)
        let toEOF = Data([0, 0, 0, 0]) + Data("mdat".utf8)
        let extendedHeader = Data([0, 0, 0, 1]) + Data("mdat".utf8)
        let overflow = extendedHeader + Data(repeating: 0xff, count: 8)
        let truncated = extendedHeader + Data([0, 0])
        for malformed in [undersized, toEOF, overflow, truncated] {
            XCTAssertThrowsError(try Mp4Restructure().probe(malformed, totalLength: malformed.count, atEOF: true))
        }
    }

    private func m4aFixture() throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "audio", withExtension: "m4a", subdirectory: "Fixtures"))
        return try Data(contentsOf: url)
    }

    private func readBE32(_ data: Data, _ offset: Int) -> UInt32 {
        data[offset..<(offset + 4)].reduce(0) { ($0 << 8) | UInt32($1) }
    }

    func testPausedSeekReadinessDoesNotConsumeTargetSamples() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "vbr", withExtension: "mp3", subdirectory: "Fixtures"))
        let data = try Data(contentsOf: url)
        let decoder = try Decoder(data: data, hint: kAudioFileMP3Type)
        try decoder.feed(data.prefix(8192), final: false)
        decoder.context.resumeAfterSeek.write { $0 = false }
        decoder.processor.processSeek(to: 3.125)
        try decoder.feed(data.dropFirst(decoder.source.position))
        XCTAssertEqual(decoder.context.state.value, .paused, "Readiness must not wait for an active output device")
        let render = AudioPlayerRenderProcessor(playerContext: decoder.context,
            rendererContext: decoder.renderer,
            outputAudioFormat: AVAudioFormat(commonFormat: .pcmFormatFloat32,
                sampleRate: 44_100, channels: 2, interleaved: true)!.basicStreamDescription)
        let buffered = decoder.renderer.bufferContext.frameUsedCount
        XCTAssertGreaterThan(buffered, 0)
        for _ in 0..<12 { _ = render.inRender(inNumberFrames: 4096) }
        XCTAssertEqual(decoder.context.state.value, .paused)
        XCTAssertEqual(decoder.entry.framesPlayed, 0)
        XCTAssertEqual(decoder.renderer.bufferContext.frameUsedCount, buffered)
        XCTAssertEqual(decoder.entry.progress, 3.125, accuracy: 0.00001)
        decoder.context.resumeAfterSeek.write { $0 = true }
        decoder.context.setInternalState(to: .playing)
        _ = render.inRender(inNumberFrames: 4096)
        XCTAssertGreaterThan(decoder.entry.framesPlayed, 0)
        XCTAssertGreaterThan(decoder.entry.progress, 3.125)
    }

    func testNewSeekIsProcessedAfterAnInFlightSeekWithoutWaitingForData() throws {
        let data = try m4aFixture()
        let player = AudioPlayer(externalRenderOutput: true)
        let source = MemorySource(length: data.count, hint: kAudioFileM4AType)
        let opened = expectation(description: "stream metadata loaded")
        let first = expectation(description: "first seek reached the source")
        let latest = expectation(description: "latest seek reached the source")
        let finishFirst = DispatchSemaphore(value: 0)
        defer { finishFirst.signal(); player.stop() }
        source.onOpen = { source in
            source.delegate?.dataAvailable(source: source, data: data.prefix(8192))
            opened.fulfill()
        }
        var positions: [Int] = []
        source.onSeek = { source in
            positions.append(source.position)
            if positions.count == 1 {
                XCTAssertGreaterThan(source.position, 0, "The first seek must use the parsed packet table")
                first.fulfill()
                XCTAssertEqual(finishFirst.wait(timeout: .now() + 3), .success)
            } else {
                XCTAssertEqual(positions.count, 2)
                XCTAssertGreaterThan(source.position, positions[0])
                latest.fulfill()
            }
        }
        player.play(source: source, entryId: "seek", format: player.renderAudioFormat)
        wait(for: [opened], timeout: 3)
        player.seek(to: 1, resumeAfterSeek: false)
        wait(for: [first], timeout: 3)
        player.seek(to: 2, resumeAfterSeek: false)
        player.seek(to: 3, resumeAfterSeek: false)
        finishFirst.signal()
        wait(for: [latest], timeout: 3)
        player.sourceQueue.sync {}
        XCTAssertEqual(player.progress, 3, accuracy: 0.00001)
    }

    func testFinishingAnOldSeekKeepsTheNewestRequestPending() throws {
        let request = SeekRequest()
        XCTAssertTrue(request.submit(time: 1))
        let first = try XCTUnwrap(request.pending)
        XCTAssertFalse(request.submit(time: 2))
        XCTAssertTrue(request.finish(first))
        let latest = try XCTUnwrap(request.pending)
        XCTAssertEqual(latest.time, 2)
        XCTAssertFalse(request.finish(latest))
        XCTAssertNil(request.pending)
        XCTAssertTrue(request.submit(time: 3))
    }

    func testUnrepresentableSeekRestartsAtBeginning() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "cbr", withExtension: "mp3", subdirectory: "Fixtures"))
        let data = try Data(contentsOf: url)
        let baseline = try Decoder(data: data, hint: kAudioFileMP3Type)
        try baseline.feed(data)
        let expected = Array(baseline.samples.prefix(4096))
        XCTAssertEqual(expected.count, 4096)

        let overflowingSampleTime = Double(Int.max) / 44_100
        for target in [Double.greatestFiniteMagnitude, overflowingSampleTime, .infinity, .nan] {
            let decoder = try Decoder(data: data, hint: kAudioFileMP3Type)
            try decoder.feed(data.prefix(8192), final: false)
            decoder.processor.processSeek(to: target)
            XCTAssertEqual(decoder.source.position, 0)
            XCTAssertEqual(decoder.entry.progress, 0)
            try decoder.feed(data)
            XCTAssertEqual(Array(decoder.samples.prefix(4096)), expected)
        }
    }

    func testNonSeekableSourceRestartsFromBeginningAndDiscardsToTarget() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "cbr", withExtension: "mp3", subdirectory: "Fixtures"))
        let data = try Data(contentsOf: url)
        let baseline = try Decoder(data: data, hint: kAudioFileMP3Type)
        try baseline.feed(data)
        let reference = baseline.samples
        let decoder = try Decoder(data: data, hint: kAudioFileMP3Type, canSeek: false)
        try decoder.feed(data.prefix(8192), final: false)
        let target = 3.125
        decoder.processor.processSeek(to: target)
        XCTAssertEqual(decoder.source.position, 0, "A non-seekable source must restart from the stream beginning")
        try decoder.feed(data)
        let actual = Array(decoder.samples.prefix(4096))
        let offset = Int((target * 44_100).rounded()) * 2
        let expected = Array(reference.dropFirst(offset).prefix(actual.count))
        XCTAssertGreaterThan(actual.count, 1000)
        XCTAssertEqual(actual.count, expected.count)
        let rms = sqrt(zip(actual, expected).reduce(0.0) { $0 + pow(Double($1.0 - $1.1), 2) } / Double(max(actual.count, 1)))
        XCTAssertLessThan(rms, 0.008)
    }

    func testTruncatedHeaderFailsAtEndOfInput() throws {
        let data = Data("broken".utf8)
        let decoder = try Decoder(data: data, hint: kAudioFileWAVEType)
        XCTAssertEqual(decoder.processor.parseFileStreamBytes(data: data), noErr)
        XCTAssertEqual(decoder.processor.finishFileStream(), kAudioFileStreamError_UnsupportedDataFormat)
        XCTAssertEqual(decoder.entry.framesPlayed, 0)
    }

    func testPCMSeekRestartsContainerAndMatchesSamples() throws {
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100 * 6))
        buffer.frameLength = buffer.frameCapacity
        for frame in 0..<Int(buffer.frameLength) {
            let time = Double(frame) / 44_100
            let value = Float(sin(2 * .pi * (150 * time + 37 * time * time)) * 0.3)
            buffer.floatChannelData![0][frame] = value
            buffer.floatChannelData![1][frame] = value
        }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }
        let data = try Data(contentsOf: url)
        let decoder = try Decoder(data: data, hint: kAudioFileWAVEType)
        try decoder.feed(data.prefix(8192), final: false)
        for target in [0.6, 3.0, 5.4, 1.325, 0, 2.437, 2.437] {
            decoder.processor.processSeek(to: target)
            XCTAssertEqual(decoder.source.position, 0)
            try decoder.feed(data)
            let actual = Array(decoder.samples.prefix(4096))
            XCTAssertEqual(actual.count, 4096)
            let offset = Int((target * 44_100).rounded())
            let rms = sqrt(actual.enumerated().reduce(0.0) {
                $0 + pow(Double($1.element - buffer.floatChannelData![0][offset + $1.offset / 2]), 2)
            } / Double(actual.count))
            XCTAssertLessThan(rms, 0.00001, "PCM timeline mismatch at \(target): \(rms)")
        }
    }

    func testSeekDoesNotAdvanceWhileWaitingForDecodedAudio() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "vbr", withExtension: "mp3", subdirectory: "Fixtures"))
        let decoder = try Decoder(data: Data(contentsOf: url), hint: kAudioFileMP3Type)
        decoder.context.setInternalState(to: .waitingForDataAfterSeek)
        let render = AudioPlayerRenderProcessor(playerContext: decoder.context,
            rendererContext: decoder.renderer,
            outputAudioFormat: AVAudioFormat(commonFormat: .pcmFormatFloat32,
                sampleRate: 44_100, channels: 2, interleaved: true)!.basicStreamDescription)
        // More than one second of output requests with no decoded input.
        for _ in 0..<12 { _ = render.inRender(inNumberFrames: 4096) }
        XCTAssertEqual(decoder.context.state.value, .bufferring)
        XCTAssertEqual(decoder.entry.framesPlayed, 0)
    }

    func testSeekMatchesDecodedAudioForCBRAndVBRAndLossless() throws {
        for (name, ext, hint) in [
            ("cbr", "mp3", kAudioFileMP3Type),
            ("vbr", "mp3", kAudioFileMP3Type),
            ("audio", "m4a", kAudioFileM4AType),
            ("audio", "flac", kAudioFileFLACType),
        ] {
            let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Fixtures"))
            let data = try Data(contentsOf: url)
            let baseline = try Decoder(data: data, hint: hint)
            try baseline.feed(data)
            let reference = baseline.samples
            let file = try AVAudioFile(forReading: url)
            XCTAssertEqual(reference.count / 2, Int(file.length), "Valid frame count: \(name).\(ext)")
            let native = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096)!
            try file.read(into: native)
            let nativeLeft = native.floatChannelData![0]
            let baselineRMS = sqrt((0..<Int(native.frameLength)).reduce(0.0) {
                $0 + pow(Double(reference[$1 * 2] - nativeLeft[$1]), 2)
            } / Double(native.frameLength))
            XCTAssertLessThan(baselineRMS, 0.008, "Native file timeline mismatch: \(name).\(ext), RMS \(baselineRMS)")
            let decoder = try Decoder(data: data, hint: hint)
            try decoder.feed(data.prefix(8192), final: false)
            // Forward, backward, repeated and fractional-second lyric jumps.
            let duration = Double(file.length) / file.processingFormat.sampleRate
            for target in [duration * 0.1, duration * 0.5, duration * 0.9, 4.125, 1.325, 5.425, 0, 2.437, 2.437] {
                decoder.processor.processSeek(to: target)
                XCTAssertEqual(decoder.context.state.value, .bufferring)
                try decoder.feed(data.dropFirst(decoder.source.position))
                let actual = Array(decoder.samples.prefix(4096))
                let offset = Int((target * 44_100).rounded()) * 2
                let expected = Array(reference.dropFirst(offset).prefix(actual.count))
                XCTAssertGreaterThan(actual.count, 1000, "\(name) @ \(target)")
                XCTAssertEqual(actual.count, expected.count)
                let rms = sqrt(zip(actual, expected).reduce(0.0) { $0 + pow(Double($1.0 - $1.1), 2) } / Double(max(actual.count, 1)))
                XCTAssertLessThan(rms, 0.008, "\(name).\(ext) @ \(target): RMS \(rms)")
            }
        }
    }
}

private final class CompletionObserver: AudioPlayerDelegate {
    private let onFinish: (AudioEntryId, AudioPlayerStopReason, Double) -> Void

    init(onFinish: @escaping (AudioEntryId, AudioPlayerStopReason, Double) -> Void) {
        self.onFinish = onFinish
    }

    func audioPlayerDidStartPlaying(player: AudioPlayer, with entryId: AudioEntryId) {}
    func audioPlayerDidFinishBuffering(player: AudioPlayer, with entryId: AudioEntryId) {}
    func audioPlayerStateChanged(player: AudioPlayer, with newState: AudioPlayerState, previous: AudioPlayerState) {}
    func audioPlayerDidFinishPlaying(player: AudioPlayer, entryId: AudioEntryId, stopReason: AudioPlayerStopReason,
                                     progress: Double, duration: Double) {
        onFinish(entryId, stopReason, progress)
    }
    func audioPlayerUnexpectedError(player: AudioPlayer, error: AudioPlayerError) {}
    func audioPlayerDidCancel(player: AudioPlayer, queuedItems: [AudioEntryId]) {}
    func audioPlayerDidReadMetadata(player: AudioPlayer, metadata: [String: String]) {}
}

private final class MemorySource: CoreAudioStreamSource {
    var position = 0
    let length: Int
    let audioFileHint: AudioFileTypeID
    let canSeek: Bool
    weak var delegate: AudioStreamSourceDelegate?
    let underlyingQueue = DispatchQueue(label: "seek-test")
    var onOpen: ((MemorySource) -> Void)?
    var onSeek: ((MemorySource) -> Void)?
    var onClose: (() -> Void)?
    init(length: Int, hint: AudioFileTypeID, canSeek: Bool = true) {
        self.length = length
        self.audioFileHint = hint
        self.canSeek = canSeek
    }
    func seek(at offset: Int) {
        position = offset
        if let onOpen {
            self.onOpen = nil
            onOpen(self)
        } else {
            onSeek?(self)
        }
    }
    func close() {
        let callback = onClose
        onClose = nil
        callback?()
    }
    func suspend() {}
    func resume() {}
}

private final class Decoder {
    let source: MemorySource
    let context = AudioPlayerContext()
    let renderer: AudioRendererContext
    let entry: AudioEntry
    let processor: AudioFileStreamProcessor
    var failure: AudioPlayerError?

    init(data: Data, hint: AudioFileTypeID, canSeek: Bool = true) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 2, interleaved: true)!
        source = MemorySource(length: data.count, hint: hint, canSeek: canSeek)
        entry = AudioEntry(source: source, entryId: AudioEntryId(id: "fixture"), outputAudioFormat: format)
        renderer = AudioRendererContext(configuration: AudioPlayerConfiguration(bufferSizeInSeconds: 8), outputAudioFormat: format)
        context.audioPlayingEntry = entry
        context.audioReadingEntry = entry
        processor = AudioFileStreamProcessor(playerContext: context, rendererContext: renderer, outputAudioFormat: format.basicStreamDescription)
        processor.fileStreamCallback = { [weak self] effect in
            if case let .raiseError(error) = effect { self?.failure = error }
        }
        XCTAssertEqual(processor.openFileStream(with: hint), noErr)
    }
    func feed(_ data: Data, final: Bool = true) throws {
        let status = processor.parseFileStreamBytes(data: data)
        XCTAssertEqual(status, noErr)
        XCTAssertNil(failure)
        if final { XCTAssertEqual(processor.finishFileStream(), noErr) }
    }
    var samples: [Float] {
        guard let data = renderer.audioBuffer.mData else { return [] }
        return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: Int(renderer.bufferContext.frameUsedCount) * 2))
    }
}
