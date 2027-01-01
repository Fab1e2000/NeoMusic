import AVFoundation
import CFFmpegAudio
import Foundation

public enum FFmpegPlayerState: Equatable, Sendable {
    case idle
    case buffering
    case playing
    case paused
    case stopped
    case error

    fileprivate var rawRenderState: Int32 {
        switch self {
        case .idle: FF_RENDER_STATE_IDLE
        case .buffering: FF_RENDER_STATE_BUFFERING
        case .playing: FF_RENDER_STATE_PLAYING
        case .paused: FF_RENDER_STATE_PAUSED
        case .stopped: FF_RENDER_STATE_STOPPED
        case .error: FF_RENDER_STATE_ERROR
        }
    }

    fileprivate init(rawRenderState: Int32) {
        switch rawRenderState {
        case FF_RENDER_STATE_BUFFERING: self = .buffering
        case FF_RENDER_STATE_PLAYING: self = .playing
        case FF_RENDER_STATE_PAUSED: self = .paused
        case FF_RENDER_STATE_STOPPED: self = .stopped
        case FF_RENDER_STATE_ERROR: self = .error
        default: self = .idle
        }
    }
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

/// Lock-free C11 atomic render gate usable inside CoreAudio real-time callbacks without locks.
public final class FFAtomicRenderGate: @unchecked Sendable {
    private let raw: OpaquePointer

    public init() {
        guard let ptr = ff_atomic_gate_create() else {
            fatalError("Failed to allocate FFAtomicGateControl")
        }
        self.raw = ptr
    }

    deinit {
        ff_atomic_gate_destroy(raw)
    }

    public func activate(startHostTime: UInt64) {
        ff_atomic_gate_activate(raw, startHostTime)
    }

    public func deactivate() {
        ff_atomic_gate_deactivate(raw)
    }

    public func load() -> (isActive: Bool, startHostTime: UInt64) {
        var hostTime: UInt64 = 0
        let active = ff_atomic_gate_load(raw, &hostTime)
        return (active, hostTime)
    }

    public func clearStartHostTime(matching expected: UInt64) {
        ff_atomic_gate_clear_start_time(raw, expected)
    }

    public func clearStartHostTimeIfReached(_ sliceEndHostTime: UInt64) {
        ff_atomic_gate_clear_start_time_if_reached(raw, sliceEndHostTime)
    }

    public func updateStartHostTimeIfPending(_ newStartHostTime: UInt64) {
        ff_atomic_gate_update_start_time(raw, newStartHostTime)
    }
}

private struct SendableDecoderPointer: @unchecked Sendable {
    let raw: OpaquePointer
}

/// Real-time lock-free SPSC PCM ring buffer backed by C11 `<stdatomic.h>`.
private final class PCMRingBuffer: @unchecked Sendable {
    private let raw: OpaquePointer

    init(capacityFrames: Int, channels: Int, sampleRate: Double) {
        guard let ptr = ff_pcm_ring_create(Int32(capacityFrames), Int32(channels), sampleRate) else {
            fatalError("Failed to allocate FFPCMRingBuffer")
        }
        self.raw = ptr
    }

    deinit {
        ff_pcm_ring_destroy(raw)
    }

    var usedFrames: Int {
        Int(ff_pcm_ring_used_frames(raw))
    }

    var freeFrames: Int {
        Int(ff_pcm_ring_free_frames(raw))
    }

    var currentPTS: Double {
        ff_pcm_ring_current_pts(raw)
    }

    func reset(ptsSeconds: Double, sessionID: UInt64? = nil, matchingSessionID: UInt64? = nil) {
        ff_pcm_ring_reset(
            raw,
            ptsSeconds,
            sessionID ?? 0,
            sessionID != nil,
            matchingSessionID ?? 0,
            matchingSessionID != nil
        )
    }

    func write(frames: UnsafePointer<Float>, count: Int, ptsSeconds: Double, sessionID: UInt64) -> Int {
        guard count > 0 else { return 0 }
        return Int(ff_pcm_ring_write(raw, frames, Int32(count), ptsSeconds, sessionID))
    }

    /// Wait-free read for the CoreAudio real-time render thread.
    func read(into destination: UnsafeMutablePointer<Float>, count: Int, newPTS: inout Double, remaining: inout Int32) -> Int {
        Int(ff_pcm_ring_read(raw, destination, Int32(count), &newPTS, &remaining))
    }
}

public enum FFmpegChannelMixMode: Equatable, Sendable {
    case stereo
    case fourChannelSingAlong(initialVocalLevel: Float)
}

private final class MediaSourceBox: @unchecked Sendable {
    let source: any FFmpegMediaSource
    init(_ source: any FFmpegMediaSource) { self.source = source }
}

/// FFmpeg-backed streaming audio player that renders Float32 stereo PCM via `renderExternal`
/// for integration with `AVAudioSourceNode` / `SharedAudioGraph`.
public final class FFmpegStreamPlayer: @unchecked Sendable {
    public static let defaultSampleRate: Double = 48_000

    public let renderAudioFormat: AVAudioFormat
    public let channelMixMode: FFmpegChannelMixMode
    public let sampleRate: Double
    private let outputChannels: Int = 2
    private let decodedChannels: Int
    private let isFourChannelSingAlong: Bool
    private let scratchCapacityFrames: Int = 4096
    private let scratch4Ch: UnsafeMutablePointer<Float>?
    private let startupBufferFrames: Int
    private let seekReadyFrames: Int
    private let vocalSmoothingCoeff: Float

