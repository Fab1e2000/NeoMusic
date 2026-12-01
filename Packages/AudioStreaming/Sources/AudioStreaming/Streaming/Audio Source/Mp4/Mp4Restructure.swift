//
//  Created by Dimitrios Chatzieleftheriou on 20/03/2024.
//  Copyright © 2020 Decimal. All rights reserved.
//

import Foundation

enum Mp4ProbeResult: Equatable {
    case needsMoreData
    case streamable
    case relocateMoov(searchOffset: Int)
}

enum Mp4RestructureError: Error {
    case unableToRestructureData
    case invalidAtomSize
    case invalidOffset
    case missingMoovAtom
    case compressedAtomNotSupported
    case nonOptimizedMp4AndServerCannotSeek
    case networkError(Error)
}

final class Mp4Restructure {
    private struct Atom {
        let type: UInt32
        let headerSize: Int
        let offset: Int
        // A top-level atom may extend to EOF when the length is still unknown.
        let end: Int?

        var payloadOffset: Int { offset + headerSize }
    }

    private static let moov = fourCC("moov")
    private static let mdat = fourCC("mdat")
    private static let cmov = fourCC("cmov")
    private static let stco = fourCC("stco")
    private static let co64 = fourCC("co64")
    private static let uuid = fourCC("uuid")
    private static let containerPath = ["trak", "mdia", "minf", "stbl"].map(fourCC)

    private var probeOffset = 0
    private var relocationPrefix: Data?
    private var mediaOffset = 0
    private var moovSize = 0

    var dataOptimized: Bool { moovSize > 0 }

    func clear() {
        probeOffset = 0
        relocationPrefix = nil
        mediaOffset = 0
        moovSize = 0
    }

    func seekAdjusted(offset: Int) -> Int {
        offset > moovSize ? offset - moovSize : 0
    }

    /// Inspect the growing prefix without interpreting partial headers or atom bodies.
    func probe(_ data: Data, totalLength: Int?, atEOF: Bool = false) throws -> Mp4ProbeResult {
        let limit = atEOF ? data.count : totalLength
        while probeOffset < data.count {
            guard let atom = try Self.readAtom(in: data, at: probeOffset, limit: limit, topLevel: true) else { break }
            if atom.type == Self.moov { return .streamable }
            if atom.type == Self.mdat {
                guard let end = atom.end, end != limit else { throw Mp4RestructureError.missingMoovAtom }
                mediaOffset = atom.offset
                relocationPrefix = Data(data.prefix(mediaOffset))
                return .relocateMoov(searchOffset: end)
            }
            guard let end = atom.end else { break }
            probeOffset = end
        }
        if atEOF || limit == data.count { throw Mp4RestructureError.missingMoovAtom }
        return .needsMoreData
    }

    /// Locate a complete movie atom in a tail that begins immediately after the first mdat.
    /// A nil result asks the caller to read more bytes.
    func restructureMoov(
        data: Data, tailLength: Int?, atEOF: Bool = false
    ) throws -> (initialData: Data, mdatOffset: Int)? {
        guard let prefix = relocationPrefix else { throw Mp4RestructureError.unableToRestructureData }
        let limit = atEOF ? data.count : tailLength
        var offset = 0
        while offset < data.count {
            guard let atom = try Self.readAtom(in: data, at: offset, limit: limit, topLevel: true) else { break }
            guard let end = atom.end, end <= data.count else { break }
            if atom.type == Self.moov {
                var movie = data.subdata(in: (data.startIndex + offset)..<(data.startIndex + end))
                // A movie atom sized to EOF moves in front of mdat, so give it a declared size.
                if try Self.readInteger(UInt32.self, from: movie, at: 0) == 0 {
                    guard let size = UInt32(exactly: movie.count) else { throw Mp4RestructureError.invalidAtomSize }
                    Self.writeInteger(size, to: &movie, at: 0)
                }
                try Self.patchChunks(in: &movie, from: atom.headerSize, to: movie.count, depth: 0, displacement: movie.count)
                moovSize = movie.count
                relocationPrefix = nil
                return (prefix + movie, mediaOffset)
            }
            offset = end
        }
        if atEOF || limit == data.count { throw Mp4RestructureError.missingMoovAtom }
        return nil
    }

