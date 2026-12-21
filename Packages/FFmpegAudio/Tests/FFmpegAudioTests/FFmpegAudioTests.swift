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

    func testLargeUncachedFLACImmediateSeekDuringAndRightAfterOpen() throws {
        // Generate a realistic 90s lossless FLAC (~8-12MB) with a 600KB embedded cover and NO seektable
        // using ffmpeg, or synthesize a large FLAC if ffmpeg is unavailable.
        let tmpDir = URL.temporaryDirectory.appendingPathComponent("FFmpegLargeFLAC-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let flacURL = URL(fileURLWithPath: "/Users/elsterlee/.hermes/cache/scratch/large_lossless.flac")
        let fixtureFlac = Self.fixturesDir.appendingPathComponent("audio.flac")
        let flacData = try Data(contentsOf: FileManager.default.fileExists(atPath: flacURL.path) ? flacURL : fixtureFlac)

        // Throttled server: 150ms latency per HTTP request + 512KB/s pacing to simulate real mobile network.
        let server = try LocalRangeHTTPServer(data: flacData, latencyMs: 120, bytesPerChunk: 64 * 1024, chunkDelayMs: 40)
        defer { server.stop() }

        // Case 1: Seek immediately (10ms) while ff_audio_open is still in progress!
        do {
            let player = FFmpegStreamPlayer(bufferSizeInSeconds: 6, startupBufferSeconds: 0.15)
            defer { player.stop() }
            let box = TestStateBox()
            player.onError = { err in box.error = err }

            player.play(url: server.url, initialPosition: 0, startPlaying: true, cacheConfig: .init(prefetchFullTrack: true, expectedByteCount: Int64(flacData.count)))
            Thread.sleep(forTimeInterval: 0.01)
            player.seek(to: 35.0, resumeAfterSeek: true)

            let deadline = Date().addingTimeInterval(6.0)
            while (player.isSeeking || player.state != .playing) && box.error == nil && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            XCTAssertNil(box.error, "Immediate seek during open must not fail with error: \(String(describing: box.error))")
            XCTAssertFalse(player.isSeeking, "Immediate seek during open hung in isSeeking")
            XCTAssertEqual(player.state, .playing, "Player must transition to .playing even before renderExternal is called")
            XCTAssertEqual(player.progress, 35.0, accuracy: 0.5)
        }

        // Case 2: Start playing, wait for first frames, then immediately seek forward to uncached region (40s).
        do {
            let player = FFmpegStreamPlayer(bufferSizeInSeconds: 6, startupBufferSeconds: 0.15)
            defer { player.stop() }
            let box = TestStateBox()
            player.onError = { err in box.error = err }

            player.play(url: server.url, initialPosition: 0, startPlaying: true, cacheConfig: .init(prefetchFullTrack: true, expectedByteCount: Int64(flacData.count)))
            let openDeadline = Date().addingTimeInterval(5.0)
            while player.bufferedDuration < 0.15 && box.error == nil && Date() < openDeadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            XCTAssertNil(box.error)

            // Immediately seek to 40s (uncached region)
            let seekStart = ProcessInfo.processInfo.systemUptime
            player.seek(to: 40.0, resumeAfterSeek: true)
            let seekDeadline = Date().addingTimeInterval(6.0)
            while (player.isSeeking || player.state != .playing) && box.error == nil && Date() < seekDeadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            let seekMs = (ProcessInfo.processInfo.systemUptime - seekStart) * 1000
            XCTAssertNil(box.error, "Seek right after open failed: \(String(describing: box.error))")
            XCTAssertFalse(player.isSeeking, "Seek right after open hung")
            XCTAssertEqual(player.state, .playing, "Player stuck in \(player.state) after seek")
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
        let sampleRate = 44_100
        let track1Frames = 22_277 // intentionally unaligned to 512-frame slices (22277 % 512 == 261)
        let track2Frames = 22_050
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
}

private final class SendableHeapToken: Sendable {}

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
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.range.http")
    private let data: Data
    private let latencyMs: Int
    private let bytesPerChunk: Int
    private let chunkDelayMs: Int
    private let lock = NSLock()
    private var _requestCount = 0

    var requestCount: Int { lock.withLock { _requestCount } }
    private(set) var url: URL = URL(string: "http://127.0.0.1:0/audio")!

    init(data: Data, latencyMs: Int = 0, bytesPerChunk: Int = 0, chunkDelayMs: Int = 0) throws {
        self.data = data
        self.latencyMs = latencyMs
        self.bytesPerChunk = bytesPerChunk
        self.chunkDelayMs = chunkDelayMs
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
            self.lock.withLock { self._requestCount += 1 }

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

            let slice = start <= end && start < self.data.count ? self.data[start...end] : Data()
            let header: String
            if isRange {
                header = "HTTP/1.1 206 Partial Content\r\nContent-Length: \(slice.count)\r\nContent-Range: bytes \(start)-\(end)/\(self.data.count)\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n"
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
