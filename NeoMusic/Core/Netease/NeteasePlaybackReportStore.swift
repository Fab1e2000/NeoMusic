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
    // Missing fields identify pre-upgrade entries. Never reroute them on upgrade.
    var desktop: Bool? = nil
    var totalSeconds: Int? = nil
    var quality: String? = nil
    var failures: Int? = nil
    var retryAt: Date? = nil

    func isFresh(at now: Date) -> Bool {
        now.timeIntervalSince(recordedAt) <= (desktop == true ? 1800 : NeteasePlaybackReportStore.retentionInterval)
    }

    var uploadName: String {
        let bytes = id.uuid
        let prefix = Int(bytes.0) * 256 + Int(bytes.1)
        let suffix = UInt32(bytes.2) << 24 | UInt32(bytes.3) << 16 | UInt32(bytes.4) << 8 | UInt32(bytes.5)
        return "op_\(10000 + prefix)_0_\(max(1, suffix))"
    }
}

final class NeteasePlaybackReportStore {
    static let retentionInterval: TimeInterval = 7 * 24 * 60 * 60
    static let maxQueuedEntries = 500

    struct Receipt: Codable {
        enum Status: String, Codable { case accepted, rejected, expired, overflow }
        let date: Date
        let seconds: Int
        let desktop: Bool
        let status: Status
    }

    private struct Envelope: Codable {
        var receipts: [Receipt]?

        mutating func settle(_ entry: NeteasePendingPlaybackReport, as status: Receipt.Status) {
            let receipt = Receipt(date: entry.recordedAt, seconds: entry.seconds, desktop: entry.desktop == true, status: status)
            receipts = Array(((receipts ?? []) + [receipt]).suffix(128))
        }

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
                trimOverflow(&envelope)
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
            trimOverflow(&envelope)
        }
        writeEnvelope(envelope, ownerID: entry.ownerID)
    }

    func receipts(ownerID: Int64) -> [Receipt] { readEnvelope(ownerID: ownerID).receipts ?? [] }

    func backOff(_ entry: NeteasePendingPlaybackReport, now: Date) -> TimeInterval {
        var envelope = readEnvelope(ownerID: entry.ownerID)
        guard let index = envelope.pending.firstIndex(where: { $0.id == entry.id }) else { return 30 }
        let count = min(6, (envelope.pending[index].failures ?? 0) + 1)
        envelope.pending[index].failures = count
        let delay = 30 * Double(1 << (count - 1))
        envelope.pending[index].retryAt = now.addingTimeInterval(delay)
        writeEnvelope(envelope, ownerID: entry.ownerID)
        return delay
    }

    func remove(id: UUID, ownerID: Int64, now: Date = Date(), status: Receipt.Status = .accepted) {
        var envelope = readEnvelope(ownerID: ownerID)
        let before = envelope.pending.count
        if let index = envelope.pending.firstIndex(where: { $0.id == id }) {
            let entry = envelope.pending.remove(at: index)
            envelope.settle(entry, as: status)
        }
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
        entry.isFresh(at: now)
    }

    private func prune(_ envelope: inout Envelope, now: Date) -> Bool {
        let before = envelope.pending.count
        for entry in envelope.pending where !isFresh(entry, now: now) {
            envelope.settle(entry, as: .expired)
        }
        envelope.pending.removeAll { !isFresh($0, now: now) }
        var changed = envelope.pending.count != before
        if let draft = envelope.draft, !isFresh(draft, now: now) {
            envelope.settle(draft, as: .expired)
            envelope.draft = nil
            changed = true
        }
        return changed
    }

    private func trimOverflow(_ envelope: inout Envelope) {
        while envelope.pending.count > Self.maxQueuedEntries {
            let oldest = envelope.pending.removeFirst()
            envelope.settle(oldest, as: .overflow)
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
        if envelope.pending.isEmpty && envelope.draft == nil && envelope.receipts == nil {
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
