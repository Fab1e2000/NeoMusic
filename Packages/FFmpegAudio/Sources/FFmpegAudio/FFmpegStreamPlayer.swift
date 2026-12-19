import AVFoundation
import CFFmpegAudio
import Foundation
import os

public enum FFmpegPlayerState: Equatable, Sendable {
    case idle
    case buffering
    case playing
    case paused
    case stopped
    case error
}

public enum FFmpegAudioError: LocalizedError, Sendable {
    case openFailed(Int32)
    case decodeFailed(Int32)
    case invalidSource

    public var errorDescription: String? {
        switch self {
        case .openFailed(let code): "无法打开音频流（错误码 \(code)）"
        case .decodeFailed(let code): "音频解码失败（错误码 \(code)）"
        case .invalidSource: "无效的音频源"
        }
    }
}

private struct SendableDecoderPointer: @unchecked Sendable {
    let raw: OpaquePointer
}

/// Real-time safe PCM ring buffer for interleaved Float32 stereo frames.
private final class PCMRingBuffer: @unchecked Sendable {
    private var lock = os_unfair_lock_s()
    private let capacityFrames: Int
    private let channels: Int
    private let storage: UnsafeMutablePointer<Float>
    private var readIndex: Int = 0
    private var writeIndex: Int = 0
    private var countFrames: Int = 0
    private var headPTSSeconds: Double = 0
    private var sampleRate: Double
    private var activeSessionID: UInt64 = 0

    init(capacityFrames: Int, channels: Int, sampleRate: Double) {
        self.capacityFrames = capacityFrames
        self.channels = channels
        self.sampleRate = sampleRate
        self.storage = .allocate(capacity: capacityFrames * channels)
        self.storage.initialize(repeating: 0, count: capacityFrames * channels)
    }

    deinit {
        storage.deinitialize(count: capacityFrames * channels)
        storage.deallocate()
    }

    var usedFrames: Int {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return countFrames
    }

    var freeFrames: Int {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return capacityFrames - countFrames
    }

    var currentPTS: Double {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return headPTSSeconds
    }

    func reset(ptsSeconds: Double, sessionID: UInt64? = nil, matchingSessionID: UInt64? = nil) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        if let matchingSessionID, activeSessionID != matchingSessionID {
            return
        }
        if let sessionID {
            activeSessionID = sessionID
        }
        readIndex = 0
        writeIndex = 0
        countFrames = 0
        headPTSSeconds = ptsSeconds
    }

    func write(frames: UnsafePointer<Float>, count: Int, ptsSeconds: Double, sessionID: UInt64) -> Int {
        guard count > 0 else { return 0 }
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        guard activeSessionID == sessionID else { return 0 }

        let available = capacityFrames - countFrames
        let toWrite = min(count, available)
        guard toWrite > 0 else { return 0 }

        if countFrames == 0 {
            headPTSSeconds = ptsSeconds
        }

        let firstPart = min(toWrite, capacityFrames - writeIndex)
        let firstSamples = firstPart * channels
        memcpy(storage + writeIndex * channels, frames, firstSamples * MemoryLayout<Float>.size)

        let secondPart = toWrite - firstPart
        if secondPart > 0 {
            memcpy(storage, frames + firstSamples, secondPart * channels * MemoryLayout<Float>.size)
        }

        writeIndex = (writeIndex + toWrite) % capacityFrames
        countFrames += toWrite
        return toWrite
    }

    /// Non-blocking read for the real-time audio render thread.
    /// Returns `(framesRead, newHeadPTS, remainingFrames)` or `nil` if lock is contended.
    func tryRead(into destination: UnsafeMutablePointer<Float>, count: Int) -> (Int, Double, Int)? {
        guard os_unfair_lock_trylock(&lock) else { return nil }
        defer { os_unfair_lock_unlock(&lock) }

        let toRead = min(count, countFrames)
        if toRead == 0 {
            return (0, headPTSSeconds, 0)
        }

        let firstPart = min(toRead, capacityFrames - readIndex)
        let firstSamples = firstPart * channels
        memcpy(destination, storage + readIndex * channels, firstSamples * MemoryLayout<Float>.size)

        let secondPart = toRead - firstPart
        if secondPart > 0 {
            memcpy(destination + firstSamples, storage, secondPart * channels * MemoryLayout<Float>.size)
        }

        readIndex = (readIndex + toRead) % capacityFrames
        countFrames -= toRead
        headPTSSeconds += Double(toRead) / sampleRate
        return (toRead, headPTSSeconds, countFrames)
    }
}

