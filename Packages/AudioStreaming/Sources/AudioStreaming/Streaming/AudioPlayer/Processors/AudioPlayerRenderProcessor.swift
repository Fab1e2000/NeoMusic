//
//  Created by Dimitrios Chatzieleftheriou on 18/06/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//
//  Inspired by Thong Nguyen's StreamingKit. All rights reserved.
//

import AVFoundation

final class AudioPlayerRenderProcessor: NSObject {
    /// The AVAudioEngine's `AVAudioEngineManualRenderingBlock` render block from manual rendering
    var renderBlock: AVAudioEngineManualRenderingBlock?

    /// A block that notifies if the audio entry has finished playing
    var audioFinishedPlaying: ((_ entry: AudioEntry?) -> Void)?

    private let playerContext: AudioPlayerContext
    private let rendererContext: AudioRendererContext
    private let outputAudioFormat: AudioStreamBasicDescription

    init(playerContext: AudioPlayerContext,
         rendererContext: AudioRendererContext,
         outputAudioFormat: AudioStreamBasicDescription)
    {
        self.playerContext = playerContext
        self.rendererContext = rendererContext
        self.outputAudioFormat = outputAudioFormat
    }

    func attachCallback(on player: AVAudioUnit, audioFormat: AVAudioFormat) {
        if player.auAudioUnit.inputBusses.count > 0 {
            do {
                try player.auAudioUnit.inputBusses[0].setFormat(audioFormat)
            } catch {
                Logger.error("Player auAudioUnit inputbus failure %@",
                             category: .audioRendering,
                             args: error.localizedDescription)
            }
        }
        // set the max frames to render
        player.auAudioUnit.maximumFramesToRender = maxFramesPerSlice

        // sets the render provider callback
        player.auAudioUnit.outputProvider = renderProvider
    }

    /// Provides data to the audio engine
    ///
    /// - parameter inNumberFrames: An `AVAudioFrameCount` provided by the `AudioEngine` instance
    /// - returns An optional `UnsafePointer` of `AudioBufferList`
    func inRender(inNumberFrames: AVAudioFrameCount) -> UnsafePointer<AudioBufferList>? {
        let isMuted = playerContext.muted.value
        rendererContext.lock.lock()
        let (playingEntry, readingEntry) = playerContext.entriesLock.withLock {
            (playerContext.audioPlayingEntry, playerContext.audioReadingEntry)
        }
        let state = playerContext.internalState
        var waitForBuffer = false
        var bufferList = rendererContext.inOutAudioBufferList[0]
        let bufferContext = rendererContext.bufferContext
        let frameSizeInBytes = bufferContext.sizeInBytes
        let used = bufferContext.frameUsedCount

        if let playingEntry = playingEntry {
            playingEntry.lock.lock()
            let framesState = playingEntry.framesState
            playingEntry.lock.unlock()

            if state == .waitingForData {
                var requiredFramesToStart = rendererContext.framesRequiredToStartPlaying
                if framesState.lastFrameQueued >= 0 {
                    requiredFramesToStart = min(requiredFramesToStart, Double(framesState.lastFrameQueued))
                }

                if readingEntry === playingEntry, framesState.queued < Int(requiredFramesToStart)
                {
                    waitForBuffer = true
                }
            } else if state == .rebuffering {
                var requiredFramesToStart = rendererContext.framesRequiredAfterRebuffering
                if framesState.lastFrameQueued >= 0 {
                    requiredFramesToStart = min(requiredFramesToStart, Double(framesState.lastFrameQueued - framesState.queued))
                }
                if used < Int(requiredFramesToStart) {
                    waitForBuffer = true
                }
            } else if state == .waitingForDataAfterSeek {
                var requiredFramesToStart = 1024
                if framesState.lastFrameQueued >= 0 {
                    requiredFramesToStart = min(requiredFramesToStart, framesState.lastFrameQueued - framesState.queued)
                }
                if used < requiredFramesToStart {
                    waitForBuffer = true
                }
            }
        }
        // A paused seek keeps its target samples until the host resumes.
        let preparingPausedSeek = state == .waitingForDataAfterSeek && !playerContext.resumeAfterSeek.value
        let output = bufferList.mBuffers.mData
        var totalFramesCopied: UInt32 = 0
        if let output, !waitForBuffer, !preparingPausedSeek, playingEntry != nil,
           state.contains(.running), state != .paused {
            totalFramesCopied = rendererContext.copyFrames(to: output, count: inNumberFrames, muted: isMuted)
        }

        var extraFramesPlayedNotAssigned = 0
        var lastFramePlayed = false
        if let playingEntry {
            playingEntry.lock.withLock {
                var framesPlayed = Int(totalFramesCopied)
                if playingEntry.framesState.lastFrameQueued >= 0 {
                    let remaining = playingEntry.framesState.lastFrameQueued - playingEntry.framesState.played
                    framesPlayed = min(max(remaining, 0), framesPlayed)
                }
                playingEntry.framesState.played += framesPlayed
                extraFramesPlayedNotAssigned = Int(totalFramesCopied) - framesPlayed
                lastFramePlayed = playingEntry.framesState.played == playingEntry.framesState.lastFrameQueued
            }
        }
        let waiter = totalFramesCopied > 0 ? rendererContext.takeDecoderWaiter() : nil
        rendererContext.lock.unlock()
        waiter?.signal()

        if totalFramesCopied > 0, playerContext.internalState != .playing {
            playerContext.setInternalState(to: .playing, when: { $0 == state })
        }
        bufferList.mBuffers.mDataByteSize = frameSizeInBytes * inNumberFrames

        if totalFramesCopied < inNumberFrames {
            let delta = inNumberFrames - totalFramesCopied
            if let mData = bufferList.mBuffers.mData {
                memset(mData + Int(totalFramesCopied * frameSizeInBytes), 0, Int(delta * frameSizeInBytes))
            }

            if !(playingEntry == nil || state == .waitingForDataAfterSeek || state == .waitingForData || state == .rebuffering) {
                if playerContext.internalState != .rebuffering {
                    playerContext.setInternalState(to: .rebuffering, when: {
                        $0 == state && state.contains(.running) && state != .paused
                    })
                }
            }
        }

        guard playingEntry != nil else { return nil }
        if lastFramePlayed {
            playerContext.entriesLock.lock()
            let entry = playerContext.audioPlayingEntry
            playerContext.entriesLock.unlock()
            if lastFramePlayed, playingEntry === entry {
                audioFinishedPlaying?(playingEntry)

                while extraFramesPlayedNotAssigned > 0 {
                    playerContext.entriesLock.lock()
                    let newEntry = playerContext.audioPlayingEntry
                    playerContext.entriesLock.unlock()
                    if let newEntry = newEntry {
                        var framesPlayedForCurrent = extraFramesPlayedNotAssigned

                        newEntry.lock.lock()
                        let framesState = newEntry.framesState
                        if newEntry.framesState.lastFrameQueued > 0 {
                            framesPlayedForCurrent = min(framesState.lastFrameQueued - framesState.played, framesPlayedForCurrent)
                        }

                        newEntry.framesState.played += framesPlayedForCurrent

                        if framesState.played == framesState.lastFrameQueued {
                            newEntry.lock.unlock()
                            audioFinishedPlaying?(newEntry)
                        } else {
                            newEntry.lock.unlock()
                        }

                        extraFramesPlayedNotAssigned -= framesPlayedForCurrent

                    } else {
                        break
                    }
                }
            }
        }

        rendererContext.inOutAudioBufferList[0].mBuffers.mData = bufferList.mBuffers.mData
        rendererContext.inOutAudioBufferList[0].mBuffers.mDataByteSize = bufferList.mBuffers.mDataByteSize
        rendererContext.inOutAudioBufferList[0].mBuffers.mNumberChannels = outputAudioFormat.mChannelsPerFrame

        return UnsafePointer(rendererContext.inOutAudioBufferList)
    }