    private let ringBuffer: PCMRingBuffer
    private let renderControl: OpaquePointer
    private let stateLock = NSLock()
    private let decodeCondition = NSCondition()
    private var outputHeld = false // Protected by decodeCondition.

    // Control-plane state protected by `stateLock` (NEVER acquired on the CoreAudio real-time thread).
    // Real-time-visible flags, state, volume, and progress are mirrored lock-free in `renderControl`.
    private var _onStateChanged: (@Sendable (FFmpegPlayerState) -> Void)?
    private var _onFinished: (@Sendable (Double) -> Void)?
    private var _onError: (@Sendable (Error) -> Void)?
    private var _onBufferedDurationChanged: (@Sendable (TimeInterval) -> Void)?
    private var _isOpened: Bool = false
    private var _duration: Double = 0
    private var _pendingSeekTarget: Double?
    private var _seekEpoch: UInt64 = 0
    private var _sessionID: UInt64 = 0

    private var decoder: OpaquePointer?
    private var mediaSource: (any FFmpegMediaSource)?
    private var decodeThread: Thread?

    public var onStateChanged: (@Sendable (FFmpegPlayerState) -> Void)? {
        get { stateLock.withLock { _onStateChanged } }
        set {
            // Release any previous closure outside `stateLock` to prevent reentrant deadlocks from deinit.
            let previous = stateLock.withLock {
                let old = _onStateChanged
                _onStateChanged = newValue
                return old
            }
            _ = previous
        }
    }

    public var onFinished: (@Sendable (Double) -> Void)? {
        get { stateLock.withLock { _onFinished } }
        set {
            let previous = stateLock.withLock {
                let old = _onFinished
                _onFinished = newValue
                return old
            }
            _ = previous
        }
    }

    public var onError: (@Sendable (Error) -> Void)? {
        get { stateLock.withLock { _onError } }
        set {
            let previous = stateLock.withLock {
                let old = _onError
                _onError = newValue
                return old
            }
            _ = previous
        }
    }

    public var onBufferedDurationChanged: (@Sendable (TimeInterval) -> Void)? {
        get { stateLock.withLock { _onBufferedDurationChanged } }
        set {
            let previous = stateLock.withLock {
                let old = _onBufferedDurationChanged
                _onBufferedDurationChanged = newValue
                return old
            }
            _ = previous
        }
    }

    public init(
        bufferSizeInSeconds: Double = 8.0,
        startupBufferSeconds: Double = 0.15,
        channelMixMode: FFmpegChannelMixMode = .stereo,
        sampleRate: Double = FFmpegStreamPlayer.defaultSampleRate
    ) {
        let resolvedSampleRate: Double = (sampleRate.isFinite && sampleRate >= 8_000 && sampleRate <= 384_000)
            ? sampleRate.rounded()
            : Self.defaultSampleRate
        self.sampleRate = resolvedSampleRate
        self.channelMixMode = channelMixMode
        let fourChannel: Bool
        let initialVocalLevel: Float
        switch channelMixMode {
        case .stereo:
            fourChannel = false
            initialVocalLevel = 1.0
        case .fourChannelSingAlong(let level):
            fourChannel = true
            initialVocalLevel = level.isFinite ? min(1, max(0, level)) : 1.0
        }
        self.isFourChannelSingAlong = fourChannel
        self.decodedChannels = fourChannel ? 4 : 2
        self.scratch4Ch = fourChannel ? UnsafeMutablePointer<Float>.allocate(capacity: 4096 * 4) : nil
        self.renderAudioFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: resolvedSampleRate,
            channels: AVAudioChannelCount(outputChannels),
            interleaved: true
        )!
        let safeBufferSeconds = bufferSizeInSeconds.isFinite ? max(0, bufferSizeInSeconds) : 8.0
        let safeStartupSeconds = startupBufferSeconds.isFinite ? max(0, startupBufferSeconds) : 0.15
        let capFrames = max(8192, Int((resolvedSampleRate * safeBufferSeconds).rounded()))
        self.startupBufferFrames = min(capFrames / 2, max(1024, Int((resolvedSampleRate * safeStartupSeconds).rounded())))
        self.seekReadyFrames = min(capFrames / 2, max(1024, Int((resolvedSampleRate * (2048.0 / 44_100.0)).rounded())))
        self.vocalSmoothingCoeff = Float(1.0 - pow(1.0 - 0.003, 44_100.0 / resolvedSampleRate))
        self.ringBuffer = PCMRingBuffer(capacityFrames: capFrames, channels: self.decodedChannels, sampleRate: resolvedSampleRate)
        guard let ctrl = ff_render_control_create() else {
            self.scratch4Ch?.deallocate()
            fatalError("Failed to allocate FFStreamRenderControl")
        }
        self.renderControl = ctrl
        ff_render_control_set_vocal_volume(ctrl, initialVocalLevel)
        ff_render_control_reset_smoothed_vocal_volume(ctrl, initialVocalLevel)
    }

    deinit {
        stop()
        scratch4Ch?.deallocate()
        ff_render_control_destroy(renderControl)
    }

