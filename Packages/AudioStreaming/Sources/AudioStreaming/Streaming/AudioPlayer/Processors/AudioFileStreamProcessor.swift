//
//  Created by Dimitrios Chatzieleftheriou on 16/06/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//
//  Inspired by Thong Nguyen's StreamingKit. All rights reserved.
//

import AVFoundation

enum AudioConvertStatus: Int32 {
    case done = 100
    case processed = 0
}

struct AudioConvertInfo {
    var done: Bool
    let numberOfPackets: UInt32
    var audioBuffer = AudioBuffer()
    let packDescription: UnsafeMutablePointer<AudioStreamPacketDescription>?
}

enum FileStreamProcessorEffect {
    case processSource
    case raiseError(AudioPlayerError)
}

/// An object that handles the processing of AudioFileStream, its packets etc.
final class AudioFileStreamProcessor {
    private let maxCompressedPacketForBitrate = 4096

    var fileStreamCallback: ((FileStreamProcessorEffect) -> Void)?

    private let playerContext: AudioPlayerContext
    private let rendererContext: AudioRendererContext
    private let outputAudioFormat: AudioStreamBasicDescription

    var audioFileStream: AudioFileStreamID?
    var audioConverter: AudioConverterRef?
    var discontinuous: Bool = false
    private var seekFramesToDiscard = 0
    private var seekDiscardBuffer: AVAudioPCMBuffer?
    private let decodeBuffer: AVAudioPCMBuffer
    private let outputSampleRate: Double
    var inputFormat = AudioStreamBasicDescription()

    var currentFileFormat: String = ""
    let fileFormatsForDelayedConverterCreation: Set = ["fa4m", "f4pm"]

    var isFileStreamOpen: Bool {
        audioFileStream != nil
    }