/// FFmpeg-backed streaming audio player that renders Float32 stereo PCM via `renderExternal`
/// for integration with `AVAudioSourceNode` / `SharedAudioGraph`.
public final class FFmpegStreamPlayer: @unchecked Sendable {
    public let renderAudioFormat: AVAudioFormat
    private let sampleRate: Double = 44_100
    private let channels: Int = 2
    private let startupBufferFrames: Int
    private let seekReadyFrames: Int = 1024

    public var onStateChanged: (@Sendable (FFmpegPlayerState) -> Void)?
    public var onFinished: (@Sendable (Double) -> Void)?
    public var onError: (@Sendable (Error) -> Void)?
    public var onBufferedDurationChanged: (@Sendable (TimeInterval) -> Void)?

    private let ringBuffer: PCMRingBuffer
    private let stateLock = NSLock()
    private let decodeCondition = NSCondition()

    // Protected by `stateLock`
    private var _state: FFmpegPlayerState = .idle
    private var _isOpened: Bool = false
    private var _duration: Double = 0
    private var _progress: Double = 0
    private var _isSeeking: Bool = false
    private var _wantsPlaying: Bool = false
    private var _reachedEOF: Bool = false
    private var _eofNotified: Bool = false
    private var _waitingAfterSeek: Bool = false
    private var _pendingSeekTarget: Double?
    private var _seekEpoch: UInt64 = 0
    private var _sessionID: UInt64 = 0
    private var _stopRequested: Bool = false
    private var _volume: Float = 1

    private var decoder: OpaquePointer?
    private var mediaSource: ChunkedHTTPMediaSource?
    private var decodeThread: Thread?

