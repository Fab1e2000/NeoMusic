import AVFoundation
import Foundation
import FrontAMPlayer

struct AudioFileQualitySpec: Equatable, Sendable {
    let formatName: String
    let sampleRate: Double?
    let bitDepth: Int?

    var isHiRes: Bool {
        guard let sampleRate else { return false }
        return sampleRate > 48_000 && (bitDepth ?? 24) >= 24
    }

    var qualityKind: PlayerAudioQuality.Kind {
        isHiRes ? .hiRes : .lossless
    }

    var summary: String {
        var metrics: [String] = []
        if let bitDepth, bitDepth > 0 {
            metrics.append("\(bitDepth)-bit")
        }
        if let sampleRate, sampleRate > 0 {
            metrics.append(Self.formattedSampleRate(sampleRate))
        }
        if metrics.isEmpty {
            return formatName
        }
        return "\(metrics.joined(separator: "/")) \(formatName)"
    }

    static func formattedSampleRate(_ sampleRate: Double) -> String {
        let khz = sampleRate / 1_000
        if abs(khz.rounded() - khz) < 0.05 {
            return "\(Int(khz.rounded())) kHz"
        }
        return String(format: "%.1f kHz", khz)
    }

    static func losslessFormatName(for url: URL) -> String? {
        losslessFormatName(forExtension: url.pathExtension)
    }

    static func losslessFormatName(forExtension ext: String?) -> String? {
        switch ext?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "wav": "WAV"
        case "flac": "FLAC"
        case "alac": "ALAC"
        case "aiff", "aif": "AIFF"
        default: nil
        }
    }

    static func inspect(url: URL) -> Self? {
        guard url.isFileURL else { return nil }
        let ext = url.pathExtension.lowercased()
        guard ["wav", "flac", "alac", "aiff", "aif", "m4a"].contains(ext) else { return nil }
        guard let file = try? AVAudioFile(forReading: url) else {
            return losslessFormatName(for: url).map { Self(formatName: $0, sampleRate: nil, bitDepth: nil) }
        }
        let asbd = file.fileFormat.streamDescription.pointee
        let sampleRate = asbd.mSampleRate > 0 ? asbd.mSampleRate : nil
        switch asbd.mFormatID {
        case kAudioFormatAppleLossless:
            let bitDepth: Int? = switch asbd.mFormatFlags {
            case kAppleLosslessFormatFlag_16BitSourceData: 16
            case kAppleLosslessFormatFlag_20BitSourceData: 20
            case kAppleLosslessFormatFlag_24BitSourceData: 24
            case kAppleLosslessFormatFlag_32BitSourceData: 32
            default: nil
            }
            return Self(formatName: "ALAC", sampleRate: sampleRate, bitDepth: bitDepth)
        case kAudioFormatFLAC:
            let header = readFLACStreamInfo(url: url)
            return Self(
                formatName: "FLAC",
                sampleRate: sampleRate ?? header?.sampleRate,
                bitDepth: header?.bitDepth
            )
        case kAudioFormatLinearPCM:
            let name = ext == "aiff" || ext == "aif" ? "AIFF" : "WAV"
            let bitDepth = asbd.mBitsPerChannel > 0 ? Int(asbd.mBitsPerChannel) : nil
            return Self(formatName: name, sampleRate: sampleRate, bitDepth: bitDepth)
        default:
            return nil
        }
    }

    private static func readFLACStreamInfo(url: URL) -> (sampleRate: Double, bitDepth: Int)? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let probe = try? handle.read(upToCount: 10), probe.count >= 10 else { return nil }
        var offset: UInt64 = 0
        if probe[0] == 0x49, probe[1] == 0x44, probe[2] == 0x33 {
            let tagSize = (UInt64(probe[6] & 0x7F) << 21)
                | (UInt64(probe[7] & 0x7F) << 14)
                | (UInt64(probe[8] & 0x7F) << 7)
                | UInt64(probe[9] & 0x7F)
            let footerSize: UInt64 = (probe[5] & 0x10) != 0 ? 10 : 0
            offset = 10 + tagSize + footerSize
        }
        guard (try? handle.seek(toOffset: offset)) != nil,
              let header = try? handle.read(upToCount: 42),
              header.count == 42,
              header[0] == 0x66, header[1] == 0x4C, header[2] == 0x61, header[3] == 0x43 else {
            return nil
        }
        let blockType = header[4] & 0x7F
        let blockLength = (Int(header[5]) << 16) | (Int(header[6]) << 8) | Int(header[7])
        guard blockType == 0, blockLength >= 34 else { return nil }
        let s = 8
        let sampleRate = (Int(header[s + 10]) << 12) | (Int(header[s + 11]) << 4) | (Int(header[s + 12]) >> 4)
        let bitDepth = ((Int(header[s + 12] & 0x01) << 4) | (Int(header[s + 13]) >> 4)) + 1
        guard sampleRate > 0, bitDepth > 0 else { return nil }
        return (Double(sampleRate), bitDepth)
    }
}

extension PlayerAudioQuality {
    static func losslessBadge(
        kind: Kind,
        source: String,
        spec: AudioFileQualitySpec? = nil,
        fallbackFormat: String? = nil,
        allowsSettings: Bool
    ) -> Self {
        let title = kind == .hiRes ? "高解析度无损" : "无损"
        let formatText = spec?.summary ?? fallbackFormat
        let detail = formatText.map { "\(source) · \($0)" } ?? source
        return Self(title: title, detail: detail, kind: kind, allowsSettings: allowsSettings)
    }
}

extension LibraryToast {
    init(_ notice: PlayerNotice) {
        switch notice {
        case .favorited: self = .favorited
        case .unfavorited: self = .unfavorited
        case .playingNext: self = .playingNext
        case .addedToQueue: self = .addedToQueue
        }
    }
}
