import Foundation
import Observation
import FrontAMPlayer

@MainActor @Observable final class NeoMusicPlaybackSource: PlayerPlaybackSource {
    private let model: NowPlayingModel
    @ObservationIgnored private var queuePresentation: (version: PlayerQueueVersion, entries: [PlayerQueueEntry])?
    @ObservationIgnored private var historyPresentation: (version: NowPlayingHistory.Version, entries: [PlayerHistoryEntry])?
    @ObservationIgnored private var tracksPresentation: (revision: UInt64, tracks: [PlayerTrack])?
    var tracks: [PlayerTrack] {
        let rev = model.queueRevision
        if let tracksPresentation, tracksPresentation.revision == rev { return tracksPresentation.tracks }
        let mapped = model.occurrences.map { Self.convert($0.song) }
        tracksPresentation = (rev, mapped)
        return mapped
    }
    var isPlaying: Bool {
        get { model.isPlaying }
        set { if model.isPlaying != newValue { model.togglePlayback() } }
    }
    var isLoading: Bool { model.isLoading }
    var issue: String? { model.errorMessage }
    var isCrossfadeEnabled: Bool { model.isAutoMixEnabled }
    var canAutomaticallyContinue: Bool { model.canAutomaticallyContinue }
    var isAutomaticContinuationEnabled: Bool { model.isAutomaticContinuationEnabled }
    var automaticContinuationDescription: String {
        let source = model.isAutomaticContinuationEnabled ? "心动模式" : model.playbackSourceTitle
        return source.flatMap { $0.isEmpty ? nil : "来自\($0)" } ?? "接下来播放的歌曲"
    }
    var currentQueueIndex: Int { model.currentIndex }
    var playbackGeneration: UInt64 { model.playbackGeneration }
    var currentTrack: PlayerTrack? { item(at: currentQueueIndex)?.track }
    var duration: Double { model.duration }
    var progress: Double { model.liveElapsed }
    var timelineAnchor: PlayerTimelineAnchor {
        Self.convert(model.timelineAnchor)
    }
    var visualHandoff: PlayerVisualHandoff? {
        guard let (outgoing, handoff) = model.presentedAutoMix else { return nil }
        let destination = model.activeAutoMixDestination.flatMap { active in
            item(at: active.index).map { item in
                PlayerVisualHandoff.Destination(track: item.track, queueIndex: item.index,
                                                playbackGeneration: model.playbackGeneration &+ 1,
                                                timeline: Self.convert(active.timing.incomingTimeline))
            }
        }
        return PlayerVisualHandoff(outgoingTrack: Self.convert(outgoing), startedAt: handoff.startedAt,
                                   outgoingFraction: handoff.outgoingFraction, destination: destination)
    }
    private static func convert(_ anchor: PlaybackTimelineAnchor) -> PlayerTimelineAnchor {
        PlayerTimelineAnchor(baseElapsed: anchor.baseElapsed, hostTimestamp: anchor.hostTimestamp,
                             rate: anchor.rate, duration: anchor.duration)
    }
    var isShuffled: Bool { model.isShuffled }
    var repeatMode: PlayerRepeatMode { switch model.repeatMode { case .off: .off; case .all: .all; case .one: .one } }
    var canPlayNext: Bool {
        if let destination = model.activeAutoMixDestination {
            return model.occurrences.indices.contains(destination.index + 1)
                || model.tailContinuation != nil
                || model.repeatMode == .all
        }
        return model.canSkipForward
    }
    private var previousIndex: Int {
        if currentQueueIndex > 0 { return currentQueueIndex - 1 }
        if repeatMode == .all && !model.queueContinues && count > 1 { return count - 1 }
        return -1
    }
    var canPlayPrevious: Bool {
        model.activeAutoMixDestination != nil || model.occurrences.indices.contains(previousIndex)
    }
    private var count: Int { model.occurrences.count }
    var previousInOrder: PlayerAdjacentTrack? { item(at: previousIndex) }
    var nextInOrder: PlayerAdjacentTrack? { item(at: currentQueueIndex + 1 < count ? currentQueueIndex + 1 : repeatMode == .all && !model.queueContinues ? 0 : -1) }
    var adjacentArtworkURLs: [URL] {
        let prevIdx = previousIndex
        let nextIdx = currentQueueIndex + 1 < count ? currentQueueIndex + 1 : (repeatMode == .all && !model.queueContinues ? 0 : -1)
        var result: [URL] = []
        if model.occurrences.indices.contains(prevIdx), let url = Self.coverURL(for: model.occurrences[prevIdx].song) {
            result.append(url)
        }
        if model.occurrences.indices.contains(nextIdx), let url = Self.coverURL(for: model.occurrences[nextIdx].song),
           result.first != url {
            result.append(url)
        }
        return result
    }
    private var upcomingAnchorIndex: Int {
        model.activeAutoMixDestination?.index ?? currentQueueIndex
    }

    private var handoffExcludedIndex: Int? {
        guard model.activeAutoMixDestination != nil,
              repeatMode == .all, !model.queueContinues else { return nil }
        return currentQueueIndex
    }

    private func upcomingIndices(limit: Int? = nil) -> [Int] {
        let anchor = upcomingAnchorIndex
        guard model.occurrences.indices.contains(anchor) else { return [] }
        let excluded = handoffExcludedIndex
        var indices: [Int] = []
        if let limit { indices.reserveCapacity(limit) }
        func appendRange(_ range: Range<Int>) {
            for index in range {
                if let limit, indices.count >= limit { return }
                if index == excluded { continue }
                indices.append(index)
            }
        }
        appendRange((anchor + 1)..<count)
        if repeatMode == .all && !model.queueContinues {
            appendRange(0..<anchor)
        }
        return indices
    }

