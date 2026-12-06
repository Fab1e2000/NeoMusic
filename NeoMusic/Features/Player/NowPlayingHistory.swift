import Foundation
import Observation

extension NowPlayingModel {
    struct TrackPlaybackEvent: Identifiable {
        let id = UUID()
        let entryID: UUID
        let song: LibrarySongItem
    }
}

@MainActor @Observable
final class NowPlayingHistory {
    struct Version: Equatable {
        let revision: UInt64
        let owner: String?
        let excludedEvent: UUID?
    }

    private static let maximumEvents = 500
    private var revision: UInt64 = 0
    private var events: [NowPlayingModel.TrackPlaybackEvent] = [] {
        didSet {
            revision &+= 1
            songIDsCache = nil
        }
    }
    @ObservationIgnored private var songIDsCache: Set<String>?
    private var recorded: (generation: UInt64, entry: UUID, event: UUID)?

    func containsSongID(_ id: String) -> Bool {
        if let songIDsCache { return songIDsCache.contains(id) }
        let ids = Set(events.map(\.song.id))
        songIDsCache = ids
        return ids.contains(id)
    }

    func version(owner: String?, generation: UInt64, entry: UUID?) -> Version {
        Version(revision: revision, owner: owner, excludedEvent: currentEvent(generation: generation, entry: entry))
    }

    func visible(owner: String?, generation: UInt64, entry: UUID?) -> [NowPlayingModel.TrackPlaybackEvent] {
        let current = currentEvent(generation: generation, entry: entry)
        return events.filter { $0.id != current && isVisible($0.song, owner: owner) }
    }

    func clear(owner: String?) {
        events.removeAll { isVisible($0.song, owner: owner) }
    }

    func returnToPrevious(generation: UInt64, entry: UUID?, targetEntry: UUID, owner: String?) {
        if let current = currentEvent(generation: generation, entry: entry) {
            events.removeAll { $0.id == current }
        }
        if let last = events.last(where: { isVisible($0.song, owner: owner) }), last.entryID == targetEntry {
            recorded = (generation, targetEntry, last.id)
        }
    }

    func carryRecording(for entry: UUID, to generation: UInt64) {
        if recorded?.entry == entry { recorded?.generation = generation }
    }

    func record(_ resolveSong: @autoclosure () -> LibrarySongItem, generation: UInt64, entry: UUID, owner: String?) {
        guard currentEvent(generation: generation, entry: entry) == nil else { return }
        let song = resolveSong()
        guard isVisible(song, owner: owner) else { return }
        let event = NowPlayingModel.TrackPlaybackEvent(entryID: entry, song: song)
        recorded = (generation, entry, event.id)
        events.append(event)
        if events.count > Self.maximumEvents {
            events.removeFirst(events.count - Self.maximumEvents)
        }
    }

    func updateArtwork(hasResolvedIdentity: Bool, owner: String?,
                       lookup: (String) -> (song: LibrarySongItem, isOffline: Bool)?) -> Bool {
        var changed = false
        for event in events {
            guard let replacement = lookup(event.song.id) else { continue }
            if !replacement.isOffline, let songOwner = event.song.onlineOwnerID,
               !hasResolvedIdentity || songOwner != owner { continue }
            changed = event.song.publishArtwork(from: replacement.song) || changed
        }
        return changed
    }

    private func currentEvent(generation: UInt64, entry: UUID?) -> UUID? {
        guard let recorded, recorded.generation == generation, recorded.entry == entry else { return nil }
        return recorded.event
    }

    private func isVisible(_ song: LibrarySongItem, owner: String?) -> Bool {
        guard let songOwner = song.onlineOwnerID else { return true }
        return songOwner == owner
    }
}
