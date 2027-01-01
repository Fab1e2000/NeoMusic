import AVFoundation
import Foundation
import Network
import XCTest
@testable import FFmpegAudio

final class FFmpegAudioTests: XCTestCase {
    private static let fixturesDir = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures")

    func testFLACMP3M4AStreamingSeekAndSingleChannelDiskCache() throws {
        for name in ["audio.flac", "cbr.mp3", "vbr.mp3", "audio.m4a"] {
            let fileURL = Self.fixturesDir.appendingPathComponent(name)
            let originalData = try Data(contentsOf: fileURL)
            let server = try LocalRangeHTTPServer(data: originalData)
            defer { server.stop() }

            let cacheDir = URL.temporaryDirectory.appendingPathComponent("FFmpegAudioTest-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: cacheDir) }
            let partialURL = cacheDir.appendingPathComponent(name + ".part")

            let cacheCompleted = expectation(description: "\(name) single-channel cache completed")
            let resultLock = NSLock()
            let stateBox = TestStateBox()

            let player = FFmpegStreamPlayer(bufferSizeInSeconds: 4, startupBufferSeconds: 0.1)
            defer { player.stop() }

            let bufferedReady = expectation(description: "\(name) buffered initial frames")
            player.onBufferedDurationChanged = { duration in
                if duration >= 0.1 {
                    let shouldFulfill = resultLock.withLock { () -> Bool in
                        guard !stateBox.fulfilledInitial else { return false }
                        stateBox.fulfilledInitial = true
                        return true
                    }
                    if shouldFulfill { bufferedReady.fulfill() }
                }
            }

            let cacheConfig = StreamCacheConfiguration(
                partialFileURL: partialURL,
                prefetchFullTrack: true,
                expectedByteCount: Int64(originalData.count),
                onComplete: { _, size in
                    resultLock.withLock { stateBox.completedSize = size }
                    cacheCompleted.fulfill()
                }
            )

            player.play(url: server.url, initialPosition: 0, startPlaying: true, cacheConfig: cacheConfig)
            wait(for: [bufferedReady, cacheCompleted], timeout: 5.0)

            let completedSize = resultLock.withLock { stateBox.completedSize }
            XCTAssertEqual(completedSize, Int64(originalData.count), "\(name) cached size mismatch")
            XCTAssertEqual(try Data(contentsOf: partialURL), originalData, "\(name) cached bytes must match original")
            XCTAssertGreaterThan(player.duration, 1.0, "\(name) duration must be parsed")

            // Now seek forward and backward — since full file is cached in single channel, 0 new HTTP requests!
            let requestsBeforeSeek = server.requestCount
            let dur = player.duration
            for target in [dur * 0.65, dur * 0.25, dur * 0.8] {
                let start = ProcessInfo.processInfo.systemUptime
                player.seek(to: target, resumeAfterSeek: true)

                let deadline = Date().addingTimeInterval(3.0)
                while (player.isSeeking || player.bufferedDuration < 0.05) && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.005)
                }
                let elapsedMs = (ProcessInfo.processInfo.systemUptime - start) * 1000
                XCTAssertFalse(player.isSeeking, "\(name) seek @ \(target) timed out")
                XCTAssertGreaterThan(player.bufferedDuration, 0.02, "\(name) no PCM buffered after seek @ \(target)")
                XCTAssertLessThan(elapsedMs, 500, "\(name) seek @ \(target) took \(elapsedMs)ms")

                // Verify renderExternal produces non-zero audio frames and advances progress near target.
                let pcm = AVAudioPCMBuffer(pcmFormat: player.renderAudioFormat, frameCapacity: 1024)!
                pcm.frameLength = 1024
                let status = player.renderExternal(inNumberFrames: 1024, ioData: pcm.mutableAudioBufferList)
                XCTAssertEqual(status, noErr)
                XCTAssertEqual(player.progress, target, accuracy: 0.15, "\(name) progress after seek @ \(target)")
            }
            XCTAssertEqual(server.requestCount, requestsBeforeSeek, "\(name) cached seeks must not hit network")
        }
    }

    private static func makeLargeHeaderSeektableLessFLAC(from baseFLAC: Data, extraMetadataBytes: Int = 512 * 1024) -> Data {
        precondition(baseFLAC.count > 42 && baseFLAC.starts(with: Data("fLaC".utf8)))
        precondition(extraMetadataBytes > 0 && extraMetadataBytes < 0x00FF_FFFF)
        var result = Data(capacity: baseFLAC.count + 4 + extraMetadataBytes)
        var headerPrefix = Data(baseFLAC.prefix(42))
        let streamInfoWasLast = (headerPrefix[4] & 0x80) != 0
        headerPrefix[4] &= 0x7F
        result.append(headerPrefix)
        let paddingHeader: [UInt8] = [
            (streamInfoWasLast ? 0x80 : 0x00) | 0x01,
            UInt8((extraMetadataBytes >> 16) & 0xFF),
            UInt8((extraMetadataBytes >> 8) & 0xFF),
            UInt8(extraMetadataBytes & 0xFF),
        ]
        result.append(contentsOf: paddingHeader)
        result.append(Data(count: extraMetadataBytes))
        result.append(baseFLAC.dropFirst(42))
        return result
    }

    func testLargeUncachedFLACImmediateSeekDuringAndRightAfterOpen() throws {
        // Synthesize an ~840 KiB seektable-less lossless FLAC from the 6.0s fixture with a 512 KiB
        // metadata block so mid-track targets (3.6s / 4.4s) lie well inside uncached byte offsets.
        let fixtureFlac = Self.fixturesDir.appendingPathComponent("audio.flac")
        let flacData = Self.makeLargeHeaderSeektableLessFLAC(from: try Data(contentsOf: fixtureFlac))

        // Throttled server: 80ms latency per HTTP request + 32 KiB chunks every 25ms.
        let server = try LocalRangeHTTPServer(data: flacData, latencyMs: 80, bytesPerChunk: 32 * 1024, chunkDelayMs: 25)
        defer { server.stop() }

        // Case 1: Seek immediately (10ms) to mid-track (3.6s < 6.0s duration) while ff_audio_open is still in progress!
        do {
            let player = FFmpegStreamPlayer(bufferSizeInSeconds: 6, startupBufferSeconds: 0.1)
            defer { player.stop() }
            let box = TestStateBox()
            player.onError = { err in box.error = err }

            let target = 3.6
            player.play(url: server.url, initialPosition: 0, startPlaying: true, cacheConfig: .init(prefetchFullTrack: true, expectedByteCount: Int64(flacData.count)))
            Thread.sleep(forTimeInterval: 0.01)
            player.seek(to: target, resumeAfterSeek: true)

            let deadline = Date().addingTimeInterval(6.0)
            while (player.isSeeking || player.state != .playing || player.bufferedDuration < 0.05) && box.error == nil && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            XCTAssertNil(box.error, "Immediate seek during open must not fail with error: \(String(describing: box.error))")
            XCTAssertFalse(player.isSeeking, "Immediate seek during open hung in isSeeking")
            XCTAssertEqual(player.state, .playing, "Player must transition to .playing even before renderExternal is called")
            XCTAssertGreaterThan(player.duration, 5.5)
            XCTAssertGreaterThanOrEqual(player.bufferedDuration, 0.05, "Seek must decode non-empty PCM frames")
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: player.renderAudioFormat, frameCapacity: 1024))
            pcm.frameLength = 1024
            XCTAssertEqual(player.renderExternal(inNumberFrames: 1024, ioData: pcm.mutableAudioBufferList), noErr)
            XCTAssertEqual(player.progress, target, accuracy: 0.35)
        }

        // Case 2: Start playing, wait for initial frames, then immediately seek forward to uncached mid-track region (4.4s).
        do {
            let player = FFmpegStreamPlayer(bufferSizeInSeconds: 6, startupBufferSeconds: 0.1)
            defer { player.stop() }
            let box = TestStateBox()
            player.onError = { err in box.error = err }

            player.play(url: server.url, initialPosition: 0, startPlaying: true, cacheConfig: .init(prefetchFullTrack: true, expectedByteCount: Int64(flacData.count)))
            let openDeadline = Date().addingTimeInterval(5.0)
            while player.bufferedDuration < 0.1 && box.error == nil && Date() < openDeadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            XCTAssertNil(box.error)

            let target = 4.4
            let seekStart = ProcessInfo.processInfo.systemUptime
            player.seek(to: target, resumeAfterSeek: true)
            let seekDeadline = Date().addingTimeInterval(6.0)
            while (player.isSeeking || player.state != .playing || player.bufferedDuration < 0.05) && box.error == nil && Date() < seekDeadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            let seekMs = (ProcessInfo.processInfo.systemUptime - seekStart) * 1000
            XCTAssertNil(box.error, "Seek right after open failed: \(String(describing: box.error))")
            XCTAssertFalse(player.isSeeking, "Seek right after open hung")
            XCTAssertEqual(player.state, .playing, "Player stuck in \(player.state) after seek")
            XCTAssertGreaterThanOrEqual(player.bufferedDuration, 0.05, "Seek right after open must decode non-empty PCM frames")
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: player.renderAudioFormat, frameCapacity: 1024))
            pcm.frameLength = 1024
            XCTAssertEqual(player.renderExternal(inNumberFrames: 1024, ioData: pcm.mutableAudioBufferList), noErr)
            XCTAssertEqual(player.progress, target, accuracy: 0.35)
            XCTAssertLessThan(seekMs, 3000, "Seek took too long: \(seekMs)ms")
        }
    }

    func testReplayFromEOFAndPausedSeekToEOFStayCleanOnSamePlayer() throws {
        let fileURL = Self.fixturesDir.appendingPathComponent("cbr.mp3")
        let data = try Data(contentsOf: fileURL)
        let server = try LocalRangeHTTPServer(data: data)
        defer { server.stop() }

        let player = FFmpegStreamPlayer(bufferSizeInSeconds: 4, startupBufferSeconds: 0.1)
        defer { player.stop() }
        let box = TestStateBox()
        player.onError = { err in box.error = err }

        // 1. Start playing, wait until opened and decoded near EOF, then seek to EOF while paused.
        player.play(url: server.url, initialPosition: 0, startPlaying: false)
        let openDeadline = Date().addingTimeInterval(4.0)
        while (player.duration <= 0 || player.state == .buffering) && box.error == nil && Date() < openDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertNil(box.error)
        XCTAssertEqual(player.state, .paused)

        // Seek to EOF while paused: must transition cleanly to .paused (not stay stuck in .buffering).
        player.seek(to: player.duration + 1.0, resumeAfterSeek: false)
        let eofDeadline = Date().addingTimeInterval(4.0)
        while (player.isSeeking || player.state == .buffering) && box.error == nil && Date() < eofDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertNil(box.error)
        XCTAssertFalse(player.isSeeking)
        XCTAssertEqual(player.state, .paused, "Paused seek to EOF must not stay stuck in buffering")

        // 2. Immediately restart playback with a non-zero initialPosition on the SAME player while
        // the prior decode thread is parked in its EOF loop; old session must not steal seek or report error.
        let replayTarget = max(0.5, player.duration * 0.4)
        player.play(url: server.url, initialPosition: replayTarget, startPlaying: true)
        let replayDeadline = Date().addingTimeInterval(4.0)
        while (player.isSeeking || player.state != .playing) && box.error == nil && Date() < replayDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertNil(box.error, "Restarting play() on same FFmpegStreamPlayer must not fail from prior thread")
        XCTAssertEqual(player.state, .playing)
        XCTAssertEqual(player.progress, replayTarget, accuracy: 0.2)
    }

    func testConcurrentCallbackMutationDuringDecodeAndReentrantClear() throws {
        let fileURL = Self.fixturesDir.appendingPathComponent("cbr.mp3")
        let data = try Data(contentsOf: fileURL)
        let server = try LocalRangeHTTPServer(data: data)
        defer { server.stop() }

        let player = FFmpegStreamPlayer(bufferSizeInSeconds: 4, startupBufferSeconds: 0.1)
        defer { player.stop() }

        // 1. Reentrancy: mutating callbacks and calling pause() synchronously inside onBufferedDurationChanged must not deadlock.
        let reentrantCleared = expectation(description: "reentrant callback clear completed without deadlock")
        let stateBox = TestStateBox()
        let lock = NSLock()
        player.onBufferedDurationChanged = { [weak player] duration in
            guard duration > 0 else { return }
            let shouldFire = lock.withLock { () -> Bool in
                guard !stateBox.fulfilledInitial else { return false }
                stateBox.fulfilledInitial = true
                return true
            }
            guard shouldFire else { return }
            player?.onBufferedDurationChanged = nil
            player?.pause()
            reentrantCleared.fulfill()
        }
        player.play(url: server.url, initialPosition: 0, startPlaying: false)
        wait(for: [reentrantCleared], timeout: 4.0)
        XCTAssertNil(player.onBufferedDurationChanged)

        // 2. Concurrent reads/writes of all four callbacks from multiple threads while decoding and stopping.
        player.play(url: server.url, initialPosition: 0, startPlaying: true)
        let group = DispatchGroup()
        let writerQueues = (0..<4).map { DispatchQueue(label: "test.callback.writer.\($0)") }
        for queue in writerQueues {
            group.enter()
            queue.async {
                for i in 0..<250 {
                    let token = SendableHeapToken()
                    if i.isMultiple(of: 2) {
                        player.onStateChanged = { _ in _ = token }
                        player.onFinished = { _ in _ = token }
                        player.onError = { _ in _ = token }
                        player.onBufferedDurationChanged = { _ in _ = token }
                    } else {
                        player.onStateChanged = nil
                        player.onFinished = nil
                        player.onError = nil
                        player.onBufferedDurationChanged = nil
                    }
                    _ = player.onStateChanged
                    _ = player.onFinished
                    _ = player.onError
                    _ = player.onBufferedDurationChanged
                }
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 5.0), .success, "Concurrent callback mutations timed out")
        player.onStateChanged = nil
        player.onFinished = nil
        player.onError = nil
        player.onBufferedDurationChanged = nil
        player.stop()
    }

    func testAtomicGateUpdateAndReachedClearSemantics() {
        let gate = FFAtomicRenderGate()
        gate.activate(startHostTime: 1_000)
        XCTAssertEqual(gate.load().startHostTime, 1_000)

        gate.updateStartHostTimeIfPending(1_050)
        XCTAssertEqual(gate.load().startHostTime, 1_050)

        // Slice ending before target must NOT clear target.
        gate.clearStartHostTimeIfReached(1_049)
        XCTAssertEqual(gate.load().startHostTime, 1_050)

        // Slice reaching target clears target to 0.
        gate.clearStartHostTimeIfReached(1_100)
        XCTAssertEqual(gate.load().startHostTime, 0)

        // Once cleared to 0 (already rendering), refining must NEVER re-gate.
        gate.updateStartHostTimeIfPending(2_000)
        XCTAssertEqual(gate.load().startHostTime, 0)
    }

    func testGaplessSampleAccurateSineContinuityAcrossStreamBoundary() throws {
        let sampleRate = Int(FFmpegStreamPlayer.defaultSampleRate)
        let track1Frames = 24_325 // intentionally unaligned to 512-frame slices (24325 % 512 == 261)
        let track2Frames = 24_000
        let freq = 440.0

        func idealSample(_ index: Int) -> Float {
            Float(0.6 * sin(2.0 * Double.pi * freq * Double(index) / Double(sampleRate)))
        }

        func makePCM16StereoWAV(startFrame: Int, frameCount: Int) -> Data {
            let channels = 2
            let bitsPerSample = 16
            let dataSize = frameCount * channels * (bitsPerSample / 8)
            var data = Data(capacity: 44 + dataSize)
            func appendASCII(_ s: String) { data.append(contentsOf: s.utf8) }
            func appendLE32(_ v: UInt32) { var le = v.littleEndian; data.append(Data(bytes: &le, count: 4)) }
            func appendLE16(_ v: UInt16) { var le = v.littleEndian; data.append(Data(bytes: &le, count: 2)) }

            appendASCII("RIFF")
            appendLE32(UInt32(36 + dataSize))
            appendASCII("WAVE")
            appendASCII("fmt ")
            appendLE32(16)
            appendLE16(1) // PCM
            appendLE16(UInt16(channels))
            appendLE32(UInt32(sampleRate))
            appendLE32(UInt32(sampleRate * channels * (bitsPerSample / 8)))
            appendLE16(UInt16(channels * (bitsPerSample / 8)))
            appendLE16(UInt16(bitsPerSample))
            appendASCII("data")
            appendLE32(UInt32(dataSize))

            for i in 0..<frameCount {
                let s = max(-1.0, min(1.0, idealSample(startFrame + i)))
                var q = Int16((s * 32767.0).rounded()).littleEndian
                withUnsafeBytes(of: &q) { bytes in
                    data.append(contentsOf: bytes)
                    data.append(contentsOf: bytes)
                }
            }
            return data
        }

        let server1 = try LocalRangeHTTPServer(data: makePCM16StereoWAV(startFrame: 0, frameCount: track1Frames))
        let server2 = try LocalRangeHTTPServer(data: makePCM16StereoWAV(startFrame: track1Frames, frameCount: track2Frames))
        defer { server1.stop(); server2.stop() }

        let player1 = FFmpegStreamPlayer(bufferSizeInSeconds: 4, startupBufferSeconds: 0.1)
        let player2 = FFmpegStreamPlayer(bufferSizeInSeconds: 4, startupBufferSeconds: 0.1)
        defer { player1.stop(); player2.stop() }
        XCTAssertEqual(player1.sampleRate, 48_000)
        XCTAssertEqual(player1.renderAudioFormat.sampleRate, 48_000)
        XCTAssertEqual(player2.renderAudioFormat.sampleRate, 48_000)

        player1.play(url: server1.url, initialPosition: 0, startPlaying: true)
        player2.play(url: server2.url, initialPosition: 0, startPlaying: false)

        let readyDeadline = Date().addingTimeInterval(5.0)
        while (!player1.hasReachedEOF || player2.bufferedDuration < 0.25) && Date() < readyDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertTrue(player1.hasReachedEOF, "Track 1 should reach EOF in ring buffer")
        XCTAssertGreaterThanOrEqual(player2.bufferedDuration, 0.25, "Track 2 should preload standby PCM")

        let hostTicksPerSecond = 1_000_000_000.0
        let sliceFrames = 512
        let format = player1.renderAudioFormat
        let buf1 = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sliceFrames))!
        let buf2 = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sliceFrames))!
        buf1.frameLength = AVAudioFrameCount(sliceFrames)
        buf2.frameLength = AVAudioFrameCount(sliceFrames)

        let gate2 = FFAtomicRenderGate()
        var gate2Armed = false
        var summedLeft: [Float] = []
        summedLeft.reserveCapacity(track1Frames + 4096)

        var currentHostTime: UInt64 = 10_000_000_000
        let totalSlices = (track1Frames + 2048) / sliceFrames + 1
        for _ in 0..<totalSlices {
            let status1 = player1.renderExternal(
                inNumberFrames: UInt32(sliceFrames),
                ioData: buf1.mutableAudioBufferList,
                sliceStartHostTime: currentHostTime,
                hostTicksPerSecond: hostTicksPerSecond
            )
            XCTAssertEqual(status1, noErr)

            if let exactEnd = player1.exactEndHostTime {
                if !gate2Armed {
                    gate2.activate(startHostTime: exactEnd)
                    player2.resume()
                    gate2Armed = true
                } else {
                    gate2.updateStartHostTimeIfPending(exactEnd)
                }
            }

            // Simulate StreamRenderGate for Track 2 at the exact same sliceStartHostTime
            let p2Out = buf2.mutableAudioBufferList.pointee.mBuffers.mData!.assumingMemoryBound(to: Float.self)
            memset(p2Out, 0, sliceFrames * 2 * MemoryLayout<Float>.size)
            let (active2, targetHostTime) = gate2.load()
            if active2 {
                let sliceDuration = UInt64((Double(sliceFrames) / Double(sampleRate) * hostTicksPerSecond).rounded())
                var skipFrames = 0
                var shouldRender = true
                if targetHostTime > 0 {
                    if currentHostTime &+ sliceDuration <= targetHostTime {
                        shouldRender = false
                    } else {
                        gate2.clearStartHostTimeIfReached(currentHostTime &+ sliceDuration)
                        if currentHostTime < targetHostTime {
                            let delaySeconds = Double(targetHostTime - currentHostTime) / hostTicksPerSecond
                            skipFrames = min(sliceFrames, Int((delaySeconds * Double(sampleRate)).rounded()))
                        }
                    }
                }
                let renderFrames = sliceFrames - skipFrames
                if shouldRender, renderFrames > 0 {
                    if skipFrames == 0 {
                        _ = player2.renderExternal(
                            inNumberFrames: UInt32(sliceFrames),
                            ioData: buf2.mutableAudioBufferList,
                            sliceStartHostTime: currentHostTime,
                            hostTicksPerSecond: hostTicksPerSecond
                        )
                    } else {
                        let tmp = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(renderFrames))!
                        tmp.frameLength = AVAudioFrameCount(renderFrames)
                        _ = player2.renderExternal(
                            inNumberFrames: UInt32(renderFrames),
                            ioData: tmp.mutableAudioBufferList,
                            sliceStartHostTime: currentHostTime &+ UInt64((Double(skipFrames) / Double(sampleRate) * hostTicksPerSecond).rounded()),
                            hostTicksPerSecond: hostTicksPerSecond
                        )
                        let src = tmp.mutableAudioBufferList.pointee.mBuffers.mData!.assumingMemoryBound(to: Float.self)
                        memcpy(p2Out + skipFrames * 2, src, renderFrames * 2 * MemoryLayout<Float>.size)
                    }
                }
            }

            let p1Out = buf1.mutableAudioBufferList.pointee.mBuffers.mData!.assumingMemoryBound(to: Float.self)
            for i in 0..<sliceFrames {
                summedLeft.append(p1Out[i * 2] + p2Out[i * 2])
            }
            currentHostTime &+= UInt64((Double(sliceFrames) / Double(sampleRate) * hostTicksPerSecond).rounded())
        }

        XCTAssertTrue(gate2Armed, "Track 2 gate should have been armed from Track 1 exactEndHostTime")
        for idx in (track1Frames - 128)..<(track1Frames + 128) {
            XCTAssertEqual(
                summedLeft[idx],
                idealSample(idx),
                accuracy: 0.002,
                "Waveform discontinuity at sample \(idx) (boundary=\(track1Frames))"
            )
        }
    }

    func testCellularBoundedChunkForwardSeekBeyondFirstChunkWithoutFalseEOFOrRetry() throws {
        // 2.5 MiB payload exceeds the 1.5 MiB cellular bounded Range chunk size (1_536 * 1024).
        let payloadSize = 2_560 * 1024
        var payload = Data(count: payloadSize)
        payload.withUnsafeMutableBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for i in 0..<payloadSize {
                ptr[i] = UInt8((i ^ (i >> 10)) & 0xFF)
            }
        }

        func readBytes(from source: ChunkedHTTPMediaSource, count: Int) -> Data {
            var out = Data()
            out.reserveCapacity(count)
            var scratch = [UInt8](repeating: 0, count: min(count, 16 * 1024))
            while out.count < count {
                let remaining = count - out.count
                let n = scratch.withUnsafeMutableBufferPointer { buf in
                    source.read(into: buf.baseAddress!, maxBytes: min(remaining, buf.count))
                }
                if n <= 0 { break }
                out.append(contentsOf: scratch[0..<Int(n)])
            }
            return out
        }

        func waitForCompletedRequests(_ server: LocalRangeHTTPServer, atLeast expected: Int) {
            let deadline = Date().addingTimeInterval(3.0)
            while server.completedRequestCount < expected && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.005)
            }
            // Give URLSession's delegate queue a moment to deliver didCompleteWithError(nil)
            // so activeTask == nil && activeTaskEnded == true before the forward seek.
            Thread.sleep(forTimeInterval: 0.05)
        }

        // Case 1: Unknown total length ("Content-Range: bytes start-end/*") — previously returned 0 (false EOF).
        do {
            let server = try LocalRangeHTTPServer(data: payload, omitTotalLength: true)
            defer { server.stop() }

            let source = ChunkedHTTPMediaSource(
                url: server.url,
                cacheConfig: .init(prefetchFullTrack: false)
            )
            defer { source.close() }

            let head = readBytes(from: source, count: 4096)
            XCTAssertEqual(head, payload.prefix(4096))
            waitForCompletedRequests(server, atLeast: 1)
            XCTAssertEqual(server.requestCount, 1)

            let seekTarget: Int64 = 1_800 * 1024 // Beyond 1.5 MiB first bounded chunk
            XCTAssertEqual(source.seek(offset: seekTarget, whence: SEEK_SET), seekTarget)

            let tailSlice = readBytes(from: source, count: 8192)
            XCTAssertEqual(tailSlice.count, 8192, "Forward seek past completed 1.5MB chunk must not return premature EOF")
            XCTAssertEqual(tailSlice, payload[Int(seekTarget)..<(Int(seekTarget) + 8192)])
            XCTAssertEqual(server.requestCount, 2, "Forward seek must trigger exactly one new bounded Range request without retries")
        }

        // Case 2: Known total length — seeking to exact boundary (1.5 MiB) must not retry/backoff or truncate totalLength.
        do {
            let server = try LocalRangeHTTPServer(data: payload, omitTotalLength: false)
            defer { server.stop() }

            let source = ChunkedHTTPMediaSource(
                url: server.url,
                cacheConfig: .init(prefetchFullTrack: false, expectedByteCount: Int64(payload.count))
            )
            defer { source.close() }

            let head = readBytes(from: source, count: 4096)
            XCTAssertEqual(head, payload.prefix(4096))
            waitForCompletedRequests(server, atLeast: 1)
            XCTAssertEqual(server.requestCount, 1)

            let exactBoundary: Int64 = 1_536 * 1024 // activeTaskEnd + 1
            XCTAssertEqual(source.seek(offset: exactBoundary, whence: SEEK_SET), exactBoundary)

            let boundarySlice = readBytes(from: source, count: 8192)
            XCTAssertEqual(boundarySlice.count, 8192)
            XCTAssertEqual(boundarySlice, payload[Int(exactBoundary)..<(Int(exactBoundary) + 8192)])
            XCTAssertEqual(server.requestCount, 2)
            XCTAssertEqual(source.seek(offset: 0, whence: SEEK_END), Int64(payload.count), "totalLength must not be truncated")
        }
    }

    func testFourChannelSingAlongMixesAccompanimentAndVocalChannels() throws {
        let sampleRate: UInt32 = 44_100
        let channels: UInt16 = 4
        let frames = Int(sampleRate) * 2
        let wavURL = URL.temporaryDirectory.appendingPathComponent("SingAlong4Ch-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: wavURL) }

        var wav = Data()
        let byteRate = sampleRate * UInt32(channels) * 4
        let blockAlign = channels * 4
        let dataBytes = UInt32(frames * Int(blockAlign))
        wav.append(Data("RIFF".utf8))
        var chunkSize = UInt32(36 + dataBytes).littleEndian
        wav.append(Data(bytes: &chunkSize, count: 4))
        wav.append(Data("WAVEfmt ".utf8))
        var fmtSize = UInt32(16).littleEndian
        wav.append(Data(bytes: &fmtSize, count: 4))
        var audioFormat = UInt16(3).littleEndian // IEEE float
        wav.append(Data(bytes: &audioFormat, count: 2))
        var ch = channels.littleEndian
        wav.append(Data(bytes: &ch, count: 2))
        var sr = sampleRate.littleEndian
        wav.append(Data(bytes: &sr, count: 4))
        var br = byteRate.littleEndian
        wav.append(Data(bytes: &br, count: 4))
        var ba = blockAlign.littleEndian
        wav.append(Data(bytes: &ba, count: 2))
        var bps = UInt16(32).littleEndian
        wav.append(Data(bytes: &bps, count: 2))
        wav.append(Data("data".utf8))
        var ds = dataBytes.littleEndian
        wav.append(Data(bytes: &ds, count: 4))

        var samples = [Float]()
        samples.reserveCapacity(frames * 4)
        for _ in 0..<frames {
            samples.append(0.5)   // accL
            samples.append(0.5)   // accR
            samples.append(0.25)  // vocL
            samples.append(0.25)  // vocR
        }
        samples.withUnsafeBufferPointer { ptr in
            wav.append(UnsafeBufferPointer(
                start: UnsafeRawPointer(ptr.baseAddress!).assumingMemoryBound(to: UInt8.self),
                count: ptr.count * MemoryLayout<Float>.size
            ))
        }
        try wav.write(to: wavURL)

        let player = FFmpegStreamPlayer(
            bufferSizeInSeconds: 4,
            startupBufferSeconds: 0.1,
            channelMixMode: .fourChannelSingAlong(initialVocalLevel: 0.0)
        )
        defer { player.stop() }
        XCTAssertEqual(player.sampleRate, 48_000)
        XCTAssertEqual(player.renderAudioFormat.sampleRate, 48_000)
        XCTAssertEqual(player.renderAudioFormat.channelCount, 2)

        player.play(url: wavURL, initialPosition: 0, startPlaying: true)
        let waitForBuffer: (Double) -> Void = { minSeconds in
            let deadline = Date().addingTimeInterval(3.0)
            while (player.isSeeking || player.bufferedDuration < minSeconds) && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
        waitForBuffer(0.25)
        XCTAssertGreaterThan(player.duration, 1.5)
        XCTAssertGreaterThanOrEqual(player.bufferedDuration, 0.25)

        func renderTailPair(frames: AVAudioFrameCount) -> (Float, Float) {
            let pcm = AVAudioPCMBuffer(pcmFormat: player.renderAudioFormat, frameCapacity: frames)!
            pcm.frameLength = frames
            let status = player.renderExternal(inNumberFrames: frames, ioData: pcm.mutableAudioBufferList)
            XCTAssertEqual(status, noErr)
            let ptr = pcm.audioBufferList.pointee.mBuffers.mData!.assumingMemoryBound(to: Float.self)
            let last = (Int(frames) - 1) * 2
            return (ptr[last], ptr[last + 1])
        }

        // Initial 0.0 vocal level -> accompaniment only (0.5, 0.5)
        let (l0, r0) = renderTailPair(frames: 4096)
        XCTAssertEqual(l0, 0.5, accuracy: 0.001)
        XCTAssertEqual(r0, 0.5, accuracy: 0.001)

        // 0.4 vocal level -> 0.5 + 0.4 * 0.25 = 0.6
        player.vocalVolume = 0.4
        let (l4, r4) = renderTailPair(frames: 4096)
        XCTAssertEqual(l4, 0.6, accuracy: 0.001)
        XCTAssertEqual(r4, 0.6, accuracy: 0.001)

        // 1.0 vocal level -> 0.5 + 1.0 * 0.25 = 0.75
        player.vocalVolume = 1.0
        let (l1, r1) = renderTailPair(frames: 4096)
        XCTAssertEqual(l1, 0.75, accuracy: 0.001)
        XCTAssertEqual(r1, 0.75, accuracy: 0.001)

        // Seek stability on local file:// 4ch source
        player.seek(to: 0.5, resumeAfterSeek: true)
        waitForBuffer(0.15)
        XCTAssertFalse(player.isSeeking)
        let (ls, rs) = renderTailPair(frames: 4096)
        XCTAssertEqual(ls, 0.75, accuracy: 0.001)
        XCTAssertEqual(rs, 0.75, accuracy: 0.001)
        XCTAssertEqual(player.progress, 0.5, accuracy: 0.2)
    }

    func testFLACWithTrailingTagsPaddingOrCorruptFrameFinishesCleanlyWithoutError() throws {
        let baseFLAC = try Data(contentsOf: Self.fixturesDir.appendingPathComponent("audio.flac"))

        var id3v1 = Data("TAG".utf8)
        id3v1.append(Data(repeating: UInt8(ascii: "X"), count: 125))

        var apeTail = Data("APETAGEX".utf8)
        apeTail.append(Data((0..<248).map { UInt8(($0 * 31 + 7) & 0xFF) }))

        var corruptMidFLAC = baseFLAC
        let midStart = corruptMidFLAC.count / 2
        for i in 0..<64 where midStart + i < corruptMidFLAC.count {
            corruptMidFLAC[midStart + i] ^= 0xFF
        }

        let cases: [(name: String, data: Data, startAt: Double, minRenderedSeconds: Double)] = [
            ("FLAC + trailing ID3v1", baseFLAC + id3v1, 0, 5.8),
            ("FLAC + trailing ID3v1 seek near EOF", baseFLAC + id3v1, 4.5, 1.2),
            ("FLAC + trailing APEv2/junk", baseFLAC + apeTail, 0, 5.8),
            ("FLAC + trailing zero padding", baseFLAC + Data(count: 4096), 0, 5.8),
            ("FLAC with corrupt mid-stream frame", corruptMidFLAC, 0, 5.0),
        ]

        for testCase in cases {
            let server = try LocalRangeHTTPServer(data: testCase.data)
            defer { server.stop() }

            let player = FFmpegStreamPlayer(bufferSizeInSeconds: 8, startupBufferSeconds: 0.1)
            defer { player.stop() }

            let box = TestStateBox()
            let finishedExp = expectation(description: "\(testCase.name) finishes cleanly")
            player.onError = { err in box.error = err }
            player.onFinished = { _ in finishedExp.fulfill() }

            player.play(
                url: server.url,
                initialPosition: testCase.startAt,
                startPlaying: true,
                cacheConfig: .init(prefetchFullTrack: false, expectedByteCount: Int64(testCase.data.count))
            )

            let eofDeadline = Date().addingTimeInterval(5.0)
            while !player.hasReachedEOF && box.error == nil && Date() < eofDeadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            XCTAssertNil(box.error, "\(testCase.name) unexpectedly failed: \(String(describing: box.error))")
            XCTAssertTrue(player.hasReachedEOF, "\(testCase.name) should decode to clean EOF")

            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: player.renderAudioFormat, frameCapacity: 2048))
            pcm.frameLength = 2048
            var renderedFrames = 0
            for _ in 0..<250 {
                if player.state == .stopped { break }
                let before = player.bufferedDuration
                XCTAssertEqual(player.renderExternal(inNumberFrames: 2048, ioData: pcm.mutableAudioBufferList), noErr)
                if before > 0 { renderedFrames += 2048 }
            }
            wait(for: [finishedExp], timeout: 3.0)
            XCTAssertNil(box.error, "\(testCase.name) reported error while draining")
            XCTAssertEqual(player.renderAudioFormat.sampleRate, 48_000)
            XCTAssertGreaterThan(Double(renderedFrames) / player.renderAudioFormat.sampleRate, testCase.minRenderedSeconds, "\(testCase.name) rendered too little audio")
        }
    }

    func testMidStreamHTTPErrorDrainsBufferedPCMBeforeReportingError() throws {
        // Build an ~11s PCM16 stereo WAV (~1.94 MB, exceeding the 1.5 MB cellular chunk boundary).
        let sampleRate = 44_100
        let totalFrames = sampleRate * 11
        let dataSize = totalFrames * 4
        var wav = Data(capacity: 44 + dataSize)
        func appendLE32(_ v: UInt32) { var le = v.littleEndian; wav.append(Data(bytes: &le, count: 4)) }
        func appendLE16(_ v: UInt16) { var le = v.littleEndian; wav.append(Data(bytes: &le, count: 2)) }
        wav.append(contentsOf: "RIFF".utf8); appendLE32(UInt32(36 + dataSize))
        wav.append(contentsOf: "WAVEfmt ".utf8); appendLE32(16); appendLE16(1); appendLE16(2)
        appendLE32(UInt32(sampleRate)); appendLE32(UInt32(sampleRate * 4)); appendLE16(4); appendLE16(16)
        wav.append(contentsOf: "data".utf8); appendLE32(UInt32(dataSize))
        wav.append(Data(repeating: 0x11, count: dataSize))

        let firstChunkLimit = 1_536 * 1024
        let server = try LocalRangeHTTPServer(data: wav, overrideBehavior: { _, start in
            start >= firstChunkLimit ? .status(403) : .normal
        })
        defer { server.stop() }

        let player = FFmpegStreamPlayer(bufferSizeInSeconds: 4, startupBufferSeconds: 0.1)
        defer { player.stop() }

        let box = TestStateBox()
        let errorExp = expectation(description: "Error reported after draining buffered PCM")
        player.onError = { err in
            box.error = err
            errorExp.fulfill()
        }

        player.play(
            url: server.url,
            initialPosition: 0,
            startPlaying: true,
            cacheConfig: .init(prefetchFullTrack: false, expectedByteCount: Int64(wav.count))
        )

        let readyDeadline = Date().addingTimeInterval(4.0)
        while (player.state != .playing || player.bufferedDuration < 1.5) && box.error == nil && Date() < readyDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertEqual(player.state, .playing)
        XCTAssertNil(box.error)

        let outputRate = player.renderAudioFormat.sampleRate
        XCTAssertEqual(outputRate, 48_000)
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: player.renderAudioFormat, frameCapacity: 4096))
        pcm.frameLength = 4096
        var renderedFrames = 0
        var saw403WhileStillPlaying = false
        for _ in 0..<250 {
            if box.error != nil { break }
            let before = player.bufferedDuration
            XCTAssertEqual(player.renderExternal(inNumberFrames: 4096, ioData: pcm.mutableAudioBufferList), noErr)
            if before > 0 { renderedFrames += 4096 }
            if server.requestCount >= 2 && before > 0.5 && box.error == nil {
                if !saw403WhileStillPlaying && server.completedRequestCount >= 2 && Double(renderedFrames) / outputRate > 7.0 {
                    Thread.sleep(forTimeInterval: 0.07)
                    saw403WhileStillPlaying = true
                    player.pause()
                    // Remain paused beyond the decoder's 350 ms stall limit.
                    Thread.sleep(forTimeInterval: 0.5)
                    XCTAssertEqual(player.state, .paused)
                    XCTAssertNil(box.error)
                    player.resume()
                }
            }
            Thread.sleep(forTimeInterval: 0.005)
        }

        wait(for: [errorExp], timeout: 3.0)
        XCTAssertNotNil(box.error)
        XCTAssertTrue(saw403WhileStillPlaying, "Mid-stream HTTP error must wait for buffered PCM to drain instead of cutting off immediately")
        XCTAssertGreaterThan(Double(renderedFrames) / outputRate, 7.5, "All ~8.7s of the first valid chunk must play before erroring")
    }

    func testTruncatedFLACCannotFinishAsACompleteTrack() throws {
        let data = try Data(contentsOf: Self.fixturesDir.appendingPathComponent("audio.flac"))
        let server = try LocalRangeHTTPServer(data: data.prefix(data.count / 2))
        defer { server.stop() }
        let player = FFmpegStreamPlayer(bufferSizeInSeconds: 8, startupBufferSeconds: 0.1)
        defer { player.stop() }
        let failed = expectation(description: "Incomplete FLAC reports a decode failure")
        player.onError = { _ in failed.fulfill() }
        player.play(url: server.url, initialPosition: 0, startPlaying: true,
                    cacheConfig: .init(prefetchFullTrack: false))
        wait(for: [failed], timeout: 3)
        XCTAssertFalse(player.hasReachedEOF)
    }

    func testShortNonRangeBodyCannotReplaceKnownLength() throws {
        let data = Data(repeating: 1, count: 65536)
        let server = try LocalRangeHTTPServer(data: data, overrideBehavior: { _, _ in .shortBody })
        defer { server.stop() }
        let source = ChunkedHTTPMediaSource(url: server.url,
            cacheConfig: .init(prefetchFullTrack: false, expectedByteCount: Int64(data.count)))
        defer { source.close() }
        var byte: UInt8 = 0
        XCTAssertEqual(source.seek(offset: 32768, whence: SEEK_SET), 32768)
        XCTAssertEqual(source.read(into: &byte, maxBytes: 1), -1)
    }

    func testEmptyRangesBeforeKnownEndAreNotEOF() throws {
        let data = Data(repeating: 1, count: 65536)
        let server = try LocalRangeHTTPServer(data: data, overrideBehavior: { _, _ in .emptyRange })
        defer { server.stop() }
        let source = ChunkedHTTPMediaSource(url: server.url,
            cacheConfig: .init(prefetchFullTrack: false, expectedByteCount: Int64(data.count)))
        defer { source.close() }
        XCTAssertEqual(source.seek(offset: 4096, whence: SEEK_SET), 4096)
        var byte: UInt8 = 0
        XCTAssertEqual(source.read(into: &byte, maxBytes: 1), -1)
    }

    func testUserSeekCanReconnectAfterExhaustedNetworkRetries() throws {
        let data = Data(repeating: 42, count: 65536)
        let server = try LocalRangeHTTPServer(data: data, overrideBehavior: { _, start in
            start == 0 ? .dropConnection : .normal
        })
        defer { server.stop() }
        let source = ChunkedHTTPMediaSource(url: server.url,
            cacheConfig: .init(prefetchFullTrack: false, expectedByteCount: Int64(data.count)))
        defer { source.close() }
        var byte: UInt8 = 0
        XCTAssertEqual(source.read(into: &byte, maxBytes: 1), -1)
        source.interrupt(forEpoch: 1)
        source.clearInterrupt(epoch: 1)
        XCTAssertEqual(source.seek(offset: 4096, whence: SEEK_SET), 4096)
        XCTAssertEqual(source.read(into: &byte, maxBytes: 1), 1)
        XCTAssertEqual(byte, 42)
    }

    func testTransientCellularDropRecoversAcrossFourFailuresWithoutError() throws {
        // 2.5 MB payload spanning two 1.5 MB cellular chunks.
        let payloadSize = 2_560 * 1024
        let payload = Data((0..<payloadSize).map { UInt8($0 & 0xFF) })
        let firstChunkLimit = 1_536 * 1024
        let dropLock = NSLock()
        let droppedAttempts = TestCounterBox()

        let server = try LocalRangeHTTPServer(data: payload, overrideBehavior: { _, start in
            guard start >= firstChunkLimit else { return .normal }
            let attempt = dropLock.withLock { () -> Int in
                droppedAttempts.value += 1
                return droppedAttempts.value
            }
            return attempt <= 3 ? .dropConnection : .normal
        })
        defer { server.stop() }

        let source = ChunkedHTTPMediaSource(
            url: server.url,
            cacheConfig: .init(prefetchFullTrack: false, expectedByteCount: Int64(payload.count))
        )
        defer { source.close() }

        XCTAssertEqual(source.seek(offset: Int64(firstChunkLimit), whence: SEEK_SET), Int64(firstChunkLimit))
        var scratch = [UInt8](repeating: 0, count: 4096)
        let readCount = scratch.withUnsafeMutableBufferPointer { buf in
            source.read(into: buf.baseAddress!, maxBytes: buf.count)
        }
        XCTAssertEqual(readCount, 4096, "ChunkedHTTPMediaSource must recover after 3 consecutive transient drops")
        XCTAssertEqual(Data(scratch), payload[firstChunkLimit..<(firstChunkLimit + 4096)])
    }

    // MARK: - 48 kHz Sample Rate Alignment & Edge-Case Tests

    private static func makeFloatWAV(
        sampleRate: UInt32,
        channels: UInt16,
        frameCount: Int,
        generator: (_ frame: Int, _ channel: Int) -> Float
    ) -> Data {
        let blockAlign = channels * 4
        let byteRate = sampleRate * UInt32(blockAlign)
        let dataBytes = UInt32(frameCount * Int(blockAlign))
        var wav = Data(capacity: 44 + Int(dataBytes))
        func appendLE32(_ v: UInt32) { var le = v.littleEndian; wav.append(Data(bytes: &le, count: 4)) }
        func appendLE16(_ v: UInt16) { var le = v.littleEndian; wav.append(Data(bytes: &le, count: 2)) }
        wav.append(contentsOf: "RIFF".utf8)
        appendLE32(36 + dataBytes)
        wav.append(contentsOf: "WAVEfmt ".utf8)
        appendLE32(16)
        appendLE16(3) // IEEE float
        appendLE16(channels)
        appendLE32(sampleRate)
        appendLE32(byteRate)
        appendLE16(blockAlign)
        appendLE16(32)
        wav.append(contentsOf: "data".utf8)
        appendLE32(dataBytes)

        var samples = [Float](repeating: 0, count: frameCount * Int(channels))
        for frame in 0..<frameCount {
            let base = frame * Int(channels)
            for ch in 0..<Int(channels) {
                samples[base + ch] = generator(frame, ch)
            }
        }
        samples.withUnsafeBufferPointer { ptr in
            wav.append(UnsafeBufferPointer(
                start: UnsafeRawPointer(ptr.baseAddress!).assumingMemoryBound(to: UInt8.self),
                count: ptr.count * MemoryLayout<Float>.size
            ))
        }
        return wav
    }

    private static func goertzelMagnitude(samples: [Float], targetFrequency: Double, sampleRate: Double) -> Double {
        guard !samples.isEmpty else { return 0 }
        let omega = 2.0 * Double.pi * targetFrequency / sampleRate
        let coeff = 2.0 * cos(omega)
        var q0 = 0.0
        var q1 = 0.0
        var q2 = 0.0
        for s in samples {
            q0 = coeff * q1 - q2 + Double(s)
            q2 = q1
            q1 = q0
        }
        let real = q1 - q2 * cos(omega)
        let imag = q2 * sin(omega)
        return 2.0 * hypot(real, imag) / Double(samples.count)
    }

    func testSampleRateDefaultParameterizationAndInvalidFallback() throws {
        let defaultPlayer = FFmpegStreamPlayer()
        defer { defaultPlayer.stop() }
        XCTAssertEqual(FFmpegStreamPlayer.defaultSampleRate, 48_000)
        XCTAssertEqual(defaultPlayer.sampleRate, 48_000)
        XCTAssertEqual(defaultPlayer.renderAudioFormat.sampleRate, 48_000)
        XCTAssertEqual(defaultPlayer.renderAudioFormat.channelCount, 2)

        for invalidRate in [0.0, -48_000.0, 1_000.0, 1_000_000.0, Double.nan, Double.infinity] {
            let player = FFmpegStreamPlayer(sampleRate: invalidRate)
            defer { player.stop() }
            XCTAssertEqual(player.sampleRate, 48_000, "Invalid rate \(invalidRate) must fall back to 48 kHz")
            XCTAssertEqual(player.renderAudioFormat.sampleRate, 48_000)
        }

        // Verify arbitrary valid output sample rates remain independently testable.
        let wavData = Self.makeFloatWAV(sampleRate: 48_000, channels: 2, frameCount: 48_000) { frame, _ in
            Float(0.5 * sin(2.0 * Double.pi * 1000.0 * Double(frame) / 48_000.0))
        }
        let wavURL = URL.temporaryDirectory.appendingPathComponent("ParamRate-\(UUID().uuidString).wav")
        try wavData.write(to: wavURL)
        defer { try? FileManager.default.removeItem(at: wavURL) }

        for configuredRate in [44_100.0, 48_000.0, 96_000.0] {
            let player = FFmpegStreamPlayer(bufferSizeInSeconds: 2, startupBufferSeconds: 0.05, sampleRate: configuredRate)
            defer { player.stop() }
            XCTAssertEqual(player.sampleRate, configuredRate)
            XCTAssertEqual(player.renderAudioFormat.sampleRate, configuredRate)

            let finishedExp = expectation(description: "Finished at \(configuredRate) Hz")
            player.onFinished = { _ in finishedExp.fulfill() }
            player.play(url: wavURL, initialPosition: 0, startPlaying: true)

            let eofDeadline = Date().addingTimeInterval(3.0)
            while !player.hasReachedEOF && Date() < eofDeadline {
                Thread.sleep(forTimeInterval: 0.005)
            }
            XCTAssertTrue(player.hasReachedEOF)
            XCTAssertEqual(player.bufferedDuration, 1.0, accuracy: 0.03)

            let chunkFrames: AVAudioFrameCount = 1024
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: player.renderAudioFormat, frameCapacity: chunkFrames))
            pcm.frameLength = chunkFrames
            var leftSamples: [Float] = []
            for _ in 0..<200 {
                if player.state == .stopped { break }
                XCTAssertEqual(player.renderExternal(inNumberFrames: chunkFrames, ioData: pcm.mutableAudioBufferList), noErr)
                let ptr = pcm.audioBufferList.pointee.mBuffers.mData!.assumingMemoryBound(to: Float.self)
                for i in 0..<Int(chunkFrames) {
                    leftSamples.append(ptr[i * 2])
                }
            }
            wait(for: [finishedExp], timeout: 3.0)

            let midWindow = Array(leftSamples.dropFirst(2048).prefix(4096))
            let mag1k = Self.goertzelMagnitude(samples: midWindow, targetFrequency: 1000.0, sampleRate: configuredRate)
            XCTAssertGreaterThan(mag1k, 0.4, "1 kHz tone must remain accurate at configured output rate \(configuredRate) Hz")
            XCTAssertEqual(player.progress, 1.0, accuracy: 0.05)
        }
    }

    func testCrossSampleRateResamplingTo48kHzPreservesFrequencyPTSAndSeek() throws {
        for inputRate: UInt32 in [44_100, 48_000, 96_000] {
            let durationSeconds = 2.5
            let frameCount = Int(Double(inputRate) * durationSeconds)
            let wavData = Self.makeFloatWAV(sampleRate: inputRate, channels: 2, frameCount: frameCount) { frame, _ in
                let t = Double(frame) / Double(inputRate)
                let base = 0.45 * sin(2.0 * Double.pi * 1000.0 * t)
                // For 96 kHz input, superimpose 22.2 kHz (above 44.1 kHz Nyquist 22.05 kHz, below 48 kHz Nyquist 24 kHz)
                // to verify the 44.1 kHz intermediate bottleneck is eliminated.
                let ultrasonic = inputRate == 96_000 ? 0.25 * sin(2.0 * Double.pi * 22_200.0 * t) : 0.0
                return Float(base + ultrasonic)
            }
            let server = try LocalRangeHTTPServer(data: wavData)
            defer { server.stop() }

            let player = FFmpegStreamPlayer(bufferSizeInSeconds: 4, startupBufferSeconds: 0.1)
            defer { player.stop() }
            XCTAssertEqual(player.sampleRate, 48_000)
            XCTAssertEqual(player.renderAudioFormat.sampleRate, 48_000)

            let box = TestStateBox()
            player.onError = { err in box.error = err }
            player.play(url: server.url, initialPosition: 0, startPlaying: true)

            let readyDeadline = Date().addingTimeInterval(4.0)
            while (player.state != .playing || player.bufferedDuration < 0.5) && box.error == nil && Date() < readyDeadline {
                Thread.sleep(forTimeInterval: 0.005)
            }
            XCTAssertNil(box.error)
            XCTAssertEqual(player.duration, durationSeconds, accuracy: 0.02)

            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: player.renderAudioFormat, frameCapacity: 4096))
            pcm.frameLength = 4096
            XCTAssertEqual(player.renderExternal(inNumberFrames: 4096, ioData: pcm.mutableAudioBufferList), noErr)
            let ptr = pcm.audioBufferList.pointee.mBuffers.mData!.assumingMemoryBound(to: Float.self)
            let left = (0..<4096).map { ptr[$0 * 2] }
            let analysisSlice = Array(left.dropFirst(256))

            let mag1k = Self.goertzelMagnitude(samples: analysisSlice, targetFrequency: 1000.0, sampleRate: 48_000)
            let magShifted = Self.goertzelMagnitude(samples: analysisSlice, targetFrequency: 1000.0 * 44_100.0 / 48_000.0, sampleRate: 48_000)
            XCTAssertGreaterThan(mag1k, 0.35, "Input \(inputRate) Hz must preserve 1 kHz frequency at 48 kHz output")
            XCTAssertLessThan(magShifted, 0.05, "Input \(inputRate) Hz must not suffer 44.1/48 pitch shift")

            if inputRate == 96_000 {
                let mag22200 = Self.goertzelMagnitude(samples: analysisSlice, targetFrequency: 22_200.0, sampleRate: 48_000)
                XCTAssertGreaterThan(mag22200, 0.15, "96 kHz -> 48 kHz must retain 22.2 kHz content above 44.1 kHz Nyquist")
            }

            // Seek to 1.25s and confirm PTS and rendered signal at 48 kHz.
            let seekTarget = 1.25
            player.seek(to: seekTarget, resumeAfterSeek: true)
            let seekDeadline = Date().addingTimeInterval(3.0)
            while (player.isSeeking || player.state != .playing || player.bufferedDuration < 0.15) && box.error == nil && Date() < seekDeadline {
                Thread.sleep(forTimeInterval: 0.005)
            }
            XCTAssertNil(box.error)
            XCTAssertFalse(player.isSeeking)
            XCTAssertEqual(player.renderExternal(inNumberFrames: 4096, ioData: pcm.mutableAudioBufferList), noErr)
            let expectedAfterChunk = seekTarget + 4096.0 / 48_000.0
            XCTAssertEqual(player.progress, expectedAfterChunk, accuracy: 0.05, "PTS after seek for \(inputRate) Hz input must align at 48 kHz")
            let postSeekLeft = Array((0..<4096).map { ptr[$0 * 2] }.dropFirst(256))
            XCTAssertGreaterThan(Self.goertzelMagnitude(samples: postSeekLeft, targetFrequency: 1000.0, sampleRate: 48_000), 0.35)
        }
    }

    func testShortTrackRingBufferWrapAndLeadingTrailingSilenceAt48kHz() throws {
        // 1. Ultra-short tracks (< startupBufferFrames and < seekReadyFrames) across 44.1k / 48k / 96k.
        for inputRate: UInt32 in [44_100, 48_000, 96_000] {
            let shortFrames = Int(Double(inputRate) * 0.04)
            let wavData = Self.makeFloatWAV(sampleRate: inputRate, channels: 2, frameCount: shortFrames) { frame, _ in
                Float(0.5 * sin(2.0 * Double.pi * 660.0 * Double(frame) / Double(inputRate)))
            }
            let url = URL.temporaryDirectory.appendingPathComponent("Short-\(inputRate)-\(UUID().uuidString).wav")
            try wavData.write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }

            let player = FFmpegStreamPlayer(bufferSizeInSeconds: 2, startupBufferSeconds: 0.15)
            defer { player.stop() }
            let box = TestStateBox()
            let finishedExp = expectation(description: "Ultra-short \(inputRate) Hz finishes")
            player.onError = { box.error = $0 }
            player.onFinished = { _ in finishedExp.fulfill() }
            player.play(url: url, initialPosition: 0, startPlaying: true)

            let deadline = Date().addingTimeInterval(3.0)
            while (!player.hasReachedEOF || player.state == .buffering) && box.error == nil && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.005)
            }
            XCTAssertNil(box.error)
            XCTAssertTrue(player.hasReachedEOF)
            XCTAssertEqual(player.state, .playing)

            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: player.renderAudioFormat, frameCapacity: 4096))
            pcm.frameLength = 4096
            XCTAssertEqual(player.renderExternal(inNumberFrames: 4096, ioData: pcm.mutableAudioBufferList), noErr)
            let ptr = pcm.audioBufferList.pointee.mBuffers.mData!.assumingMemoryBound(to: Float.self)
            let peak = (0..<4096).reduce(Float(0)) { max($0, abs(ptr[$1 * 2])) }
            XCTAssertGreaterThan(peak, 0.25, "Ultra-short \(inputRate) Hz track must render audible PCM")
            wait(for: [finishedExp], timeout: 3.0)
            XCTAssertNil(box.error)
        }

        // 2. Leading & trailing silence preservation across 44.1k / 48k / 96k.
        for inputRate: UInt32 in [44_100, 48_000, 96_000] {
            let leadFrames = Int(Double(inputRate) * 0.35)
            let toneFrames = Int(Double(inputRate) * 0.50)
            let tailFrames = Int(Double(inputRate) * 0.35)
            let totalFrames = leadFrames + toneFrames + tailFrames
            let wavData = Self.makeFloatWAV(sampleRate: inputRate, channels: 2, frameCount: totalFrames) { frame, _ in
                guard frame >= leadFrames && frame < leadFrames + toneFrames else { return 0 }
                return Float(0.5 * sin(2.0 * Double.pi * 880.0 * Double(frame) / Double(inputRate)))
            }
            let url = URL.temporaryDirectory.appendingPathComponent("Silence-\(inputRate)-\(UUID().uuidString).wav")
            try wavData.write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }

            let player = FFmpegStreamPlayer(bufferSizeInSeconds: 4, startupBufferSeconds: 0.1)
            defer { player.stop() }
            let box = TestStateBox()
            let finishedExp = expectation(description: "Silence-padded \(inputRate) Hz finishes")
            player.onError = { box.error = $0 }
            player.onFinished = { _ in finishedExp.fulfill() }
            player.play(url: url, initialPosition: 0, startPlaying: true)

            let eofDeadline = Date().addingTimeInterval(3.0)
            while !player.hasReachedEOF && box.error == nil && Date() < eofDeadline {
                Thread.sleep(forTimeInterval: 0.005)
            }
            XCTAssertNil(box.error)
            XCTAssertTrue(player.hasReachedEOF)

            let chunk: AVAudioFrameCount = 512
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: player.renderAudioFormat, frameCapacity: chunk))
            pcm.frameLength = chunk
            var renderedLeft: [Float] = []
            for _ in 0..<200 {
                if player.state == .stopped { break }
                XCTAssertEqual(player.renderExternal(inNumberFrames: chunk, ioData: pcm.mutableAudioBufferList), noErr)
                let ptr = pcm.audioBufferList.pointee.mBuffers.mData!.assumingMemoryBound(to: Float.self)
                for i in 0..<Int(chunk) { renderedLeft.append(ptr[i * 2]) }
            }
            wait(for: [finishedExp], timeout: 3.0)
            XCTAssertNil(box.error)

            let expectedTotal48k = Int(1.2 * 48_000.0)
            XCTAssertGreaterThanOrEqual(renderedLeft.count, expectedTotal48k - 512)
            let leadPeak = renderedLeft[0..<12_000].reduce(Float(0)) { max($0, abs($1)) }
            let midPeak = renderedLeft[20_000..<36_000].reduce(Float(0)) { max($0, abs($1)) }
            let tailStart = min(renderedLeft.count - 1, 46_000)
            let tailEnd = min(renderedLeft.count, 56_000)
            let tailPeak = renderedLeft[tailStart..<tailEnd].reduce(Float(0)) { max($0, abs($1)) }
            XCTAssertLessThan(leadPeak, 0.001, "Leading silence must stay silent at \(inputRate) Hz -> 48 kHz")
            XCTAssertGreaterThan(midPeak, 0.35, "Middle tone must remain audible at \(inputRate) Hz -> 48 kHz")
            XCTAssertLessThan(tailPeak, 0.001, "Trailing silence must stay silent at \(inputRate) Hz -> 48 kHz")
        }

        // 3. Long relative to ring buffer: 2.5s 96 kHz stream through a 0.5s 48 kHz ring buffer (5x wrap).
        let wrapFrames = 96_000 * 5 / 2
        let wrapData = Self.makeFloatWAV(sampleRate: 96_000, channels: 2, frameCount: wrapFrames) { frame, _ in
            Float(0.4 * sin(2.0 * Double.pi * 500.0 * Double(frame) / 96_000.0))
        }
        let wrapServer = try LocalRangeHTTPServer(data: wrapData)
        defer { wrapServer.stop() }

        let wrapPlayer = FFmpegStreamPlayer(bufferSizeInSeconds: 0.5, startupBufferSeconds: 0.1)
        defer { wrapPlayer.stop() }
        let wrapBox = TestStateBox()
        let wrapFinished = expectation(description: "Ring-buffer-wrapped 48 kHz stream finishes")
        wrapPlayer.onError = { wrapBox.error = $0 }
        wrapPlayer.onFinished = { _ in wrapFinished.fulfill() }
        wrapPlayer.play(url: wrapServer.url, initialPosition: 0, startPlaying: true)

        let startDeadline = Date().addingTimeInterval(3.0)
        while wrapPlayer.state != .playing && wrapBox.error == nil && Date() < startDeadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        XCTAssertNil(wrapBox.error)

        let wrapChunk: AVAudioFrameCount = 1024
        let wrapPCM = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: wrapPlayer.renderAudioFormat, frameCapacity: wrapChunk))
        wrapPCM.frameLength = wrapChunk
        var prevPTS = 0.0
        var consumedSeconds = 0.0
        var audibleChunks = 0
        let drainDeadline = Date().addingTimeInterval(6.0)
        while wrapPlayer.state != .stopped && wrapBox.error == nil && Date() < drainDeadline {
            let beforePTS = wrapPlayer.progress
            XCTAssertEqual(wrapPlayer.renderExternal(inNumberFrames: wrapChunk, ioData: wrapPCM.mutableAudioBufferList), noErr)
            let curPTS = wrapPlayer.progress
            let delta = curPTS - beforePTS
            if delta > 0 {
                XCTAssertGreaterThanOrEqual(curPTS + 0.001, prevPTS, "PTS must advance monotonically across ring wraps")
                consumedSeconds += delta
                prevPTS = curPTS
                let ptr = wrapPCM.audioBufferList.pointee.mBuffers.mData!.assumingMemoryBound(to: Float.self)
                let chunkPeak = (0..<Int(wrapChunk)).reduce(Float(0)) { max($0, abs(ptr[$1 * 2])) }
                if chunkPeak > 0.1 { audibleChunks += 1 }
            } else {
                Thread.sleep(forTimeInterval: 0.002)
            }
        }
        wait(for: [wrapFinished], timeout: 3.0)
        XCTAssertNil(wrapBox.error)
        XCTAssertEqual(consumedSeconds, 2.5, accuracy: 0.06)
        XCTAssertGreaterThanOrEqual(audibleChunks, 100, "Must render continuous audible PCM across 5 ring-buffer wraps")
        XCTAssertEqual(wrapPlayer.progress, 2.5, accuracy: 0.05)
    }

    func testMidPlaybackInterruptRapidSeeksAndPauseResumeAt48kHz() throws {
        let wavData = Self.makeFloatWAV(sampleRate: 96_000, channels: 2, frameCount: 96_000 * 4) { frame, _ in
            Float(0.45 * sin(2.0 * Double.pi * 750.0 * Double(frame) / 96_000.0))
        }
        let server = try LocalRangeHTTPServer(data: wavData, latencyMs: 15)
        defer { server.stop() }

        let player = FFmpegStreamPlayer(bufferSizeInSeconds: 4, startupBufferSeconds: 0.1)
        defer { player.stop() }
        let box = TestStateBox()
        player.onError = { box.error = $0 }
        player.play(url: server.url, initialPosition: 0, startPlaying: true)

        // Rapid mid-buffer / mid-play seek storm + pause/resume toggles.
        Thread.sleep(forTimeInterval: 0.02)
        player.seek(to: 0.8, resumeAfterSeek: true)
        player.pause()
        player.seek(to: 2.4, resumeAfterSeek: false)
        player.resume()
        player.seek(to: 1.5, resumeAfterSeek: true)
        player.pause()
        player.resume()
        let finalTarget = 3.0
        player.seek(to: finalTarget, resumeAfterSeek: true)

        let settleDeadline = Date().addingTimeInterval(5.0)
        while (player.isSeeking || player.state != .playing || player.bufferedDuration < 0.15) && box.error == nil && Date() < settleDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertNil(box.error)
        XCTAssertFalse(player.isSeeking)
        XCTAssertEqual(player.state, .playing)

        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: player.renderAudioFormat, frameCapacity: 2048))
        pcm.frameLength = 2048
        XCTAssertEqual(player.renderExternal(inNumberFrames: 2048, ioData: pcm.mutableAudioBufferList), noErr)
        let ptr = pcm.audioBufferList.pointee.mBuffers.mData!.assumingMemoryBound(to: Float.self)
        let peak = (0..<2048).reduce(Float(0)) { max($0, abs(ptr[$1 * 2])) }
        XCTAssertGreaterThan(peak, 0.3, "Audio must render cleanly after rapid seek and pause/resume storm")
        XCTAssertEqual(player.progress, finalTarget + 2048.0 / 48_000.0, accuracy: 0.08)
    }

    func testFourChannelSingAlongCrossSampleRateAt48kHz() throws {
        for inputRate: UInt32 in [44_100, 48_000, 96_000] {
            let frames = Int(inputRate) * 2
            let wavData = Self.makeFloatWAV(sampleRate: inputRate, channels: 4, frameCount: frames) { _, ch in
                switch ch {
                case 0, 1: return 0.4 // accL, accR
                default: return 0.3   // vocL, vocR
                }
            }
            let wavURL = URL.temporaryDirectory.appendingPathComponent("Sing4Ch-\(inputRate)-\(UUID().uuidString).wav")
            try wavData.write(to: wavURL)
            defer { try? FileManager.default.removeItem(at: wavURL) }

            let player = FFmpegStreamPlayer(
                bufferSizeInSeconds: 4,
                startupBufferSeconds: 0.1,
                channelMixMode: .fourChannelSingAlong(initialVocalLevel: 0.0)
            )
            defer { player.stop() }
            XCTAssertEqual(player.sampleRate, 48_000)
            XCTAssertEqual(player.renderAudioFormat.sampleRate, 48_000)
            XCTAssertEqual(player.renderAudioFormat.channelCount, 2)

            player.play(url: wavURL, initialPosition: 0, startPlaying: true)
            let waitForBuffer: (Double) -> Void = { minSeconds in
                let deadline = Date().addingTimeInterval(3.0)
                while (player.isSeeking || player.bufferedDuration < minSeconds) && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.005)
                }
            }
            waitForBuffer(0.25)

            func renderTailPair(frames: AVAudioFrameCount = 4096) -> (Float, Float) {
                let pcm = AVAudioPCMBuffer(pcmFormat: player.renderAudioFormat, frameCapacity: frames)!
                pcm.frameLength = frames
                XCTAssertEqual(player.renderExternal(inNumberFrames: frames, ioData: pcm.mutableAudioBufferList), noErr)
                let ptr = pcm.audioBufferList.pointee.mBuffers.mData!.assumingMemoryBound(to: Float.self)
                let last = (Int(frames) - 1) * 2
                return (ptr[last], ptr[last + 1])
            }

            let (l0, r0) = renderTailPair()
            XCTAssertEqual(l0, 0.4, accuracy: 0.002, "0% vocal mix failed for \(inputRate) Hz 4ch input")
            XCTAssertEqual(r0, 0.4, accuracy: 0.002)

            player.vocalVolume = 0.5
            let (l5, r5) = renderTailPair()
            XCTAssertEqual(l5, 0.55, accuracy: 0.002, "50% vocal mix failed for \(inputRate) Hz 4ch input")
            XCTAssertEqual(r5, 0.55, accuracy: 0.002)

            player.vocalVolume = 1.0
            let (l1, r1) = renderTailPair()
            XCTAssertEqual(l1, 0.7, accuracy: 0.002, "100% vocal mix failed for \(inputRate) Hz 4ch input")
            XCTAssertEqual(r1, 0.7, accuracy: 0.002)

            // Pause, seek mid-playback, resume, and verify PTS + mix remain intact at 48 kHz.
            player.pause()
            player.seek(to: 0.75, resumeAfterSeek: true)
            waitForBuffer(0.2)
            XCTAssertFalse(player.isSeeking)
            let (ls, rs) = renderTailPair()
            XCTAssertEqual(ls, 0.7, accuracy: 0.002)
            XCTAssertEqual(rs, 0.7, accuracy: 0.002)
            XCTAssertEqual(player.progress, 0.75 + 4096.0 / 48_000.0, accuracy: 0.08)
        }
    }
}