    public init(bufferSizeInSeconds: Double = 8.0, startupBufferSeconds: Double = 0.15) {
        self.renderAudioFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 44_100,
            channels: 2,
            interleaved: true
        )!
        let capFrames = max(8192, Int(44_100 * bufferSizeInSeconds))
        self.startupBufferFrames = max(1024, Int(44_100 * startupBufferSeconds))
        self.ringBuffer = PCMRingBuffer(capacityFrames: capFrames, channels: 2, sampleRate: 44_100)
    }

    deinit {
        stop()
    }

    public var state: FFmpegPlayerState {
        stateLock.withLock { _state }
    }

    public var duration: Double {
        stateLock.withLock { _duration }
    }

    public var progress: Double {
        stateLock.withLock { _pendingSeekTarget ?? _progress }
    }

    public var isSeeking: Bool {
        stateLock.withLock { _isSeeking || _pendingSeekTarget != nil }
    }

    public var bufferedDuration: TimeInterval {
        Double(ringBuffer.usedFrames) / sampleRate
    }

    public var volume: Float {
        get { stateLock.withLock { _volume } }
        set { stateLock.withLock { _volume = min(1, max(0, newValue)) } }
    }

    public var resumeAfterSeek: Bool {
        get { stateLock.withLock { _wantsPlaying } }
        set { stateLock.withLock { _wantsPlaying = newValue } }
    }

    public func play(
        url: URL,
        headers: [String: String] = [:],
        initialPosition: Double = 0,
        startPlaying: Bool = true,
        cacheConfig: StreamCacheConfiguration = .init()
    ) {
        stop()

        let source = ChunkedHTTPMediaSource(url: url, headers: headers, cacheConfig: cacheConfig)
        guard let dec = ff_audio_create() else {
            source.close()
            reportError(FFmpegAudioError.openFailed(-1))
            return
        }

        let startPos = max(0, initialPosition)
        let sessionID = stateLock.withLock { () -> UInt64 in
            self._sessionID &+= 1
            let currentSessionID = self._sessionID
            self.mediaSource = source
            self.decoder = dec
            self._stopRequested = false
            self._isOpened = false
            self._duration = 0
            self._progress = startPos
            self._isSeeking = startPos > 0
            self._waitingAfterSeek = false
            self._pendingSeekTarget = startPos > 0 ? startPos : nil
            self._seekEpoch &+= 1
            self._wantsPlaying = startPlaying
            self._reachedEOF = false
            self._eofNotified = false
            self._state = .buffering
            ringBuffer.reset(ptsSeconds: startPos, sessionID: currentSessionID)
            return currentSessionID
        }
        notifyState(.buffering)

        let sendableDec = SendableDecoderPointer(raw: dec)
        let thread = Thread { [weak self] in
            self?.runDecodeLoop(sessionID: sessionID, decoder: sendableDec.raw, source: source, initialPosition: startPos)
        }
        thread.name = "com.neomusic.ffmpeg.decode"
        // The buffered decoder waits on the control thread for seeks and space.
        // Match its QoS without changing the audio render callback.
        thread.qualityOfService = .default
        stateLock.withLock {
            if self._sessionID == sessionID {
                self.decodeThread = thread
            }
        }
        thread.start()
    }

    public func pause() {
        var shouldNotify = false
        stateLock.withLock {
            _wantsPlaying = false
            if _state == .playing || _state == .buffering {
                _state = .paused
                shouldNotify = true
            }
        }
        if shouldNotify { notifyState(.paused) }
    }

    public func resume() {
        var nextState: FFmpegPlayerState?
        stateLock.withLock {
            guard _state != .stopped, _state != .error, _state != .idle else { return }
            _wantsPlaying = true
            let hasFrames = ringBuffer.usedFrames >= (_waitingAfterSeek ? seekReadyFrames : startupBufferFrames) || _reachedEOF
            if !_isSeeking, _pendingSeekTarget == nil, hasFrames {
                _state = .playing
                nextState = .playing
            } else if _state == .paused {
                _state = .buffering
                nextState = .buffering
            }
        }
        if let nextState { notifyState(nextState) }
        signalDecodeThread()
    }

    public func seek(to seconds: Double, resumeAfterSeek: Bool = true) {
        let target = seconds.isFinite ? max(0, seconds) : 0
        let (src, canInterrupt, epoch) = stateLock.withLock { () -> (ChunkedHTTPMediaSource?, Bool, UInt64) in
            guard !_stopRequested, let dec = decoder else { return (nil, false, 0) }
            _seekEpoch &+= 1
            let currentEpoch = _seekEpoch
            _wantsPlaying = resumeAfterSeek
            _pendingSeekTarget = target
            _isSeeking = true
            _waitingAfterSeek = true
            _reachedEOF = false
            _eofNotified = false
            _progress = target
            _state = .buffering
            // Reset ringBuffer and signal decoder interrupt atomically BEFORE releasing stateLock,
            // so the decode thread can never consume `_pendingSeekTarget` and then get wiped/interrupted late.
            ringBuffer.reset(ptsSeconds: target)
            if _isOpened {
                ff_audio_interrupt(dec)
            }
            return (mediaSource, _isOpened, currentEpoch)
        }
        guard let src else { return }
        notifyState(.buffering)
        if canInterrupt {
            src.interrupt(forEpoch: epoch)
        }
        signalDecodeThread()
    }

    public func stop() {
        let src = stateLock.withLock { () -> ChunkedHTTPMediaSource? in
            _sessionID &+= 1
            _stopRequested = true
            _isOpened = false
            _wantsPlaying = false
            _isSeeking = false
            _waitingAfterSeek = false
            _pendingSeekTarget = nil
            _state = .stopped
            if let dec = decoder {
                // Interrupt under stateLock so `runDecodeLoop` cannot destroy `dec` before this atomic store completes.
                ff_audio_interrupt(dec)
                decoder = nil
            }
            let s = mediaSource
            mediaSource = nil
            decodeThread = nil
            return s
        }
        src?.close()
        signalDecodeThread()
    }

    // MARK: - Real-Time Audio Render (called on Core Audio I/O thread)

    public func renderExternal(inNumberFrames: UInt32, ioData: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        let bufferList = UnsafeMutableAudioBufferListPointer(ioData)
        guard let rawData = bufferList.first?.mData else { return noErr }
        let outFloats = rawData.assumingMemoryBound(to: Float.self)
        let requested = Int(inNumberFrames)
        let totalSamples = requested * channels

        let (canRender, vol, eofReached, waitingSeek, wantsPlay) = stateLock.withLock {
            (_state == .playing || (_state == .buffering && _wantsPlaying && !_isSeeking && _pendingSeekTarget == nil),
             _volume, _reachedEOF, _waitingAfterSeek, _wantsPlaying)
        }

        guard canRender else {
            memset(outFloats, 0, totalSamples * MemoryLayout<Float>.size)
            return noErr
        }

        let used = ringBuffer.usedFrames
        let threshold = waitingSeek ? seekReadyFrames : startupBufferFrames
        let currentState = stateLock.withLock { _state }
        if currentState == .buffering {
            guard used >= threshold || (eofReached && used > 0) else {
                memset(outFloats, 0, totalSamples * MemoryLayout<Float>.size)
                return noErr
            }
            let transitioned = stateLock.withLock { () -> Bool in
                if _state == .buffering && _wantsPlaying && !_isSeeking && _pendingSeekTarget == nil {
                    _waitingAfterSeek = false
                    _state = .playing
                    return true
                }
                return false
            }
            if transitioned {
                notifyState(.playing)
            }
        }

        guard let (framesRead, newPTS, remaining) = ringBuffer.tryRead(into: outFloats, count: requested) else {
            memset(outFloats, 0, totalSamples * MemoryLayout<Float>.size)
            return noErr
        }

        if vol < 0.999, framesRead > 0 {
            let sampleCount = framesRead * channels
            for i in 0..<sampleCount {
                outFloats[i] *= vol
            }
        }

        if framesRead < requested {
            let zeroStart = framesRead * channels
            let zeroCount = (requested - framesRead) * channels
            memset(outFloats + zeroStart, 0, zeroCount * MemoryLayout<Float>.size)
        }

        if framesRead > 0 {
            stateLock.withLock {
                if _pendingSeekTarget == nil && !_isSeeking {
                    _progress = newPTS
                }
            }
            signalDecodeThread()
        }

        if remaining == 0 {
            if eofReached {
                let finishPos: Double? = stateLock.withLock {
                    guard !_eofNotified, !_stopRequested else { return nil }
                    _eofNotified = true
                    _wantsPlaying = false
                    _state = .stopped
                    return _progress
                }
                if let finishPos {
                    notifyState(.stopped)
                    let cb = onFinished
                    DispatchQueue.main.async { cb?(finishPos) }
                }
            } else if wantsPlay && framesRead == 0 {
                let changed = stateLock.withLock { () -> Bool in
                    guard _state == .playing else { return false }
                    _state = .buffering
                    return true
                }
                if changed { notifyState(.buffering) }
            }
        }

        return noErr
    }

    // MARK: - Background Decode Loop

    private func runDecodeLoop(sessionID: UInt64, decoder: OpaquePointer, source: ChunkedHTTPMediaSource, initialPosition: Double) {
        let opaque = Unmanaged.passRetained(source).toOpaque()
        defer {
            stateLock.withLock {
                if self.decoder == decoder {
                    self.decoder = nil
                }
                if self.mediaSource === source {
                    self.mediaSource = nil
                }
                if self._sessionID == sessionID {
                    self.decodeThread = nil
                }
            }
            ff_audio_destroy(decoder)
            source.close()
            Unmanaged<ChunkedHTTPMediaSource>.fromOpaque(opaque).release()
        }

        var durationSeconds: Double = 0
        let openStatus = ff_audio_open(
            decoder,
            ffmpegReadCallback,
            ffmpegSeekCallback,
            opaque,
            Int32(sampleRate),
            Int32(channels),
            &durationSeconds
        )

        if !isSessionActive(sessionID) { return }

        guard openStatus == 0 else {
            reportError(FFmpegAudioError.openFailed(openStatus), sessionID: sessionID)
            return
        }

        let stillActive = stateLock.withLock { () -> Bool in
            guard !_stopRequested, _sessionID == sessionID else { return false }
            _isOpened = true
            _duration = durationSeconds
            return true
        }
        guard stillActive else { return }

        let decodeChunkFrames = 4096
        let pcmBuffer = UnsafeMutablePointer<Float>.allocate(capacity: decodeChunkFrames * channels)
        defer { pcmBuffer.deallocate() }

        while isSessionActive(sessionID) {
            // 1. Process any pending seek request immediately.
            if let (seekTarget, epoch) = takePendingSeek(sessionID: sessionID) {
                ff_audio_clear_interrupt(decoder)
                source.clearInterrupt(epoch: epoch)
                ringBuffer.reset(ptsSeconds: seekTarget, matchingSessionID: sessionID)

                let seekStatus = ff_audio_seek(decoder, seekTarget)
                if !isSessionActive(sessionID) { return }
                // If another seek arrived while we were seeking, loop around and process the newest one immediately.
                if hasPendingSeek(sessionID: sessionID) { continue }

                if seekStatus < 0 {
                    // If seek failed due to transient interrupt, retry loop; otherwise report error.
                    if hasPendingSeek(sessionID: sessionID) || !isSessionActive(sessionID) { continue }
                    reportError(FFmpegAudioError.decodeFailed(seekStatus), sessionID: sessionID)
                    return
                }

                stateLock.withLock {
                    if !_stopRequested, _sessionID == sessionID, _pendingSeekTarget == nil {
                        _isSeeking = false
                        _progress = seekTarget
                    }
                }
            }

            // 2. Wait for space in PCM ring buffer (or wake immediately on seek/stop).
            if ringBuffer.freeFrames < decodeChunkFrames {
                decodeCondition.lock()
                while ringBuffer.freeFrames < decodeChunkFrames && isSessionActive(sessionID) && !hasPendingSeek(sessionID: sessionID) {
                    decodeCondition.wait(until: Date().addingTimeInterval(0.05))
                }
                decodeCondition.unlock()
                continue
            }

            // 3. Decode next chunk of Float32 stereo PCM.
            var framesRead: Int32 = 0
            var ptsSeconds: Double = 0
            let readStatus = ff_audio_read_pcm(decoder, pcmBuffer, Int32(decodeChunkFrames), &framesRead, &ptsSeconds)

            if !isSessionActive(sessionID) { return }
            if hasPendingSeek(sessionID: sessionID) { continue }

            if readStatus == FF_AUDIO_INTERRUPTED {
                // Defensive guard: if no new seek is pending, clear any stale interrupt so decoding never stalls.
                if !hasPendingSeek(sessionID: sessionID) && isSessionActive(sessionID) {
                    let epoch = stateLock.withLock { _seekEpoch }
                    ff_audio_clear_interrupt(decoder)
                    source.clearInterrupt(epoch: epoch)
                }
                continue
            }
            if readStatus == FF_AUDIO_EOF {
                var eofTransition: FFmpegPlayerState?
                let accepted = stateLock.withLock { () -> Bool in
                    guard !_stopRequested, _sessionID == sessionID else { return false }
                    _reachedEOF = true
                    _isSeeking = false
                    if _state == .buffering, _pendingSeekTarget == nil {
                        _waitingAfterSeek = false
                        if _wantsPlaying {
                            _state = .playing
                            eofTransition = .playing
                        } else {
                            _state = .paused
                            eofTransition = .paused
                        }
                    }
                    return true
                }
                guard accepted else { return }
                if let eofTransition {
                    notifyState(eofTransition)
                }
                let buffered = bufferedDuration
                onBufferedDurationChanged?(buffered)
                // Stay alive until stopped or user seeks back from EOF.
                decodeCondition.lock()
                while isSessionActive(sessionID) && !hasPendingSeek(sessionID: sessionID) {
                    decodeCondition.wait(until: Date().addingTimeInterval(0.1))
                }
                decodeCondition.unlock()
                continue
            }
            if readStatus != FF_AUDIO_OK {
                reportError(FFmpegAudioError.decodeFailed(readStatus), sessionID: sessionID)
                return
            }

            if framesRead > 0 {
                var offsetFrames = 0
                let total = Int(framesRead)
                while offsetFrames < total && isSessionActive(sessionID) && !hasPendingSeek(sessionID: sessionID) {
                    let written = ringBuffer.write(
                        frames: pcmBuffer + offsetFrames * channels,
                        count: total - offsetFrames,
                        ptsSeconds: ptsSeconds + Double(offsetFrames) / sampleRate,
                        sessionID: sessionID
                    )
                    if written > 0 {
                        offsetFrames += written
                    } else {
                        decodeCondition.lock()
                        decodeCondition.wait(until: Date().addingTimeInterval(0.02))
                        decodeCondition.unlock()
                    }
                }

                if !isSessionActive(sessionID) || hasPendingSeek(sessionID: sessionID) { continue }

                let buffered = bufferedDuration
                onBufferedDurationChanged?(buffered)

                // Transition out of `.buffering` as soon as enough PCM frames are ready,
                // without depending solely on Core Audio render callbacks to wake state transitions.
                var transitionedState: FFmpegPlayerState?
                stateLock.withLock {
                    guard !_stopRequested, _sessionID == sessionID,
                          _state == .buffering, !_isSeeking, _pendingSeekTarget == nil else { return }
                    let threshold = _waitingAfterSeek ? seekReadyFrames : startupBufferFrames
                    if _wantsPlaying {
                        if ringBuffer.usedFrames >= threshold {
                            _waitingAfterSeek = false
                            _state = .playing
                            transitionedState = .playing
                        }
                    } else if ringBuffer.usedFrames >= seekReadyFrames {
                        _waitingAfterSeek = false
                        _state = .paused
                        transitionedState = .paused
                    }
                }
                if let transitionedState {
                    notifyState(transitionedState)
                }
            }
        }
    }

    private func isSessionActive(_ sessionID: UInt64) -> Bool {
        stateLock.withLock { !_stopRequested && _sessionID == sessionID }
    }

    private func hasPendingSeek(sessionID: UInt64) -> Bool {
        stateLock.withLock { !_stopRequested && _sessionID == sessionID && _pendingSeekTarget != nil }
    }

    private func takePendingSeek(sessionID: UInt64) -> (Double, UInt64)? {
        stateLock.withLock {
            guard !_stopRequested, _sessionID == sessionID, let target = _pendingSeekTarget else { return nil }
            _pendingSeekTarget = nil
            return (target, _seekEpoch)
        }
    }

    private func signalDecodeThread() {
        decodeCondition.lock()
        decodeCondition.broadcast()
        decodeCondition.unlock()
    }

    private func notifyState(_ newState: FFmpegPlayerState) {
        let cb = onStateChanged
        DispatchQueue.main.async { cb?(newState) }
    }

    private func reportError(_ error: Error, sessionID: UInt64? = nil) {
        let shouldReport = stateLock.withLock { () -> Bool in
            if let sessionID, _stopRequested || _sessionID != sessionID {
                return false
            }
            _state = .error
            _wantsPlaying = false
            _isSeeking = false
            return true
        }
        guard shouldReport else { return }
        notifyState(.error)
        let cb = onError
        DispatchQueue.main.async { cb?(error) }
    }
}

private func ffmpegReadCallback(
    opaque: UnsafeMutableRawPointer?,
    buf: UnsafeMutablePointer<UInt8>?,
    bufSize: Int32
) -> Int32 {
    guard let opaque, let buf, bufSize > 0 else { return -1 }
    let source = Unmanaged<ChunkedHTTPMediaSource>.fromOpaque(opaque).takeUnretainedValue()
    return source.read(into: buf, maxBytes: Int(bufSize))
}

private func ffmpegSeekCallback(
    opaque: UnsafeMutableRawPointer?,
    offset: Int64,
    whence: Int32
) -> Int64 {
    guard let opaque else { return -1 }
    let source = Unmanaged<ChunkedHTTPMediaSource>.fromOpaque(opaque).takeUnretainedValue()
    return source.seek(offset: offset, whence: whence)
}