    public var state: FFmpegPlayerState {
        FFmpegPlayerState(rawRenderState: ff_render_control_get_state(renderControl))
    }

    public var duration: Double {
        stateLock.withLock { _duration }
    }

    public var progress: Double {
        stateLock.withLock { _pendingSeekTarget ?? ff_render_control_get_progress(renderControl) }
    }

    public var isSeeking: Bool {
        let flags = ff_render_control_get_flags(renderControl)
        return (flags & (FF_RENDER_FLAG_IS_SEEKING | FF_RENDER_FLAG_HAS_PENDING_SEEK)) != 0
    }

    public var bufferedDuration: TimeInterval {
        Double(ringBuffer.usedFrames) / sampleRate
    }

    public var hasReachedEOF: Bool {
        (ff_render_control_get_flags(renderControl) & FF_RENDER_FLAG_REACHED_EOF) != 0
    }

    /// Exact remaining playable PCM duration once the decoder has reached EOF and all trailing
    /// frames are buffered in the ring buffer. Returns `nil` before EOF or during seeking.
    public var exactRemainingDuration: TimeInterval? {
        let flags = ff_render_control_get_flags(renderControl)
        guard (flags & FF_RENDER_FLAG_REACHED_EOF) != 0,
              (flags & (FF_RENDER_FLAG_IS_SEEKING | FF_RENDER_FLAG_HAS_PENDING_SEEK | FF_RENDER_FLAG_STOP_REQUESTED)) == 0 else {
            return nil
        }
        return Double(ringBuffer.usedFrames) / sampleRate
    }

    /// Sample-accurate hostTime of the exact sample immediately after the track's final PCM frame,
    /// captured directly from the CoreAudio render callback once EOF has been decoded.
    public var exactEndHostTime: UInt64? {
        let hostTime = ff_render_control_get_exact_end_host_time(renderControl)
        return hostTime > 0 ? hostTime : nil
    }

    /// Render-callback-anchored estimated end hostTime before EOF is reached.
    public var estimatedEndHostTime: UInt64? {
        let hostTime = ff_render_control_get_estimated_end_host_time(renderControl)
        return hostTime > 0 ? hostTime : nil
    }

    public var volume: Float {
        get { ff_render_control_get_volume(renderControl) }
        set { ff_render_control_set_volume(renderControl, min(1, max(0, newValue))) }
    }

    public var vocalVolume: Float {
        get { ff_render_control_get_vocal_volume(renderControl) }
        set {
            let clamped = newValue.isFinite ? min(1, max(0, newValue)) : 1.0
            ff_render_control_set_vocal_volume(renderControl, clamped)
        }
    }

    public var resumeAfterSeek: Bool {
        get { (ff_render_control_get_flags(renderControl) & FF_RENDER_FLAG_WANTS_PLAYING) != 0 }
        set {
            stateLock.withLock {
                ff_render_control_set_flags(renderControl, FF_RENDER_FLAG_WANTS_PLAYING, newValue)
            }
        }
    }

