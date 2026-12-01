//
//  Created by Dimitrios Chatzieleftheriou on 10/06/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import AVFoundation
import CoreAudio

var maxFramesPerSlice: AVAudioFrameCount = 8192

final class AudioRendererContext {
    let lock = UnfairLock()

    let bufferContext: BufferContext

    let audioBuffer: AudioBuffer
    let inOutAudioBufferList: UnsafeMutablePointer<AudioBufferList>

    private let renderStorage: UnsafeMutableRawPointer
    private var decoderWaiter: DispatchSemaphore?
    private(set) var bufferGeneration = 0
    var bufferedFramesDidChange: (@Sendable (TimeInterval) -> Void)?

    let framesRequiredToStartPlaying: Double
    let framesRequiredAfterRebuffering: Double
    let framesRequiredForDataAfterSeekPlaying: Double

    let waitingForDataAfterSeekFrameCount = Atomic<Int32>(0)

    private let configuration: AudioPlayerConfiguration

    init(configuration: AudioPlayerConfiguration, outputAudioFormat: AVAudioFormat) {
        self.configuration = configuration

        let canonicalStream = outputAudioFormat.basicStreamDescription

        framesRequiredToStartPlaying = Double(canonicalStream.mSampleRate) * Double(configuration.secondsRequiredToStartPlaying)
        framesRequiredAfterRebuffering = Double(canonicalStream.mSampleRate) * Double(configuration.secondsRequiredToStartPlayingAfterBufferUnderrun)
        framesRequiredForDataAfterSeekPlaying = Double(canonicalStream.mSampleRate) * Double(configuration.gracePeriodAfterSeekInSeconds)

        let dataByteSize = Int(canonicalStream.mSampleRate * configuration.bufferSizeInSeconds) * Int(canonicalStream.mBytesPerFrame)
        inOutAudioBufferList = allocateBufferList(dataByteSize: dataByteSize)

        inOutAudioBufferList[0].mBuffers.mNumberChannels = canonicalStream.mChannelsPerFrame
        audioBuffer = inOutAudioBufferList[0].mBuffers
        let renderSize = Int(maxFramesPerSlice * canonicalStream.mBytesPerFrame)
        renderStorage = .allocate(byteCount: renderSize, alignment: MemoryLayout<Float>.alignment)
        inOutAudioBufferList[0].mBuffers.mData = renderStorage
        inOutAudioBufferList[0].mBuffers.mDataByteSize = UInt32(renderSize)

        let bufferTotalFrameCount = UInt32(dataByteSize) / canonicalStream.mBytesPerFrame

        bufferContext = BufferContext(sizeInBytes: canonicalStream.mBytesPerFrame,
                                      totalFrameCount: bufferTotalFrameCount)
    }

    deinit {
        inOutAudioBufferList.deallocate()
        audioBuffer.mData?.deallocate()
        renderStorage.deallocate()
    }

    /// Called by the serialized decoder. Check cancellation and register for a
    /// wakeup atomically with the free-space check. Sleep outside the ring lock.
    func waitForFreeFrames(unless cancelled: () -> Bool) -> (count: UInt32, generation: Int)? {
        while true {
            lock.lock()
            if cancelled() {
                lock.unlock()
                return nil
            }
            let freeFrames = bufferContext.totalFrameCount - bufferContext.frameUsedCount
            if freeFrames > 0 {
                let result = (freeFrames, bufferGeneration)
                lock.unlock()
                return result
            }
            let waiter = DispatchSemaphore(value: 0)
            decoderWaiter = waiter
            lock.unlock()
            waiter.wait()
        }
    }

    /// Called under the ring lock; signal the returned waiter after unlocking.
    func takeDecoderWaiter() -> DispatchSemaphore? {
        defer { decoderWaiter = nil }
        return decoderWaiter
    }

    func wakeDecoder() {
        let waiter = lock.withLock { takeDecoderWaiter() }
        waiter?.signal()
    }

    func resetBuffers(whileLocked resetEntry: () -> Void = {}) {
        let waiter = lock.withLock {
            resetEntry()
            bufferContext.reset()
            bufferGeneration &+= 1
            return takeDecoderWaiter()
        }
        waiter?.signal()
    }

    /// Copies and commits PCM against the current ring indices. The caller holds the ring lock.
    func appendFrames(from input: UnsafeRawPointer, count: UInt32) {
        let buffer = bufferContext
        precondition(count <= buffer.totalFrameCount - buffer.frameUsedCount)
        let end = buffer.end
        let first = min(count, buffer.totalFrameCount - end)
        let frameBytes = Int(buffer.sizeInBytes)
        let data = audioBuffer.mData!
        memcpy(data + Int(end) * frameBytes, input, Int(first) * frameBytes)
        if first < count {
            memcpy(data, input + Int(first) * frameBytes, Int(count - first) * frameBytes)
        }
        buffer.frameUsedCount += count
    }

    /// Reads and consumes PCM as one operation. The caller holds the ring lock.
    func copyFrames(to output: UnsafeMutableRawPointer, count: UInt32, muted: Bool) -> UInt32 {
        let buffer = bufferContext
        let count = min(count, buffer.frameUsedCount)
        guard count > 0 else { return 0 }
        let start = buffer.frameStartIndex
        let first = min(count, buffer.totalFrameCount - start)
        let frameBytes = Int(buffer.sizeInBytes)
        let data = audioBuffer.mData!
        if muted {
            memset(output, 0, Int(count) * frameBytes)
        } else {
            memcpy(output, data + Int(start) * frameBytes, Int(first) * frameBytes)
            if first < count {
                memcpy(output + Int(first) * frameBytes, data, Int(count - first) * frameBytes)
            }
        }
        buffer.frameStartIndex = (start + count) % buffer.totalFrameCount
        buffer.frameUsedCount -= count
        return count
    }
}
/// Allocates a buffer list
///
/// - parameter dataByteSize: An `Int` value indicating the size that the buffer will hold
/// - Returns: An `UnsafeMutablePointer<AudioBufferList>` object
private func allocateBufferList(dataByteSize: Int) -> UnsafeMutablePointer<AudioBufferList> {
    let _bufferList = AudioBufferList.allocate(maximumBuffers: 1)

    _bufferList[0].mDataByteSize = UInt32(dataByteSize)
    let alignment = MemoryLayout<UInt8>.alignment
    let mData = UnsafeMutableRawPointer.allocate(byteCount: dataByteSize, alignment: alignment)
    _bufferList[0].mData = mData
    _bufferList[0].mNumberChannels = 2

    return _bufferList.unsafeMutablePointer
}