    init(playerContext: AudioPlayerContext,
         rendererContext: AudioRendererContext,
         outputAudioFormat: AudioStreamBasicDescription)
    {
        self.playerContext = playerContext
        self.rendererContext = rendererContext
        self.outputAudioFormat = outputAudioFormat
        outputSampleRate = outputAudioFormat.mSampleRate
        var format = outputAudioFormat
        let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | format.mChannelsPerFrame)
        let pcmFormat = AVAudioFormat(streamDescription: &format, channelLayout: layout)!
        decodeBuffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: 4096)!
    }

    deinit { releaseResources() }

    func releaseResources() {
        closeFileStreamIfNeeded()
        disposeAudioConverter()
        discontinuous = false
        currentFileFormat = ""
        seekFramesToDiscard = 0
        seekDiscardBuffer = nil
    }

    /// Opens the `AudioFileStream`
    ///
    /// - parameter fileHint: An `AudioFileTypeID` value indicating the file type.
    ///
    /// - Returns: An `OSStatus` value indicating if an error occurred or not.

    func openFileStream(with fileHint: AudioFileTypeID) -> OSStatus {
        let data = UnsafeMutableRawPointer.from(object: self)
        return AudioFileStreamOpen(data, _propertyListenerProc, _propertyPacketsProc, fileHint, &audioFileStream)
    }

    /// Closes the currently open `AudioFileStream` instance, if opened.
    func closeFileStreamIfNeeded() {
        guard let fileStream = audioFileStream else { return }
        audioFileStream = nil
        AudioFileStreamClose(fileStream)
    }

    /// Parses the given data using `AudioFileStreamParseBytes`
    ///
    /// - parameter data: A `Data` object containing the audio data to be parsed.
    ///
    /// - Returns: An `OSStatus` value indicating if an error occurred or not.
    func parseFileStreamBytes(data: Data) -> OSStatus {
        guard let stream = audioFileStream else { return 0 }
        guard !data.isEmpty else { return 0 }
        let flags: AudioFileStreamParseFlags = discontinuous ? .discontinuity : .init()
        return data.withUnsafeBytes { buffer -> OSStatus in
            AudioFileStreamParseBytes(stream, UInt32(buffer.count), buffer.baseAddress, flags)
        }
    }

    func finishFileStream() -> OSStatus {
        guard let stream = audioFileStream else { return kAudioFileStreamError_UnsupportedDataFormat }
        let status = AudioFileStreamParseBytes(stream, 0, nil, [])
        guard status == noErr else { return status }
        guard playerContext.audioReadingEntry?.audioStreamState.processedDataFormat == true,
              audioConverter != nil else { return kAudioFileStreamError_UnsupportedDataFormat }
        return noErr
    }

    func processSeek() {
        guard let stream = audioFileStream,
              let entry = playerContext.audioReadingEntry else { return }
        let requestedTime = entry.seekRequest.lock.withLock { entry.seekRequest.time }
        let time = requestedTime.isFinite ? max(0, requestedTime) : 0
        let sourceSampleRate = entry.audioStreamFormat.mSampleRate
        guard sourceSampleRate.isFinite, sourceSampleRate > 0, outputSampleRate.isFinite, outputSampleRate > 0 else { return }
        let priming = Double(max(0, entry.audioStreamState.packetTableInfo?.mPrimingFrames ?? 0)) / sourceSampleRate
        guard let primingFrames = Int(exactly: (priming * outputSampleRate).rounded()) else { return }
        let requestedFrames = Int(exactly: (time * outputSampleRate).rounded()).flatMap { frames -> Int? in
            let (primed, overflow) = frames.addingReportingOverflow(primingFrames)
            return overflow ? nil : primed
        }
        // A requested position outside the sample counter's range restarts at zero.
        let target = requestedFrames == nil ? 0 : time
        let targetFrame = requestedFrames ?? primingFrames
        var byteOffset = 0
        var startFrame = 0

        // Warm the decoder before the target packet (MP3 uses a bit reservoir).
        let packetDuration = entry.packetDuration
        if target > 0, entry.canSeek, packetDuration.isFinite, packetDuration > 0,
           entry.audioStreamFormat.mFormatID != kAudioFormatLinearPCM,
           let targetPacket = Int64(exactly: floor((target + priming) / packetDuration)), targetPacket > 10 {
            let packet = targetPacket - 10
            var flags = AudioFileStreamSeekFlags()
            var offset: Int64 = 0
            if AudioFileStreamSeek(stream, packet, &offset, &flags) == noErr,
               !flags.contains(.offsetIsEstimated), offset >= 0,
               let dataOffset = Int64(exactly: entry.audioStreamState.dataOffset),
               let decodedFrame = Int(exactly: (Double(packet) * packetDuration * outputSampleRate).rounded()) {
                let (absoluteOffset, overflow) = offset.addingReportingOverflow(dataOffset)
                if !overflow, absoluteOffset > 0, let exactOffset = Int(exactly: absoluteOffset) {
                    byteOffset = exactOffset
                    startFrame = decodedFrame
                }
            }
        }

        // An estimated byte offset cannot identify a lyric timestamp in VBR or
        // FLAC. Decode from the beginning instead of publishing a guessed time.
        if byteOffset == 0 {
            closeFileStreamIfNeeded()
            entry.audioStreamState.processedDataFormat = false
            _ = openFileStream(with: entry.audioFileHint)
        }
        if let converter = audioConverter { AudioConverterReset(converter) }
        discontinuous = byteOffset > 0
        seekFramesToDiscard = max(targetFrame - startFrame, 0)
        prepareSeekDiscardBuffer()
        rendererContext.resetBuffers {
            entry.lock.withLock { entry.seekTime = target }
            entry.reset()
        }
        rendererContext.waitingForDataAfterSeekFrameCount.write { $0 = 0 }
        playerContext.setInternalState(to: .waitingForDataAfterSeek)
        entry.seek(at: byteOffset)
    }

    /// Creates an `AudioConverter` instance to be used for converting the remote audio data to the canonical audio format
    ///
    /// - parameter fromFormat: An `AudioStreamBasicDescription` indicating the format of the remote audio
    /// - parameter toFormat: An `AudioStreamBasicDescription` indicating the local format in which the fromFormat will be converted to.
    func createAudioConverter(from fromFormat: AudioStreamBasicDescription, to toFormat: AudioStreamBasicDescription) {
        var inputFormat = fromFormat
        if let converter = audioConverter {
            if memcmp(&inputFormat, &self.inputFormat, MemoryLayout<AudioStreamBasicDescription>.size) == 0 {
                AudioConverterReset(converter)
                return
            }
        }
        disposeAudioConverter()

        var classDesc = AudioClassDescription()
        var outputFormat = toFormat
        if getHardwareCodecClassDescription(formatId: inputFormat.mFormatID, classDesc: &classDesc) {
            AudioConverterNewSpecific(&inputFormat, &outputFormat, 1, &classDesc, &audioConverter)
        }

        if audioConverter == nil {
            let audioConverterStatus = AudioConverterNew(&inputFormat, &outputFormat, &audioConverter)
            guard audioConverterStatus == noErr else {
                let audioConverterError = AudioConverterError(osstatus: audioConverterStatus)
                fileStreamCallback?(.raiseError(.audioSystemError(.converterError(audioConverterError))))
                return
            }
        }
        self.inputFormat = inputFormat
        assignMagicCookieToConverterIfNeeded()
    }

    private func assignMagicCookieToConverterIfNeeded() {
        // magic cookie info
        if let fileStream = audioFileStream {
            var cookieSize: UInt32 = 0
            guard AudioFileStreamGetPropertyInfo(fileStream, kAudioFileStreamProperty_MagicCookieData, &cookieSize, nil) == noErr else {
                return
            }
            var cookie: [UInt8] = Array(repeating: 0, count: Int(cookieSize))
            guard AudioFileStreamGetProperty(fileStream, kAudioFileStreamProperty_MagicCookieData, &cookieSize, &cookie) == noErr else {
                return
            }
            guard let converter = audioConverter else {
                fileStreamCallback?(.raiseError(.audioSystemError(.fileStreamError(.unknownError))))
                return
            }
            guard AudioConverterSetProperty(converter, kAudioConverterDecompressionMagicCookie, cookieSize, cookie) == noErr else {
                fileStreamCallback?(.raiseError(.audioSystemError(.fileStreamError(.unknownError))))
                return
            }
        }
    }

    /// Disposes the `AudioConverter` instance, if any.
    private func disposeAudioConverter() {
        guard let converter = audioConverter else { return }
        AudioConverterDispose(converter)
        audioConverter = nil
    }

    /// Parses any relevant properties as received by the opened `AudioFileStream`
    ///
    /// - parameter fileStream: An instance of `AudioFileStreamID` that is used to get information from.
    /// - parameter propertyId: A value of `AudioFileStreamPropertyID` indicating the file stream property.
    /// - parameter flags: A value of `UnsafeMutablePointer<AudioFileStreamPropertyFlags>`

    func propertyListenerProc(fileStream: AudioFileStreamID,
                              propertyId: AudioFileStreamPropertyID,
                              flags _: UnsafeMutablePointer<AudioFileStreamPropertyFlags>)
    {
        guard let entry = playerContext.audioReadingEntry else { return }
        switch propertyId {
        case kAudioFileStreamProperty_DataOffset:
            processDataOffset(entry: entry, fileStream: fileStream)
        case kAudioFileStreamProperty_FileFormat:
            processFileFormat(fileStream: fileStream)
        case kAudioFileStreamProperty_DataFormat:
            processDataFormat(entry: entry, fileStream: fileStream)
        case kAudioFileStreamProperty_AudioDataByteCount:
            processDataByteCount(entry: entry, fileStream: fileStream)
        case kAudioFileStreamProperty_AudioDataPacketCount:
            processAudioDataPacketCount(entry: entry, fileStream: fileStream)
        case kAudioFileStreamProperty_PacketTableInfo:
            processPacketTableInfo(entry: entry, fileStream: fileStream)
        case kAudioFileStreamProperty_ReadyToProducePackets:
            processPacketTableInfo(entry: entry, fileStream: fileStream)
            // check converter for discontinuous stream
            assignMagicCookieToConverterIfNeeded()
            processPacketUpperBoundAndMaxPacketSize(entry: entry, fileStream: fileStream)
            processReadyToProducePackets(entry: entry, fileStream: fileStream)
        case kAudioFileStreamProperty_FormatList:
            processFormatList(entry: entry, fileStream: fileStream)
        default:
            break
        }
    }

    // MARK: AudioFileStream properties Processing

    private func processDataOffset(entry: AudioEntry, fileStream: AudioFileStreamID) {
        var offset: UInt64 = 0
        fileStreamGetProperty(value: &offset, fileStream: fileStream, propertyId: kAudioFileStreamProperty_DataOffset)
        entry.lock.lock(); defer { entry.lock.unlock() }
        entry.audioStreamState.processedDataFormat = true
        entry.audioStreamState.dataOffset = offset
    }

    private func prepareSeekDiscardBuffer() {
        var format = outputAudioFormat
        let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | format.mChannelsPerFrame)
        if let pcmFormat = AVAudioFormat(streamDescription: &format, channelLayout: layout) {
            seekDiscardBuffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: 32768)
        }
    }

    private func processPacketTableInfo(entry: AudioEntry, fileStream: AudioFileStreamID) {
        var table = AudioFilePacketTableInfo()
        var size = UInt32(MemoryLayout.size(ofValue: table))
        guard AudioFileStreamGetProperty(fileStream, kAudioFileStreamProperty_PacketTableInfo, &size, &table) == noErr else { return }
        entry.lock.lock()
        entry.audioStreamState.packetTableInfo = table
        let beginsAtStart = entry.seekTime == 0 && entry.framesState.queued == 0
        entry.lock.unlock()
        if beginsAtStart, entry.audioStreamFormat.mSampleRate > 0 {
            seekFramesToDiscard = Int((Double(table.mPrimingFrames)
                * outputAudioFormat.mSampleRate / entry.audioStreamFormat.mSampleRate).rounded())
            prepareSeekDiscardBuffer()
        }
    }

    private func processReadyToProducePackets(entry: AudioEntry, fileStream: AudioFileStreamID) {
        var packetCount: UInt64 = 0
        var packetCountSize = UInt32(MemoryLayout.size(ofValue: packetCount))
        AudioFileStreamGetProperty(fileStream, kAudioFileStreamProperty_AudioDataPacketCount, &packetCountSize, &packetCount)
        entry.lock.lock(); defer { entry.lock.unlock() }
        entry.audioStreamState.dataPacketCount = Double(packetCount)
        let entryFormatID = entry.audioStreamFormat.mFormatID
        let isFLAC = entryFormatID == kAudioFormatFLAC
        if entryFormatID != kAudioFormatLinearPCM && !isFLAC {
            discontinuous = true
        }
    }

    private func processFileFormat(fileStream: AudioFileStreamID) {
        var fileFormat: [UInt8] = Array(repeating: 0, count: 4)
        var size = UInt32(4)
        AudioFileStreamGetProperty(fileStream, kAudioFileStreamProperty_FileFormat, &size, &fileFormat)
        if let stringFileFormat = String(data: Data(fileFormat), encoding: .utf8) {
            currentFileFormat = stringFileFormat
        }
    }

    private func processDataFormat(entry: AudioEntry, fileStream: AudioFileStreamID) {
        var audioStreamFormat = AudioStreamBasicDescription()
        entry.lock.lock(); defer { entry.lock.unlock() }
        if !entry.audioStreamState.processedDataFormat {
            fileStreamGetProperty(value: &audioStreamFormat, fileStream: fileStream, propertyId: kAudioFileStreamProperty_DataFormat)

            if entry.audioStreamFormat.mFormatID == 0 {
                entry.audioStreamFormat = audioStreamFormat
            }

            entry.sampleRate = Float(audioStreamFormat.mSampleRate)
            entry.packetDuration = Double(audioStreamFormat.mFramesPerPacket) / Double(entry.sampleRate)

            var packetBufferSize: UInt32 = 0
            var status = fileStreamGetProperty(value: &packetBufferSize,
                                               fileStream: fileStream,
                                               propertyId: kAudioFileStreamProperty_PacketSizeUpperBound)
            if status != 0 || packetBufferSize == 0 {
                status = fileStreamGetProperty(value: &packetBufferSize,
                                               fileStream: fileStream,
                                               propertyId: kAudioFileStreamProperty_MaximumPacketSize)
                if status != 0 || packetBufferSize == 0 {
                    packetBufferSize = 2048 // default value
                }
            }

            entry.processedPacketsState.bufferSize = packetBufferSize

            if !fileFormatsForDelayedConverterCreation.contains(currentFileFormat) {
                createAudioConverter(from: entry.audioStreamFormat, to: outputAudioFormat)
            }
        }
    }

    private func processPacketUpperBoundAndMaxPacketSize(entry: AudioEntry, fileStream: AudioFileStreamID) {
        var packetBufferSize: UInt32 = 0
        var status = fileStreamGetProperty(value: &packetBufferSize,
                                           fileStream: fileStream,
                                           propertyId: kAudioFileStreamProperty_PacketSizeUpperBound)
        if status != 0 || packetBufferSize == 0 {
            status = fileStreamGetProperty(value: &packetBufferSize,
                                           fileStream: fileStream,
                                           propertyId: kAudioFileStreamProperty_MaximumPacketSize)
            if status != 0 || packetBufferSize == 0 {
                packetBufferSize = 2048 // default value
            }
        }
        entry.lock.withLock {
            entry.processedPacketsState.bufferSize = packetBufferSize
        }
    }

    private func processDataByteCount(entry: AudioEntry, fileStream: AudioFileStreamID) {
        var audioDataByteCount: UInt64 = 0
        fileStreamGetProperty(value: &audioDataByteCount, fileStream: fileStream, propertyId: kAudioFileStreamProperty_AudioDataByteCount)
        entry.lock.lock(); defer { entry.lock.unlock() }
        entry.audioStreamState.dataByteCount = audioDataByteCount
    }

    private func processAudioDataPacketCount(entry: AudioEntry, fileStream: AudioFileStreamID) {
        var audioDataPacketCount: UInt64 = 0
        fileStreamGetProperty(value: &audioDataPacketCount, fileStream: fileStream, propertyId: kAudioFileStreamProperty_AudioDataPacketCount)
        entry.lock.lock(); defer { entry.lock.unlock() }
        entry.audioStreamState.dataPacketOffset = audioDataPacketCount
    }

    private func processFormatList(entry: AudioEntry, fileStream: AudioFileStreamID) {
        entry.lock.lock(); defer { entry.lock.unlock() }
        let info = fileStreamGetPropertyInfo(fileStream: fileStream, propertyId: kAudioFileStreamProperty_FormatList)
        guard info.status == noErr else { return }
        var list: [AudioFormatListItem] = Array(repeating: AudioFormatListItem(), count: Int(info.size))
        var size = UInt32(info.size)
        AudioFileStreamGetProperty(fileStream, kAudioFileStreamProperty_FormatList, &size, &list)
        let step = MemoryLayout<AudioFormatListItem>.size
        var i = 0
        while i * step < size {
            let asbd = list[i].mASBD
            let formatId = asbd.mFormatID
            if formatId == kAudioFormatMPEG4AAC_HE || formatId == kAudioFormatMPEG4AAC_HE_V2 {
                playerContext.audioReadingEntry?.audioStreamFormat = asbd
                break
            }
            i += step
        }

        if fileFormatsForDelayedConverterCreation.contains(currentFileFormat) {
            if let inputStreamFormat = playerContext.audioReadingEntry?.audioStreamFormat {
                createAudioConverter(from: inputStreamFormat, to: outputAudioFormat)
            }
        }
    }

    // MARK: Packets Proc

    func propertyPacketsProc(
        inNumberBytes: UInt32,
        inNumberPackets: UInt32,
        inInputData: UnsafeRawPointer,
        inPacketDescriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?
    ) {
        guard let entry = playerContext.audioReadingEntry else { return }
        guard entry.audioStreamState.processedDataFormat else { return }

        guard let converter = audioConverter else {
            Logger.error("Couldn't find audio converter", category: .audioRendering)
            return
        }

        if hasPendingSeek() {
            fileStreamCallback?(.processSource)
            return
        }
        let generation = rendererContext.lock.withLock { rendererContext.bufferGeneration }

        // reset discontinuity
        discontinuous = false

        var convertInfo = AudioConvertInfo(
            done: false,
            numberOfPackets: inNumberPackets,
            packDescription: inPacketDescriptions
        )
        convertInfo.audioBuffer.mData = UnsafeMutableRawPointer(mutating: inInputData)
        convertInfo.audioBuffer.mDataByteSize = inNumberBytes
        if let playingAudioStreamFormat = playerContext.audioPlayingEntry?.audioStreamFormat {
            convertInfo.audioBuffer.mNumberChannels = playingAudioStreamFormat.mChannelsPerFrame
        }

        updateProcessedPackets(
            inPacketDescriptions: inPacketDescriptions,
            inNumberPackets: inNumberPackets
        )

        var status: OSStatus = noErr
        packetProcess: while status == noErr {
            if rendererContext.lock.withLock(body: { isDecodeCancelled(generation: generation) }) { return }
            if seekFramesToDiscard > 0, let scratch = seekDiscardBuffer {
                var frames = UInt32(min(seekFramesToDiscard, Int(scratch.frameCapacity)))
                scratch.frameLength = frames
                status = AudioConverterFillComplexBuffer(
                    converter, _converterCallback, &convertInfo, &frames,
                    scratch.mutableAudioBufferList, nil
                )
                seekFramesToDiscard -= Int(frames)
                if status == AudioConvertStatus.done.rawValue { return }
                guard status == noErr else {
                    fileStreamCallback?(.raiseError(.codecError))
                    return
                }
                if seekFramesToDiscard > 0 { continue packetProcess }
                seekDiscardBuffer = nil
            }
            guard let reservation = rendererContext.waitForFreeFrames(unless: {
                self.isDecodeCancelled(generation: generation) || self.hasPendingSeek()
            }) else {
                if hasPendingSeek() { fileStreamCallback?(.processSource) }
                return
            }

            var frames = min(reservation.count, decodeBuffer.frameCapacity)
            decodeBuffer.frameLength = frames
            status = AudioConverterFillComplexBuffer(
                converter, _converterCallback, &convertInfo, &frames,
                decodeBuffer.mutableAudioBufferList, nil
            )
            guard status == noErr || status == AudioConvertStatus.done.rawValue else {
                fileStreamCallback?(.raiseError(.codecError))
                return
            }
            if frames > 0, let data = decodeBuffer.audioBufferList.pointee.mBuffers.mData {
                commitDecodedFrames(from: data, count: frames, entry: entry, generation: reservation.generation)
            }
            if status == AudioConvertStatus.done.rawValue || frames == 0 { return }
        }
    }

    private func isDecodeCancelled(generation: Int) -> Bool {
        let state = playerContext.internalState
        return generation != rendererContext.bufferGeneration
            || state == .disposed || state == .pendingNext || state == .stopped || state == .error
    }

    private func hasPendingSeek() -> Bool {
        guard let entry = playerContext.entriesLock.withLock(body: { playerContext.audioPlayingEntry }),
              entry.seekRequest.lock.withLock(body: { entry.seekRequest.requested }) else { return false }
        return entry.calculatedBitrate() > 0
    }

    private func commitDecodedFrames(from data: UnsafeRawPointer, count: UInt32, entry: AudioEntry, generation: Int) {
        let publication: (UInt32, (@Sendable (TimeInterval) -> Void)?)? = rendererContext.lock.withLock {
            guard !isDecodeCancelled(generation: generation) else { return nil }
            let validFrames = entry.lock.withLock {
                var validFrames = count
                if let table = entry.audioStreamState.packetTableInfo, table.mNumberValidFrames > 0,
                   entry.audioStreamFormat.mSampleRate > 0 {
                    let duration = Double(table.mNumberValidFrames) / entry.audioStreamFormat.mSampleRate
                    let remaining = ((duration - entry.seekTime) * outputSampleRate).rounded() - Double(entry.framesState.queued)
                    validFrames = UInt32(min(max(remaining, 0), Double(count)))
                }
                entry.framesState.queued += Int(validFrames)
                return validFrames
            }
            guard validFrames > 0 else { return nil }
            rendererContext.appendFrames(from: data, count: validFrames)
            return (rendererContext.bufferContext.frameUsedCount, rendererContext.bufferedFramesDidChange)
        }
        guard let (bufferedFrames, notify) = publication else { return }
        if bufferedFrames >= 1024 { completePausedSeek() }
        notify?(Double(bufferedFrames) / outputSampleRate)
    }

    func completePausedSeek() {
        guard !playerContext.resumeAfterSeek.value else { return }
        playerContext.setInternalState(to: .paused, when: { $0 == .waitingForDataAfterSeek })
    }

    @inline(__always)
    private func updateProcessedPackets(
        inPacketDescriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?,
        inNumberPackets: UInt32
    ) {
        guard let inPacketDescriptions = inPacketDescriptions else { return }
        guard let readingEntry = playerContext.audioReadingEntry else { return }
        let processedPackCount = readingEntry.processedPacketsState.count
        if processedPackCount < maxCompressedPacketForBitrate {
            let count = min(Int(inNumberPackets), maxCompressedPacketForBitrate - Int(processedPackCount))
            for i in 0 ..< count {
                let packet = inPacketDescriptions[i]
                let packetSize: UInt32 = packet.mDataByteSize
                readingEntry.lock.lock()
                readingEntry.processedPacketsState.sizeTotal += packetSize
                readingEntry.processedPacketsState.count += 1
                readingEntry.lock.unlock()
            }
        }
    }
}