    public func play(
        url: URL,
        headers: [String: String] = [:],
        initialPosition: Double = 0,
        startPlaying: Bool = true,
        cacheConfig: StreamCacheConfiguration = .init()
    ) {
        stop()

        let source: any FFmpegMediaSource = url.isFileURL
            ? LocalFileMediaSource(url: url)
            : ChunkedHTTPMediaSource(url: url, headers: headers, cacheConfig: cacheConfig)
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
            self._isOpened = false
            self._duration = 0
            self._pendingSeekTarget = startPos > 0 ? startPos : nil
            self._seekEpoch &+= 1

            var initialFlags: UInt32 = 0
            if startPlaying { initialFlags |= FF_RENDER_FLAG_WANTS_PLAYING }
            if startPos > 0 {
                initialFlags |= FF_RENDER_FLAG_IS_SEEKING | FF_RENDER_FLAG_HAS_PENDING_SEEK
            }
            ff_render_control_clear_events(renderControl)
            ff_render_control_replace_flags(renderControl, initialFlags)
            ff_render_control_set_progress(renderControl, startPos)
            ff_render_control_set_duration(renderControl, 0)
            ff_render_control_set_exact_end_host_time(renderControl, 0)
            ff_render_control_set_estimated_end_host_time(renderControl, 0)
            ff_render_control_reset_smoothed_vocal_volume(renderControl, ff_render_control_get_vocal_volume(renderControl))
            ff_render_control_set_state(renderControl, FF_RENDER_STATE_BUFFERING)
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

    /// The external renderer can hold its queued audio without pausing or seeking the deck.
    public func setOutputHeld(_ held: Bool) {
        decodeCondition.lock()
        outputHeld = held
        decodeCondition.broadcast()
        decodeCondition.unlock()
    }

    public func pause() {
        var shouldNotify = false
        stateLock.withLock {
            ff_render_control_set_flags(renderControl, FF_RENDER_FLAG_WANTS_PLAYING, false)
            ff_render_control_clear_events_mask(renderControl, FF_RENDER_EVENT_PLAYING | FF_RENDER_EVENT_BUFFERING)
            ff_render_control_set_exact_end_host_time(renderControl, 0)
            ff_render_control_set_estimated_end_host_time(renderControl, 0)
            let cur = FFmpegPlayerState(rawRenderState: ff_render_control_get_state(renderControl))
            if cur == .playing || cur == .buffering {
                ff_render_control_set_state(renderControl, FF_RENDER_STATE_PAUSED)
                shouldNotify = true
            }
        }
        if shouldNotify { notifyState(.paused) }
    }

    public func resume() {
        var nextState: FFmpegPlayerState?
        stateLock.withLock {
            let cur = FFmpegPlayerState(rawRenderState: ff_render_control_get_state(renderControl))
            guard cur != .stopped, cur != .error, cur != .idle else { return }
            ff_render_control_set_flags(renderControl, FF_RENDER_FLAG_WANTS_PLAYING, true)
            let flags = ff_render_control_get_flags(renderControl)
            let waitingSeek = (flags & FF_RENDER_FLAG_WAITING_AFTER_SEEK) != 0
            let reachedEOF = (flags & FF_RENDER_FLAG_REACHED_EOF) != 0
            let isSeekingNow = (flags & (FF_RENDER_FLAG_IS_SEEKING | FF_RENDER_FLAG_HAS_PENDING_SEEK)) != 0
            let hasFrames = ringBuffer.usedFrames >= (waitingSeek ? seekReadyFrames : startupBufferFrames) || reachedEOF
            if !isSeekingNow, _pendingSeekTarget == nil, hasFrames {
                ff_render_control_set_state(renderControl, FF_RENDER_STATE_PLAYING)
                nextState = .playing
            } else if cur == .paused {
                ff_render_control_set_state(renderControl, FF_RENDER_STATE_BUFFERING)
                nextState = .buffering
            }
        }
        if let nextState { notifyState(nextState) }
        signalDecodeThread()
    }

    public func seek(to seconds: Double, resumeAfterSeek: Bool = true) {
        let target = seconds.isFinite ? max(0, seconds) : 0
        let (src, canInterrupt, epoch) = stateLock.withLock { () -> ((any FFmpegMediaSource)?, Bool, UInt64) in
            let flags = ff_render_control_get_flags(renderControl)
            guard (flags & FF_RENDER_FLAG_STOP_REQUESTED) == 0, let dec = decoder else { return (nil, false, 0) }
            _seekEpoch &+= 1
            let currentEpoch = _seekEpoch
            _pendingSeekTarget = target

            var nextFlags: UInt32 = FF_RENDER_FLAG_IS_SEEKING
                | FF_RENDER_FLAG_HAS_PENDING_SEEK
                | FF_RENDER_FLAG_WAITING_AFTER_SEEK
            if resumeAfterSeek { nextFlags |= FF_RENDER_FLAG_WANTS_PLAYING }

            // Atomically gate rendering before flushing ringBuffer so RT callback immediately outputs silence.
            ff_render_control_clear_events(renderControl)
            ff_render_control_replace_flags(renderControl, nextFlags)
            ff_render_control_set_state(renderControl, FF_RENDER_STATE_BUFFERING)
            ff_render_control_set_progress(renderControl, target)
            ff_render_control_set_exact_end_host_time(renderControl, 0)
            ff_render_control_set_estimated_end_host_time(renderControl, 0)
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
        let src = stateLock.withLock { () -> (any FFmpegMediaSource)? in
            _sessionID &+= 1
            let stoppedSessionID = _sessionID
            _isOpened = false
            _pendingSeekTarget = nil
            ff_render_control_clear_events(renderControl)
            ff_render_control_replace_flags(renderControl, FF_RENDER_FLAG_STOP_REQUESTED)
            ff_render_control_set_exact_end_host_time(renderControl, 0)
            ff_render_control_set_estimated_end_host_time(renderControl, 0)
            ff_render_control_set_state(renderControl, FF_RENDER_STATE_STOPPED)
            ringBuffer.reset(ptsSeconds: 0, sessionID: stoppedSessionID)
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
        setOutputHeld(false)
    }

    // MARK: - Real-Time Audio Render (called on Core Audio I/O thread — ZERO locks, ZERO heap allocs, ZERO dispatches)

    public func renderExternal(
        inNumberFrames: UInt32,
        ioData: UnsafeMutablePointer<AudioBufferList>,
        sliceStartHostTime: UInt64 = 0,
        hostTicksPerSecond: Double = 0
    ) -> OSStatus {
        let bufferList = UnsafeMutableAudioBufferListPointer(ioData)
        guard let rawData = bufferList.first?.mData else { return noErr }
        let outFloats = rawData.assumingMemoryBound(to: Float.self)
        let requested = Int(inNumberFrames)
        let totalSamples = requested * outputChannels

        let rawState = ff_render_control_get_state(renderControl)
        let flags = ff_render_control_get_flags(renderControl)
        let stopRequested = (flags & FF_RENDER_FLAG_STOP_REQUESTED) != 0
        let wantsPlay = (flags & FF_RENDER_FLAG_WANTS_PLAYING) != 0
        let isSeekingBeforeRead = (flags & (FF_RENDER_FLAG_IS_SEEKING | FF_RENDER_FLAG_HAS_PENDING_SEEK)) != 0

        let canRender = !stopRequested && !isSeekingBeforeRead && (
            rawState == FF_RENDER_STATE_PLAYING
            || (rawState == FF_RENDER_STATE_BUFFERING && wantsPlay)
        )
        guard canRender else {
            memset(outFloats, 0, totalSamples * MemoryLayout<Float>.size)
            return noErr
        }

        if rawState == FF_RENDER_STATE_BUFFERING {
            let used = ringBuffer.usedFrames
            let waitingSeek = (flags & FF_RENDER_FLAG_WAITING_AFTER_SEEK) != 0
            let eofReached = (flags & FF_RENDER_FLAG_REACHED_EOF) != 0
            let threshold = waitingSeek ? seekReadyFrames : startupBufferFrames
            guard used >= threshold || (eofReached && used > 0) else {
                memset(outFloats, 0, totalSamples * MemoryLayout<Float>.size)
                return noErr
            }
            if ff_render_control_cas_state(renderControl, FF_RENDER_STATE_BUFFERING, FF_RENDER_STATE_PLAYING) {
                ff_render_control_set_flags(renderControl, FF_RENDER_FLAG_WAITING_AFTER_SEEK, false)
                ff_render_control_post_events(renderControl, FF_RENDER_EVENT_PLAYING, 0)
            }
        }

        let preReadFlags = ff_render_control_get_flags(renderControl)
        let seekingAtReadStart = (preReadFlags & (FF_RENDER_FLAG_IS_SEEKING | FF_RENDER_FLAG_HAS_PENDING_SEEK | FF_RENDER_FLAG_STOP_REQUESTED)) != 0
        if seekingAtReadStart {
            memset(outFloats, 0, totalSamples * MemoryLayout<Float>.size)
            return noErr
        }

        let vol = ff_render_control_get_volume(renderControl)
        var newPTS: Double = 0
        var remaining: Int32 = 0
        let framesRead: Int

        if isFourChannelSingAlong, let scratch = scratch4Ch {
            let targetVocal = ff_render_control_get_vocal_volume(renderControl)
            var smoothed = ff_render_control_get_smoothed_vocal_volume(renderControl)
            let smoothingCoeff = vocalSmoothingCoeff
            var totalRead = 0
            while totalRead < requested {
                let chunkLimit = min(scratchCapacityFrames, requested - totalRead)
                var chunkPTS: Double = 0
                var chunkRemaining: Int32 = 0
                let chunkRead = ringBuffer.read(into: scratch, count: chunkLimit, newPTS: &chunkPTS, remaining: &chunkRemaining)
                if chunkRead <= 0 {
                    remaining = chunkRemaining
                    break
                }
                let dstBase = totalRead * outputChannels
                for f in 0..<chunkRead {
                    let srcBase = f * 4
                    let accL = scratch[srcBase + 0]
                    let accR = scratch[srcBase + 1]
                    let vocL = scratch[srcBase + 2]
                    let vocR = scratch[srcBase + 3]
                    smoothed += (targetVocal - smoothed) * smoothingCoeff
                    outFloats[dstBase + f * 2 + 0] = (accL + smoothed * vocL) * vol
                    outFloats[dstBase + f * 2 + 1] = (accR + smoothed * vocR) * vol
                }
                totalRead += chunkRead
                newPTS = chunkPTS
                remaining = chunkRemaining
                if chunkRead < chunkLimit || chunkRemaining == 0 {
                    break
                }
            }
            ff_render_control_set_smoothed_vocal_volume(renderControl, smoothed)
            framesRead = totalRead
        } else {
            framesRead = ringBuffer.read(into: outFloats, count: requested, newPTS: &newPTS, remaining: &remaining)
            if vol < 0.999, framesRead > 0 {
                let sampleCount = framesRead * outputChannels
                for i in 0..<sampleCount {
                    outFloats[i] *= vol
                }
            }
        }

        if framesRead < requested {
            let zeroStart = framesRead * outputChannels
            let zeroCount = (requested - framesRead) * outputChannels
            memset(outFloats + zeroStart, 0, zeroCount * MemoryLayout<Float>.size)
        }

        if framesRead > 0 {
            let postFlags = ff_render_control_get_flags(renderControl)
            if !seekingAtReadStart && (postFlags & (FF_RENDER_FLAG_IS_SEEKING | FF_RENDER_FLAG_HAS_PENDING_SEEK | FF_RENDER_FLAG_STOP_REQUESTED)) == 0 {
                ff_render_control_set_progress(renderControl, newPTS)
                if sliceStartHostTime > 0, hostTicksPerSecond > 0 {
                    if (postFlags & FF_RENDER_FLAG_REACHED_EOF) != 0 {
                        let totalRemainingFrames = Double(framesRead + Int(remaining))
                        let exactEnd = sliceStartHostTime &+ UInt64((totalRemainingFrames / sampleRate * hostTicksPerSecond).rounded())
                        ff_render_control_set_exact_end_host_time(renderControl, exactEnd)
                        ff_render_control_set_estimated_end_host_time(renderControl, exactEnd)
                    } else {
                        ff_render_control_set_exact_end_host_time(renderControl, 0)
                        let dur = ff_render_control_get_duration(renderControl)
                        if dur > newPTS {
                            let estRemainingSeconds = Double(framesRead) / sampleRate + (dur - newPTS)
                            let estEnd = sliceStartHostTime &+ UInt64((estRemainingSeconds * hostTicksPerSecond).rounded())
                            ff_render_control_set_estimated_end_host_time(renderControl, estEnd)
                        }
                    }
                }
            }
        }

        if remaining == 0 {
            let postFlags = ff_render_control_get_flags(renderControl)
            let postStop = (postFlags & FF_RENDER_FLAG_STOP_REQUESTED) != 0
            let postEOF = (postFlags & FF_RENDER_FLAG_REACHED_EOF) != 0
            if !postStop && postEOF {
                if ff_render_control_test_and_set_flag(renderControl, FF_RENDER_FLAG_EOF_NOTIFIED) {
                    ff_render_control_set_flags(renderControl, FF_RENDER_FLAG_WANTS_PLAYING, false)
                    ff_render_control_set_state(renderControl, FF_RENDER_STATE_STOPPED)
                    let finishPos = ff_render_control_get_progress(renderControl)
                    ff_render_control_post_events(renderControl, FF_RENDER_EVENT_FINISHED, finishPos)
                }
            } else if !postStop && wantsPlay && framesRead == 0
                        && (postFlags & (FF_RENDER_FLAG_IS_SEEKING | FF_RENDER_FLAG_HAS_PENDING_SEEK)) == 0 {
                if ff_render_control_cas_state(renderControl, FF_RENDER_STATE_PLAYING, FF_RENDER_STATE_BUFFERING) {
                    ff_render_control_post_events(renderControl, FF_RENDER_EVENT_BUFFERING, 0)
                }
            }
        }

        return noErr
    }

    // MARK: - Background Decode Loop

    private func drainRenderEvents(sessionID: UInt64) {
        guard isSessionActive(sessionID) else { return }
        var finishedPTS: Double = 0
        let events = ff_render_control_take_events(renderControl, &finishedPTS)
        guard events != 0 else { return }
        let currentState = FFmpegPlayerState(rawRenderState: ff_render_control_get_state(renderControl))
        if (events & FF_RENDER_EVENT_PLAYING) != 0, currentState == .playing {
            notifyState(.playing)
        }
        if (events & FF_RENDER_EVENT_BUFFERING) != 0, currentState == .buffering {
            notifyState(.buffering)
        }
        if (events & FF_RENDER_EVENT_FINISHED) != 0 {
            notifyState(.stopped)
            let cb = stateLock.withLock { _onFinished }
            if let cb {
                DispatchQueue.main.async { cb(finishedPTS) }
            }
        }
    }

    private func runDecodeLoop(sessionID: UInt64, decoder: OpaquePointer, source: any FFmpegMediaSource, initialPosition: Double) {
        let box = MediaSourceBox(source)
        let opaque = Unmanaged.passRetained(box).toOpaque()
        defer {
            drainRenderEvents(sessionID: sessionID)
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
            Unmanaged<MediaSourceBox>.fromOpaque(opaque).release()
        }

        var durationSeconds: Double = 0
        let openStatus = ff_audio_open(
            decoder,
            ffmpegReadCallback,
            ffmpegSeekCallback,
            opaque,
            Int32(sampleRate),
            Int32(decodedChannels),
            &durationSeconds
        )

        if !isSessionActive(sessionID) { return }

        guard openStatus == 0 else {
            reportError(FFmpegAudioError.openFailed(openStatus), sessionID: sessionID)
            return
        }

        let stillActive = stateLock.withLock { () -> Bool in
            let flags = ff_render_control_get_flags(renderControl)
            guard (flags & FF_RENDER_FLAG_STOP_REQUESTED) == 0, _sessionID == sessionID else { return false }
            _isOpened = true
            _duration = durationSeconds
            ff_render_control_set_duration(renderControl, durationSeconds)
            return true
        }
        guard stillActive else { return }

        let decodeChunkFrames = 4096
        let pcmBuffer = UnsafeMutablePointer<Float>.allocate(capacity: decodeChunkFrames * decodedChannels)
        defer { pcmBuffer.deallocate() }
        var needsSeekProgressSync = false

        while isSessionActive(sessionID) {
            drainRenderEvents(sessionID: sessionID)

            // 1. Process any pending seek request immediately.
            if let (rawSeekTarget, epoch) = takePendingSeek(sessionID: sessionID) {
                let seekTarget = durationSeconds > 0.5
                    ? min(max(0, rawSeekTarget), max(0, durationSeconds - 0.25))
                    : max(0, rawSeekTarget)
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
                    let flags = ff_render_control_get_flags(renderControl)
                    if (flags & FF_RENDER_FLAG_STOP_REQUESTED) == 0, _sessionID == sessionID, _pendingSeekTarget == nil {
                        ff_render_control_set_progress(renderControl, seekTarget)
                        ff_render_control_set_flags(renderControl, FF_RENDER_FLAG_IS_SEEKING, false)
                    }
                }
                needsSeekProgressSync = true
            }

            // 2. Wait for space in PCM ring buffer (or wake immediately on seek/stop), draining RT events promptly.
            if ringBuffer.freeFrames < decodeChunkFrames {
                decodeCondition.lock()
                while ringBuffer.freeFrames < decodeChunkFrames && isSessionActive(sessionID) && !hasPendingSeek(sessionID: sessionID) {
                    decodeCondition.wait(until: Date().addingTimeInterval(0.015))
                    decodeCondition.unlock()
                    drainRenderEvents(sessionID: sessionID)
                    decodeCondition.lock()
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
                needsSeekProgressSync = false
                var eofTransition: FFmpegPlayerState?
                let accepted = stateLock.withLock { () -> Bool in
                    let flags = ff_render_control_get_flags(renderControl)
                    guard (flags & FF_RENDER_FLAG_STOP_REQUESTED) == 0, _sessionID == sessionID else { return false }
                    ff_render_control_set_flags(renderControl, FF_RENDER_FLAG_IS_SEEKING, false)
                    ff_render_control_set_flags(renderControl, FF_RENDER_FLAG_REACHED_EOF, true)
                    let cur = FFmpegPlayerState(rawRenderState: ff_render_control_get_state(renderControl))
                    if cur == .buffering, _pendingSeekTarget == nil {
                        ff_render_control_set_flags(renderControl, FF_RENDER_FLAG_WAITING_AFTER_SEEK, false)
                        let wantsPlay = (ff_render_control_get_flags(renderControl) & FF_RENDER_FLAG_WANTS_PLAYING) != 0
                        if wantsPlay {
                            ff_render_control_set_state(renderControl, FF_RENDER_STATE_PLAYING)
                            eofTransition = .playing
                        } else {
                            ff_render_control_set_state(renderControl, FF_RENDER_STATE_PAUSED)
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
                notifyBufferedDuration(buffered)
                // Stay alive until stopped or user seeks back from EOF, draining RT finish events within ~15ms.
                decodeCondition.lock()
                while isSessionActive(sessionID) && !hasPendingSeek(sessionID: sessionID) {
                    decodeCondition.wait(until: Date().addingTimeInterval(0.015))
                    decodeCondition.unlock()
                    drainRenderEvents(sessionID: sessionID)
                    decodeCondition.lock()
                }
                decodeCondition.unlock()
                continue
            }
            if readStatus != FF_AUDIO_OK {
                if !waitForBufferedDrainBeforeError(sessionID: sessionID) {
                    continue
                }
                reportError(FFmpegAudioError.decodeFailed(readStatus), sessionID: sessionID)
                return
            }

            if framesRead > 0 {
                if needsSeekProgressSync {
                    needsSeekProgressSync = false
                    if ptsSeconds.isFinite, ptsSeconds >= 0 {
                        stateLock.withLock {
                            let flags = ff_render_control_get_flags(renderControl)
                            if (flags & FF_RENDER_FLAG_STOP_REQUESTED) == 0,
                               _sessionID == sessionID,
                               _pendingSeekTarget == nil {
                                ff_render_control_set_progress(renderControl, ptsSeconds)
                            }
                        }
                    }
                }
                var offsetFrames = 0
                let total = Int(framesRead)
                while offsetFrames < total && isSessionActive(sessionID) && !hasPendingSeek(sessionID: sessionID) {
                    let written = ringBuffer.write(
                        frames: pcmBuffer + offsetFrames * decodedChannels,
                        count: total - offsetFrames,
                        ptsSeconds: ptsSeconds + Double(offsetFrames) / sampleRate,
                        sessionID: sessionID
                    )
                    if written > 0 {
                        offsetFrames += written
                    } else {
                        drainRenderEvents(sessionID: sessionID)
                        decodeCondition.lock()
                        decodeCondition.wait(until: Date().addingTimeInterval(0.015))
                        decodeCondition.unlock()
                    }
                }

                if !isSessionActive(sessionID) || hasPendingSeek(sessionID: sessionID) { continue }

                let buffered = bufferedDuration
                notifyBufferedDuration(buffered)

                // Transition out of `.buffering` as soon as enough PCM frames are ready,
                // without depending solely on Core Audio render callbacks to wake state transitions.
                var transitionedState: FFmpegPlayerState?
                stateLock.withLock {
                    let flags = ff_render_control_get_flags(renderControl)
                    guard (flags & FF_RENDER_FLAG_STOP_REQUESTED) == 0, _sessionID == sessionID,
                          (flags & (FF_RENDER_FLAG_IS_SEEKING | FF_RENDER_FLAG_HAS_PENDING_SEEK)) == 0,
                          _pendingSeekTarget == nil else { return }
                    let cur = FFmpegPlayerState(rawRenderState: ff_render_control_get_state(renderControl))
                    guard cur == .buffering else { return }
                    let waitingSeek = (flags & FF_RENDER_FLAG_WAITING_AFTER_SEEK) != 0
                    let wantsPlay = (flags & FF_RENDER_FLAG_WANTS_PLAYING) != 0
                    let threshold = waitingSeek ? seekReadyFrames : startupBufferFrames
                    if wantsPlay {
                        if ringBuffer.usedFrames >= threshold {
                            if ff_render_control_cas_state(renderControl, FF_RENDER_STATE_BUFFERING, FF_RENDER_STATE_PLAYING) {
                                ff_render_control_set_flags(renderControl, FF_RENDER_FLAG_WAITING_AFTER_SEEK, false)
                                transitionedState = .playing
                            }
                        }
                    } else if ringBuffer.usedFrames >= seekReadyFrames {
                        if ff_render_control_cas_state(renderControl, FF_RENDER_STATE_BUFFERING, FF_RENDER_STATE_PAUSED) {
                            ff_render_control_set_flags(renderControl, FF_RENDER_FLAG_WAITING_AFTER_SEEK, false)
                            transitionedState = .paused
                        }
                    }
                }
                if let transitionedState {
                    notifyState(transitionedState)
                }
            }
        }
    }

    private func waitForBufferedDrainBeforeError(sessionID: UInt64) -> Bool {
        let currentState = FFmpegPlayerState(rawRenderState: ff_render_control_get_state(renderControl))
        guard (currentState == .playing || currentState == .paused), ringBuffer.usedFrames > 0 else {
            return isSessionActive(sessionID) && !hasPendingSeek(sessionID: sessionID)
        }

        var lastUsed = ringBuffer.usedFrames
        var lastDrainAt = ProcessInfo.processInfo.systemUptime
        let stallTimeout: TimeInterval = 0.35

        decodeCondition.lock()
        defer { decodeCondition.unlock() }
        while isSessionActive(sessionID) && !hasPendingSeek(sessionID: sessionID) {
            let curFlags = ff_render_control_get_flags(renderControl)
            let curWantsPlay = (curFlags & FF_RENDER_FLAG_WANTS_PLAYING) != 0
            let used = ringBuffer.usedFrames
            if used <= 0 { break }
            if outputHeld || !curWantsPlay {
                // A held output or paused deck intentionally stops consuming PCM.
                decodeCondition.wait()
                lastDrainAt = ProcessInfo.processInfo.systemUptime
                continue
            }
            let now = ProcessInfo.processInfo.systemUptime
            if used < lastUsed {
                lastUsed = used
                lastDrainAt = now
            } else if now - lastDrainAt >= stallTimeout {
                break
            }
            decodeCondition.wait(until: Date().addingTimeInterval(0.015))
            decodeCondition.unlock()
            drainRenderEvents(sessionID: sessionID)
            decodeCondition.lock()
        }
        return isSessionActive(sessionID) && !hasPendingSeek(sessionID: sessionID)
    }

    private func isSessionActive(_ sessionID: UInt64) -> Bool {
        stateLock.withLock {
            let flags = ff_render_control_get_flags(renderControl)
            return (flags & FF_RENDER_FLAG_STOP_REQUESTED) == 0 && _sessionID == sessionID
        }
    }

    private func hasPendingSeek(sessionID: UInt64) -> Bool {
        stateLock.withLock {
            let flags = ff_render_control_get_flags(renderControl)
            return (flags & FF_RENDER_FLAG_STOP_REQUESTED) == 0 && _sessionID == sessionID && _pendingSeekTarget != nil
        }
    }

    private func takePendingSeek(sessionID: UInt64) -> (Double, UInt64)? {
        stateLock.withLock {
            let flags = ff_render_control_get_flags(renderControl)
            guard (flags & FF_RENDER_FLAG_STOP_REQUESTED) == 0, _sessionID == sessionID, let target = _pendingSeekTarget else { return nil }
            _pendingSeekTarget = nil
            ff_render_control_set_flags(renderControl, FF_RENDER_FLAG_HAS_PENDING_SEEK, false)
            return (target, _seekEpoch)
        }
    }

    private func signalDecodeThread() {
        decodeCondition.lock()
        decodeCondition.broadcast()
        decodeCondition.unlock()
    }

    private func notifyBufferedDuration(_ duration: TimeInterval) {
        let cb = stateLock.withLock { _onBufferedDurationChanged }
        cb?(duration)
    }

    private func notifyState(_ newState: FFmpegPlayerState) {
        let cb = stateLock.withLock { _onStateChanged }
        if let cb {
            DispatchQueue.main.async { cb(newState) }
        }
    }

    private func reportError(_ error: Error, sessionID: UInt64? = nil) {
        let shouldReport = stateLock.withLock { () -> Bool in
            let flags = ff_render_control_get_flags(renderControl)
            if let sessionID, (flags & FF_RENDER_FLAG_STOP_REQUESTED) != 0 || _sessionID != sessionID {
                return false
            }
            ff_render_control_set_flags(renderControl, FF_RENDER_FLAG_WANTS_PLAYING | FF_RENDER_FLAG_IS_SEEKING | FF_RENDER_FLAG_HAS_PENDING_SEEK, false)
            ff_render_control_set_state(renderControl, FF_RENDER_STATE_ERROR)
            return true
        }
        guard shouldReport else { return }
        notifyState(.error)
        let cb = stateLock.withLock { _onError }
        if let cb {
            DispatchQueue.main.async { cb(error) }
        }
    }
}

private func ffmpegReadCallback(
    opaque: UnsafeMutableRawPointer?,
    buf: UnsafeMutablePointer<UInt8>?,
    bufSize: Int32
) -> Int32 {
    guard let opaque, let buf, bufSize > 0 else { return -1 }
    let box = Unmanaged<MediaSourceBox>.fromOpaque(opaque).takeUnretainedValue()
    return box.source.read(into: buf, maxBytes: Int(bufSize))
}

private func ffmpegSeekCallback(
    opaque: UnsafeMutableRawPointer?,
    offset: Int64,
    whence: Int32
) -> Int64 {
    guard let opaque else { return -1 }
    let box = Unmanaged<MediaSourceBox>.fromOpaque(opaque).takeUnretainedValue()
    return box.source.seek(offset: offset, whence: whence)
}
