//
//  Created by Dimitrios Chatzieleftheriou on 11/11/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import Foundation
import AVFoundation

final class FileAudioSource: NSObject, CoreAudioStreamSource {
    weak var delegate: AudioStreamSourceDelegate?

    let underlyingQueue: DispatchQueue

    private(set) var position: Int

    var length: Int { streamState.value.length }

    var audioFileHint: AudioFileTypeID {
        audioFileType(fileExtension: url.pathExtension)
    }

    private var isMp4: Bool {
        audioFileHint == kAudioFileM4AType || audioFileHint == kAudioFileMPEG4Type
    }

    private var mp4IsAlreadyOptimized: Bool = false

    private var mp4Prefix = Data()

    private let url: URL
    private let fileManager: FileManager

    // Duration estimation and the player's teardown can run off the source queue.
    private struct StreamState {
        var input: InputStream?
        var length = 0
        var generation = 0
    }
    private let streamState = Atomic(StreamState())

    private let readSize: Int
    private let buffer: UnsafeMutablePointer<UInt8>

    private let mp4Restructure: Mp4Restructure

    init(url: URL,
         fileManager: FileManager = .default,
         underlyingQueue: DispatchQueue,
         readSize: Int = 64 * 1024)
    {
        self.url = url
        self.underlyingQueue = underlyingQueue
        self.fileManager = fileManager
        self.readSize = readSize
        self.mp4Restructure = Mp4Restructure()
        buffer = UnsafeMutablePointer.uint8pointer(of: readSize)
        position = 0
    }

    deinit {
        buffer.deallocate()
        mp4Restructure.clear()
    }

    func close() {
        let retired = streamState.write { state in
            defer { state.input = nil }
            return state.input
        }
        guard let inputStream = retired else { return }
        CFReadStreamSetDispatchQueue(inputStream, nil)
        inputStream.close()
        inputStream.delegate = nil
    }

    // File streams stay scheduled until close. Pause and resume affect rendering only.
    func suspend() {}
    func resume() {}

    func seek(at offset: Int) {
        do {
            try performOpen(seek: offset)
        } catch {
            delegate?.errorOccurred(source: self, error: error)
        }
    }

    private func performOpen(seek seekOffset: Int) throws {
        var reopened = false
        let previous = streamState.value
        var inputStream = previous.input
        let status = inputStream?.streamStatus ?? .closed
        if status == .atEnd || status == .closed || status == .error {
            reopened = true
            close()
            inputStream = try open()
        }

        var offset = seekOffset
        if isMp4, seekOffset == 0 {
            mp4IsAlreadyOptimized = false
            mp4Prefix = Data()
            mp4Restructure.clear()
        } else if isMp4, mp4Restructure.dataOptimized {
            offset = mp4Restructure.seekAdjusted(offset: seekOffset)
        }

        if inputStream?.setProperty(offset, forKey: .fileCurrentOffsetKey) == true {
            position = offset
        } else {
            position = 0
        }

        if !reopened {
            let generation = previous.generation
            underlyingQueue.async { [weak self] in
                guard let self else { return }
                let current = self.streamState.value
                guard current.generation == generation, let input = current.input, input.hasBytesAvailable else { return }
                self.dataAvailable(from: input)
            }
        }
    }

    private func dataAvailable(from inputStream: InputStream) {
        let read = inputStream.read(buffer, maxLength: readSize)
        if read > 0 {
            position += read
            let data = Data(bytes: buffer, count: read)
            guard isMp4, !mp4IsAlreadyOptimized, !mp4Restructure.dataOptimized else {
                delegate?.dataAvailable(source: self, data: data)
                return
            }

            mp4Prefix.append(data)
            do {
                switch try mp4Restructure.probe(mp4Prefix, totalLength: length) {
                case .needsMoreData:
                    return
                case .streamable:
                    mp4IsAlreadyOptimized = true
                    let prefix = mp4Prefix
                    mp4Prefix = Data()
                    delegate?.dataAvailable(source: self, data: prefix)
                case let .relocateMoov(searchOffset):
                    mp4Prefix = Data()
                    try performMp4Restructure(inputStream: inputStream, searchOffset: searchOffset)
                }
            } catch {
                delegate?.errorOccurred(source: self, error: error)
            }
        } else if read < 0 {
            delegate?.errorOccurred(source: self, error: inputStream.streamError ?? AudioPlayerError.codecError)
        }
    }

    private func performMp4Restructure(inputStream: InputStream, searchOffset: Int) throws {
        let tail = try FileHandle(forReadingFrom: url)
        defer { try? tail.close() }
        try tail.seek(toOffset: UInt64(searchOffset))
        var data = Data()
        while let chunk = try tail.read(upToCount: 64 * 1024), !chunk.isEmpty {
            data.append(chunk)
            if let movie = try mp4Restructure.restructureMoov(data: data, tailLength: length - searchOffset) {
                guard inputStream.setProperty(movie.mdatOffset, forKey: .fileCurrentOffsetKey) else {
                    throw inputStream.streamError ?? AudioSystemError.playerStartError
                }
                position = movie.mdatOffset
                delegate?.dataAvailable(source: self, data: movie.initialData)
                return
            }
        }
        throw Mp4RestructureError.missingMoovAtom
    }

    private func open() throws -> InputStream {
        guard let inputStream = InputStream(url: url) else {
            throw AudioSystemError.playerStartError
        }
        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        let length = (attributes[.size] as? Int) ?? 0
        streamState.write {
            $0.input = inputStream
            $0.length = length
            $0.generation &+= 1
        }

        CFReadStreamSetDispatchQueue(inputStream, underlyingQueue)
        inputStream.delegate = self
        inputStream.open()
        return inputStream
    }


}

extension FileAudioSource: StreamDelegate {
    func stream(_ stream: Stream, handle eventCode: Stream.Event) {
        guard let inputStream = streamState.value.input, stream === inputStream else { return }
        switch eventCode {
        case .hasBytesAvailable:
            dataAvailable(from: inputStream)
        case .endEncountered:
            if isMp4, !mp4IsAlreadyOptimized, !mp4Restructure.dataOptimized {
                delegate?.errorOccurred(source: self, error: Mp4RestructureError.missingMoovAtom)
            } else {
                delegate?.endOfFileOccurred(source: self)
            }
        case .errorOccurred:
            delegate?.errorOccurred(source: self, error: AudioPlayerError.codecError)
        default:
            break
        }
    }
}