    var upcoming: [PlayerAdjacentTrack] {
        upcomingIndices().compactMap(item(at:))
    }

    var upcomingQueueVersion: PlayerQueueVersion {
        PlayerQueueVersion(revision: model.queueRevision, index: upcomingAnchorIndex, repeatMode: repeatMode,
                             queueContinues: model.queueContinues, excludedIndex: handoffExcludedIndex)
    }

    var upcomingQueueEntries: [PlayerQueueEntry] {
        let version = upcomingQueueVersion
        if let queuePresentation, queuePresentation.version == version {
            return queuePresentation.entries
        }
        guard model.occurrences.indices.contains(upcomingAnchorIndex) else {
            queuePresentation = (version, [])
            return []
        }
        let interval = PerformanceDiagnostics.begin("QueueProjection")
        defer { PerformanceDiagnostics.end("QueueProjection", interval) }
        let entries = upcomingIndices(limit: 20).compactMap { index -> PlayerQueueEntry? in
            guard model.occurrences.indices.contains(index) else { return nil }
            let entry = model.occurrences[index]
            let song = entry.song
            return PlayerQueueEntry(id: entry.id, queueIndex: index, artworkIdentity: song.artworkIdentity) {
                Self.convert(song)
            }
        }
        queuePresentation = (version, entries)
        return entries
    }

    var playbackHistory: [PlayerHistoryEntry] {
        let version = model.playbackHistoryVersion
        if let historyPresentation, historyPresentation.version == version { return historyPresentation.entries }
        let entries = model.playbackHistory.map { event in
            let song = event.song
            return PlayerHistoryEntry(id: event.id, artworkIdentity: song.artworkIdentity) {
                Self.convert(song)
            }
        }
        historyPresentation = (version, entries)
        return entries
    }

    init(model: NowPlayingModel) { self.model = model }
    private func item(at index: Int) -> PlayerAdjacentTrack? {
        guard model.occurrences.indices.contains(index) else { return nil }
        return .init(index: index, track: Self.convert(model.occurrences[index].song))
    }
    func togglePlayback() { guard currentTrack != nil else { return }; isPlaying.toggle() }
    func seek(to value: Double) { guard value.isFinite else { return }; model.elapsed = min(duration, max(0, value)) }
    func seekPresentedProgress(to value: Double) {
        guard value.isFinite else { return }
        if let destination = model.activeAutoMixDestination {
            let limit = destination.timing.incomingTimeline.duration
            let target = limit > 0 ? min(limit, max(0, value)) : max(0, value)
            model.select(destination.index, at: target)
        } else {
            seek(to: value)
        }
    }
    func next() {
        if let destination = model.activeAutoMixDestination {
            let nextIndex = destination.index + 1
            if model.occurrences.indices.contains(nextIndex) {
                model.select(nextIndex)
            } else if let tailContinuation = model.tailContinuation {
                let incomingElapsed = destination.timing.incomingTimeline.elapsed()
                let limit = destination.timing.incomingTimeline.duration
                let position = limit > 0 ? min(limit, max(0, incomingElapsed)) : max(0, incomingElapsed)
                model.select(destination.index, at: position)
                model.replenish(tailContinuation, true, false)
            } else if model.repeatMode == .all, model.hasCurrent {
                model.select(0)
            }
            return
        }
        model.skipForward()
    }
    func previous() {
        if let destination = model.activeAutoMixDestination {
            if destination.timing.incomingTimeline.elapsed() > 3 {
                model.select(destination.index, at: 0)
            } else {
                model.select(model.currentIndex, at: 0)
            }
            return
        }
        model.skipBackward()
    }
    func skip(toQueueIndex index: Int) { model.select(index) }
    func playFromQueue(at index: Int) { skip(toQueueIndex: index); isPlaying = currentTrack != nil }
    func playFromHistory(_ eventID: UUID) { model.playFromHistory(eventID) }
    func clearPlaybackHistory() { model.clearPlaybackHistory() }
    func enqueue(_ track: PlayerTrack, next: Bool) {
        guard let song = model.occurrences.first(where: { $0.song.id == track.id })?.song else { return }
        if next { model.insertNext([song]) } else { model.appendLater([song]) }
    }
    func enqueueHistoryEvent(_ eventID: UUID, next: Bool) -> Bool {
        guard let event = model.playbackHistory.first(where: { $0.id == eventID }) else { return false }
        if next { model.insertNext([event.song]) } else { model.appendLater([event.song]) }
        return true
    }
    func toggleShuffle() { model.isShuffled.toggle() }
    func cycleRepeatMode() { model.cycleRepeat() }
    func toggleCrossfade() { model.isAutoMixEnabled.toggle() }
    func toggleAutomaticContinuation() { model.toggleAutomaticContinuation() }
    func moveUpcomingQueueItems(fromOffsets source: IndexSet, toOffset destination: Int) {
        model.reorderUpcoming(indices: upcomingQueueEntries.map(\.queueIndex), fromOffsets: source, toOffset: destination)
    }
    func removeFromQueue(at index: Int) {
        guard model.activeAutoMixDestination?.index != index else { return }
        model.removeQueueEntry(at: index)
    }
    private static func coverURL(for song: LibrarySongItem) -> URL? {
        if let url = song.artworkURL { return url }
        if case .file(let url) = song.artwork { return url }
        return nil
    }
    private static func convert(_ song: LibrarySongItem) -> PlayerTrack {
        .init(id: song.id, title: song.title, artists: song.artist, albumTitle: song.album,
              coverURL: coverURL(for: song), duration: Double(song.duration), artworkLoadID: song.artwork.loadID)
    }
}

extension PlayerState {
    convenience init(model: NowPlayingModel) { self.init(source: NeoMusicPlaybackSource(model: model)) }
}