private final class SendableHeapToken: Sendable {}

private final class TestCounterBox: @unchecked Sendable {
    var value = 0
}

private final class TestStateBox: @unchecked Sendable {
    private let lock = NSLock()
    var fulfilledInitial = false
    var completedSize: Int64 = 0
    private var _error: Error?
    var error: Error? {
        get { lock.withLock { _error } }
        set { lock.withLock { _error = newValue } }
    }
}

private final class LocalRangeHTTPServer: @unchecked Sendable {
    enum OverrideBehavior: Sendable {
        case normal
        case status(Int)
        case shortBody
        case emptyRange
        case dropConnection
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.range.http")
    private let data: Data
    private let latencyMs: Int
    private let bytesPerChunk: Int
    private let chunkDelayMs: Int
    private let omitTotalLength: Bool
    private let overrideBehavior: (@Sendable (Int, Int) -> OverrideBehavior)?
    private let lock = NSLock()
    private var _requestCount = 0
    private var _completedRequestCount = 0

    var requestCount: Int { lock.withLock { _requestCount } }
    var completedRequestCount: Int { lock.withLock { _completedRequestCount } }
    private(set) var url: URL = URL(string: "http://127.0.0.1:0/audio")!

    init(
        data: Data,
        latencyMs: Int = 0,
        bytesPerChunk: Int = 0,
        chunkDelayMs: Int = 0,
        omitTotalLength: Bool = false,
        overrideBehavior: (@Sendable (Int, Int) -> OverrideBehavior)? = nil
    ) throws {
        self.data = data
        self.latencyMs = latencyMs
        self.bytesPerChunk = bytesPerChunk
        self.chunkDelayMs = chunkDelayMs
        self.omitTotalLength = omitTotalLength
        self.overrideBehavior = overrideBehavior
        self.listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] conn in
            self?.handle(conn)
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 3) == .success, let port = listener.port else {
            throw NSError(domain: "LocalRangeHTTPServer", code: -1)
        }
        self.url = URL(string: "http://127.0.0.1:\(port.rawValue)/audio")!
    }

    func stop() {
        listener.cancel()
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] content, _, _, _ in
            guard let self, let content, let text = String(data: content, encoding: .utf8) else {
                conn.cancel()
                return
            }
            let reqIndex = self.lock.withLock { () -> Int in
                self._requestCount += 1
                return self._requestCount
            }

            var start = 0
            var end = self.data.count - 1
            var isRange = false
            for line in text.components(separatedBy: "\r\n") {
                if line.lowercased().hasPrefix("range: bytes=") {
                    isRange = true
                    let spec = line.dropFirst("range: bytes=".count)
                    let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
                    if let s = parts.first.flatMap({ Int($0) }) { start = s }
                    if parts.count > 1, let e = Int(parts[1]) { end = min(e, self.data.count - 1) }
                }
            }

            if let behavior = self.overrideBehavior?(reqIndex, start) {
                switch behavior {
                case .normal:
                    break
                case .shortBody:
                    let header = "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n"
                    conn.send(content: Data(header.utf8) + self.data.prefix(self.data.count / 2),
                              completion: .contentProcessed { _ in conn.cancel() })
                    return
                case .emptyRange:
                    let header = "HTTP/1.1 206 Partial Content\r\nContent-Length: 0\r\nContent-Range: bytes \(start)-\(end)/\(self.data.count)\r\nConnection: close\r\n\r\n"
                    conn.send(content: Data(header.utf8), completion: .contentProcessed { _ in conn.cancel() })
                    return
                case .dropConnection:
                    conn.cancel()
                    return
                case .status(let code):
                    let errHeader = "HTTP/1.1 \(code) Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    conn.send(content: Data(errHeader.utf8), completion: .contentProcessed { _ in
                        self.lock.withLock { self._completedRequestCount += 1 }
                        conn.cancel()
                    })
                    return
                }
            }

            let slice = start <= end && start < self.data.count ? self.data[start...end] : Data()
            let header: String
            if isRange {
                let totalField = self.omitTotalLength ? "*" : "\(self.data.count)"
                header = "HTTP/1.1 206 Partial Content\r\nContent-Length: \(slice.count)\r\nContent-Range: bytes \(start)-\(end)/\(totalField)\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n"
            } else {
                header = "HTTP/1.1 200 OK\r\nContent-Length: \(slice.count)\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n"
            }
            let headerData = Data(header.utf8)
            if self.bytesPerChunk <= 0 {
                var fullResponse = headerData
                fullResponse.append(slice)
                let payload = fullResponse
                let send: @Sendable () -> Void = {
                    conn.send(content: payload, completion: .contentProcessed { _ in
                        self.lock.withLock { self._completedRequestCount += 1 }
                        conn.cancel()
                    })
                }
                if self.latencyMs > 0 {
                    self.queue.asyncAfter(deadline: .now() + .milliseconds(self.latencyMs), execute: send)
                } else {
                    send()
                }
            } else {
                let startSend: @Sendable () -> Void = {
                    conn.send(content: headerData, completion: .contentProcessed { error in
                        guard error == nil else { conn.cancel(); return }
                        self.sendChunked(conn: conn, data: slice, offset: 0)
                    })
                }
                if self.latencyMs > 0 {
                    self.queue.asyncAfter(deadline: .now() + .milliseconds(self.latencyMs), execute: startSend)
                } else {
                    startSend()
                }
            }
        }
    }

    private func sendChunked(conn: NWConnection, data: Data, offset: Int) {
        guard offset < data.count else {
            conn.cancel()
            return
        }
        let end = min(offset + bytesPerChunk, data.count)
        let chunk = data[data.startIndex + offset ..< data.startIndex + end]
        conn.send(content: chunk, completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else { conn.cancel(); return }
            if self.chunkDelayMs > 0 {
                self.queue.asyncAfter(deadline: .now() + .milliseconds(self.chunkDelayMs)) {
                    self.sendChunked(conn: conn, data: data, offset: end)
                }
            } else {
                self.sendChunked(conn: conn, data: data, offset: end)
            }
        })
    }
}