    private static func readAtom(in data: Data, at offset: Int, limit: Int?, topLevel: Bool) throws -> Atom? {
        let available = min(data.count, limit ?? data.count) - offset
        guard available >= 8 else { return nil }
        let shortSize = try readInteger(UInt32.self, from: data, at: offset)
        let type = try readInteger(UInt32.self, from: data, at: offset + 4)
        let headerSize = (shortSize == 1 ? 16 : 8) + (type == uuid ? 16 : 0)
        var size: Int?
        switch shortSize {
        case 0:
            guard topLevel else { throw Mp4RestructureError.invalidAtomSize }
            size = limit.map { $0 - offset }
        case 1:
            guard available >= 16 else { return nil }
            size = Int(exactly: try readInteger(UInt64.self, from: data, at: offset + 8))
            guard size != nil else { throw Mp4RestructureError.invalidAtomSize }
        default:
            size = Int(shortSize)
        }
        if let size {
            guard size >= headerSize, size <= (limit ?? Int.max) - offset else {
                throw Mp4RestructureError.invalidAtomSize
            }
        }
        guard available >= headerSize else { return nil }
        return Atom(type: type, headerSize: headerSize, offset: offset, end: size.map { offset + $0 })
    }

    private static func patchChunks(in data: inout Data, from start: Int, to end: Int, depth: Int, displacement: Int) throws {
        var offset = start
        while offset < end {
            guard let atom = try readAtom(in: data, at: offset, limit: end, topLevel: false),
                  let next = atom.end else { throw Mp4RestructureError.invalidAtomSize }
            if depth == 0, atom.type == cmov { throw Mp4RestructureError.compressedAtomNotSupported }
            if depth < containerPath.count, atom.type == containerPath[depth] {
                try patchChunks(in: &data, from: atom.payloadOffset, to: next, depth: depth + 1, displacement: displacement)
            } else if depth == containerPath.count {
                if atom.type == stco {
                    try patchOffsets(UInt32.self, in: &data, from: atom.payloadOffset, to: next, displacement: displacement)
                } else if atom.type == co64 {
                    try patchOffsets(UInt64.self, in: &data, from: atom.payloadOffset, to: next, displacement: displacement)
                }
            }
            offset = next
        }
    }

    private static func patchOffsets<T: FixedWidthInteger>(
        _ type: T.Type, in data: inout Data, from start: Int, to end: Int, displacement: Int
    ) throws {
        guard end - start >= 8,
              try readInteger(UInt32.self, from: data, at: start) == 0,
              let delta = T(exactly: displacement) else { throw Mp4RestructureError.invalidOffset }
        let entries = Int(try readInteger(UInt32.self, from: data, at: start + 4))
        let stride = MemoryLayout<T>.size
        guard entries <= (end - start - 8) / stride else { throw Mp4RestructureError.invalidOffset }
        for index in 0..<entries {
            let offset = start + 8 + index * stride
            let original = try readInteger(type, from: data, at: offset)
            let (adjusted, overflow) = original.addingReportingOverflow(delta)
            guard !overflow else { throw Mp4RestructureError.invalidOffset }
            writeInteger(adjusted, to: &data, at: offset)
        }
    }

    private static func readInteger<T: FixedWidthInteger>(_ type: T.Type, from data: Data, at offset: Int) throws -> T {
        guard offset >= 0, offset <= data.count - MemoryLayout<T>.size else { throw Mp4RestructureError.invalidOffset }
        return data.withUnsafeBytes { T(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: type)) }
    }

    private static func writeInteger<T: FixedWidthInteger>(_ value: T, to data: inout Data, at offset: Int) {
        withUnsafeBytes(of: value.bigEndian) { data.replaceSubrange(offset..<(offset + $0.count), with: $0) }
    }

    private static func fourCC(_ name: String) -> UInt32 {
        name.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }
}