    func render(
        inNumberFrames: UInt32,
        ioData: UnsafeMutablePointer<AudioBufferList>,
        flags _: UnsafeMutablePointer<AudioUnitRenderActionFlags>
    ) -> OSStatus {
        var status = noErr

        rendererContext.inOutAudioBufferList[0].mBuffers.mData = ioData.pointee.mBuffers.mData
        rendererContext.inOutAudioBufferList[0].mBuffers.mDataByteSize = ioData.pointee.mBuffers.mDataByteSize
        rendererContext.inOutAudioBufferList[0].mBuffers.mNumberChannels = outputAudioFormat.mChannelsPerFrame

        let renderStatus = renderBlock?(inNumberFrames, rendererContext.inOutAudioBufferList, &status)

        // Regardless of the returned status code, the output buffer's
        // `mDataByteSize` field will indicate the amount of PCM data bytes
        // rendered by the engine
        let bytesTotal = rendererContext.inOutAudioBufferList[0].mBuffers.mDataByteSize

        if bytesTotal == 0 {
            guard let renderStatus = renderStatus else { return noErr }
            switch renderStatus {
            case .success:
                return noErr
            case .insufficientDataFromInputNode:
                return noErr
            case .cannotDoInCurrentContext:
                Logger.error("cannotDoInCurrentContext", category: .audioRendering)
                return 0
            case .error:
                Logger.error("generic error", category: .audioRendering)
                return 0
            @unknown default:
                Logger.error("unknown error", category: .audioRendering)
                return 0
            }
        }
        return status
    }

    func renderProvider(
        flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        timeStamp _: UnsafePointer<AudioTimeStamp>,
        inNumberFrames: AUAudioFrameCount,
        inputBusNumber: Int,
        inputData: UnsafeMutablePointer<AudioBufferList>
    ) -> AUAudioUnitStatus {
        guard inputBusNumber == 0 else { return noErr }
        return render(
            inNumberFrames: inNumberFrames,
            ioData: inputData,
            flags: flags
        )
    }
}
