import Foundation

enum NeteasePlaybackReportEndReason: String, Codable, Equatable, Sendable {
    case playend
    case ui
    case interrupt
}

enum NeteasePlaybackReportSource: String, Codable, Equatable, Sendable {
    case list
    case album
}

struct NeteasePendingPlaybackReport: Codable, Equatable, Sendable {
    let id: UUID
    let ownerID: Int64
    let songID: Int64
    let sourceID: Int64?
    let sourceType: NeteasePlaybackReportSource
    let seconds: Int
    let endReason: NeteasePlaybackReportEndReason
    let downloaded: Bool
    let wifi: Bool
    let recordedAt: Date
}

final class NeteasePlaybackReportStore {
    static let retentionInterval: TimeInterval = 7 * 24 * 60 * 60
    static let maxQueuedEntries = 500

    private struct Envelope: Codable {
        var pending: [NeteasePendingPlaybackReport] = []
        var draft: NeteasePendingPlaybackReport?
    }

    private let directory: URL
    private let fileManager: FileManager

    init(directory: URL, fileManager: FileManager = .default) {
        self.directory = directory
        self.fileManager = fileManager
    }

    func loadForFlush(ownerID: Int64, promoteDraft: Bool = false, now: Date = Date()) -> [NeteasePendingPlaybackReport] {
        var envelope = readEnvelope(ownerID: ownerID)
        var changed = prune(&envelope, now: now)
        if promoteDraft, let draft = envelope.draft {
            envelope.draft = nil
            if isFresh(draft, now: now), !envelope.pending.contains(where: { $0.id == draft.id }) {
                envelope.pending.append(draft)
                trimOverflow(&envelope.pending)
            }
            changed = true
        }
        if changed { writeEnvelope(envelope, ownerID: ownerID) }
        return envelope.pending
    }

    func append(_ entry: NeteasePendingPlaybackReport, now: Date = Date()) {
        var envelope = readEnvelope(ownerID: entry.ownerID)
        _ = prune(&envelope, now: now)
        guard isFresh(entry, now: now) else {
            writeEnvelope(envelope, ownerID: entry.ownerID)
            return
        }
        if !envelope.pending.contains(where: { $0.id == entry.id }) {
            envelope.pending.append(entry)
            trimOverflow(&envelope.pending)
        }
        writeEnvelope(envelope, ownerID: entry.ownerID)
    }

    func remove(id: UUID, ownerID: Int64, now: Date = Date()) {
        var envelope = readEnvelope(ownerID: ownerID)
        let before = envelope.pending.count
        envelope.pending.removeAll { $0.id == id }
        let pruned = prune(&envelope, now: now)
        if envelope.pending.count != before || pruned {
            writeEnvelope(envelope, ownerID: ownerID)
        }
    }

    func saveDraft(_ draft: NeteasePendingPlaybackReport?, ownerID: Int64, now: Date = Date()) {
        var envelope = readEnvelope(ownerID: ownerID)
        _ = prune(&envelope, now: now)
        if let draft, isFresh(draft, now: now) {
            envelope.draft = draft
        } else {
            envelope.draft = nil
        }
        writeEnvelope(envelope, ownerID: ownerID)
    }

    func removeAll(ownerID: Int64) {
        try? fileManager.removeItem(at: fileURL(for: ownerID))
    }

    private func fileURL(for ownerID: Int64) -> URL {
        directory.appending(path: "pending-\(ownerID).json", directoryHint: .notDirectory)
    }

    private func isFresh(_ entry: NeteasePendingPlaybackReport, now: Date) -> Bool {
        now.timeIntervalSince(entry.recordedAt) <= Self.retentionInterval
    }

    private func prune(_ envelope: inout Envelope, now: Date) -> Bool {
        let before = envelope.pending.count
        envelope.pending.removeAll { !isFresh($0, now: now) }
        var changed = envelope.pending.count != before
        if let draft = envelope.draft, !isFresh(draft, now: now) {
            envelope.draft = nil
            changed = true
        }
        return changed
    }

    private func trimOverflow(_ pending: inout [NeteasePendingPlaybackReport]) {
        if pending.count > Self.maxQueuedEntries {
            pending.removeFirst(pending.count - Self.maxQueuedEntries)
        }
    }

    private func readEnvelope(ownerID: Int64) -> Envelope {
        let url = fileURL(for: ownerID)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(Envelope.self, from: data) else {
            return Envelope()
        }
        return decoded
    }

    private func writeEnvelope(_ envelope: Envelope, ownerID: Int64) {
        let url = fileURL(for: ownerID)
        if envelope.pending.isEmpty && envelope.draft == nil {
            try? fileManager.removeItem(at: url)
            return
        }
        do {
            try AppStoragePaths.prepareCacheDirectory(directory)
            let data = try JSONEncoder().encode(envelope)
            try data.write(to: url, options: .atomic)
            AppStoragePaths.excludeFromBackup(url)
        } catch {
            AppLogger.failure(AppLogger.playback, "netease.playback.report.persist", error: error)
        }
    }
}