// MARK: - AudioFileStream proc method

private func _propertyListenerProc(
    clientData: UnsafeMutableRawPointer,
    fileStream: AudioFileStreamID,
    propertyId: AudioFileStreamPropertyID,
    flags: UnsafeMutablePointer<AudioFileStreamPropertyFlags>
) {
    let processor = clientData.to(type: AudioFileStreamProcessor.self)
    processor.propertyListenerProc(fileStream: fileStream,
                                   propertyId: propertyId,
                                   flags: flags)
}

private func _propertyPacketsProc(
    clientData: UnsafeMutableRawPointer,
    inNumberBytes: UInt32,
    inNumberPackets: UInt32,
    inInputData: UnsafeRawPointer,
    inPacketDescriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?
) {
    let processor = clientData.to(type: AudioFileStreamProcessor.self)
    processor.propertyPacketsProc(inNumberBytes: inNumberBytes,
                                  inNumberPackets: inNumberPackets,
                                  inInputData: inInputData,
                                  inPacketDescriptions: inPacketDescriptions)
}

// MARK: - AudioConverterFillComplexBuffer callback method

private func _converterCallback(
    inAudioConverter _: AudioConverterRef,
    ioNumberDataPackets: UnsafeMutablePointer<UInt32>,
    ioData: UnsafeMutablePointer<AudioBufferList>,
    outDataPacketDescription: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?,
    inUserData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let convertInfo = inUserData?.assumingMemoryBound(to: AudioConvertInfo.self) else { return 0 }

    // we need to tell the converter to stop converting after it should stop converting
    if convertInfo.pointee.done {
        ioNumberDataPackets.pointee = 0
        return AudioConvertStatus.done.rawValue
    }
    // calculate the input buffer
    ioData.pointee.mNumberBuffers = 1
    ioData.pointee.mBuffers = convertInfo.pointee.audioBuffer

    // output the packet descriptions
    if outDataPacketDescription != nil {
        outDataPacketDescription?.pointee = convertInfo.pointee.packDescription
    }

    ioNumberDataPackets.pointee = convertInfo.pointee.numberOfPackets
    convertInfo.pointee.done = true

    return AudioConvertStatus.processed.rawValue
}

// MARK: HardwareCodedClass method

private func getHardwareCodecClassDescription(formatId: UInt32, classDesc: UnsafeMutablePointer<AudioClassDescription>) -> Bool {
    #if os(iOS)
        var size: UInt32 = 0
        let formatIdSize = UInt32(MemoryLayout.size(ofValue: formatId))
        var id = formatId
        if AudioFormatGetPropertyInfo(kAudioFormatProperty_Decoders, formatIdSize, &id, &size) != noErr {
            return false
        }
        let count = Int(size) / MemoryLayout<AudioClassDescription>.size
        var encoderDescriptions = Array(repeating: AudioClassDescription(), count: count)
        if AudioFormatGetProperty(kAudioFormatProperty_Decoders, formatIdSize, &id, &size, &encoderDescriptions) != noErr {
            return false
        }

        for item in encoderDescriptions where item.mManufacturer == kAppleHardwareAudioCodecManufacturer {
            classDesc.pointee = item
            return true
        }
    #endif
    return false
}
