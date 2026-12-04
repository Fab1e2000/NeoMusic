//
//  Created by Dimitrios Chatzieleftheriou on 28/05/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import AudioToolbox.AudioFile
import Foundation

enum HeaderField {
    public static let acceptRanges = "Accept-Ranges"
    public static let contentLength = "Content-Length"
    public static let contentType = "Content-Type"
    public static let contentRange = "Content-Range"
}

enum IcyHeaderField {
    public static let icyMetaint = "icy-metaint"
}

struct HTTPHeaderParserOutput: Sendable {
    let fileLength: Int
    let typeId: AudioFileTypeID
    // Metadata Support
    let metadataStep: Int
    let seekable: Bool

    var isMp4: Bool {
        (typeId == kAudioFileMPEG4Type || typeId == kAudioFileM4AType)
    }
}

struct HTTPHeaderParser {
    func parse(input: HTTPURLResponse) -> HTTPHeaderParserOutput? {
        guard !input.allHeaderFields.isEmpty else { return nil }

        let typeId = input.mimeType.map { audioFileType(mimeType: $0) } ?? 0
        let fileLength: Int
        switch input.statusCode {
        case 200:
            fileLength = input.value(forHTTPHeaderField: HeaderField.contentLength).flatMap(Int.init) ?? 0
        case 206:
            let parts = input.value(forHTTPHeaderField: HeaderField.contentRange)?.components(separatedBy: "/")
            fileLength = parts?.count == 2 ? (parts?.last.flatMap(Int.init) ?? 0) : 0
        default:
            fileLength = 0
        }
        let metadataStep = input.value(forHTTPHeaderField: IcyHeaderField.icyMetaint).flatMap(Int.init) ?? 0

        return HTTPHeaderParserOutput(
            fileLength: fileLength,
            typeId: typeId,
            metadataStep: metadataStep,
            seekable: input.statusCode == 206
        )
    }
}

extension HTTPURLResponse {
    var contentRangeStart: Int? {
        guard let value = value(forHTTPHeaderField: HeaderField.contentRange),
              let unitEnd = value.firstIndex(of: " "), value[..<unitEnd].lowercased() == "bytes",
              let rangeEnd = value.firstIndex(of: "-"), let totalStart = value.firstIndex(of: "/"),
              unitEnd < rangeEnd, rangeEnd < totalStart,
              let start = Int(value[value.index(after: unitEnd)..<rangeEnd]), start >= 0,
              let end = Int(value[value.index(after: rangeEnd)..<totalStart]), end >= start else { return nil }
        let total = value[value.index(after: totalStart)...]
        guard total == "*" || Int(total).map({ $0 > end }) == true else { return nil }
        return start
    }
}
