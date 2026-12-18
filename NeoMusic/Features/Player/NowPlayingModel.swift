import SwiftUI
import AVFoundation
import MediaPlayer
import UIKit

protocol PlaybackErrorClassifying: Error {
    var actionablePlaybackMessage: String? { get }
}

@MainActor @Observable
final class NowPlayingModel {
    enum RepeatMode: String, Codable, Sendable { case off, all, one }

    private let history = NowPlayingHistory()
    private var currentEntryID: UUID? { hasCurrent ? occurrences[currentIndex].id : nil }

    var playbackHistoryVersion: NowPlayingHistory.Version {
        history.version(owner: resolvedOnlineOwnerID, generation: playbackGeneration, entry: currentEntryID)
    }

    var playbackHistory: [TrackPlaybackEvent] {
        history.visible(owner: resolvedOnlineOwnerID, generation: playbackGeneration, entry: currentEntryID)
    }

    @ObservationIgnored private var recentSongCache: (version: NowPlayingHistory.Version, songs: [LibrarySongItem])?

    var recentlyPlayedSongs: [LibrarySongItem] {
        let version = history.version(owner: resolvedOnlineOwnerID, generation: 0, entry: nil)
        if let cache = recentSongCache, cache.version == version { return cache.songs }
        var seen = Set<String>()
        let songs: [LibrarySongItem] = history.visible(owner: resolvedOnlineOwnerID, generation: 0, entry: nil)
            .reversed().compactMap { seen.insert($0.song.id).inserted ? $0.song : nil }
        recentSongCache = (version, songs)
        return songs
    }

    func clearPlaybackHistory() { history.clear(owner: resolvedOnlineOwnerID) }

    func playFromHistory(_ eventID: UUID) {
        guard let event = playbackHistory.first(where: { $0.id == eventID }) else { return }
        if hasCurrent {
            insertNext([event.song], userQueued: false)
            select(currentIndex + 1)
            if !isPlaying, errorMessage == nil { togglePlayback() }
        } else {
            play([event.song], from: "历史记录", shuffled: false)
        }
    }

    struct QueueOccurrence: Identifiable, Equatable {
        let id: UUID
        var song: LibrarySongItem

        init(_ song: LibrarySongItem, id: UUID = UUID()) {
            self.id = id
            self.song = song
        }
    }

    var occurrences: [QueueOccurrence] { didSet { queueRevision &+= 1; updateRemoteCommandAvailability(); if !applyingState { onWidgetStateChange?() } } }
    var queue: [LibrarySongItem] { occurrences.map(\.song) }
    var entryIDs: [UUID] { occurrences.map(\.id) }
    private(set) var queueRevision: UInt64 = 0
    private(set) var playbackGeneration: UInt64 = 0
    private(set) var queueGeneration: UInt64 = 0
    var currentIndex: Int { didSet { updateRemoteCommandAvailability(); if !applyingState { onWidgetStateChange?() } } }
    var originalOrder: [UUID] = []
    private var applyingState = false
    var isPlaying: Bool { didSet { if !applyingState, oldValue != isPlaying { onWidgetStateChange?() } } }
    @ObservationIgnored private var idleAnchorTimestamp: TimeInterval = ProcessInfo.processInfo.systemUptime
    private var storedElapsed: Double {
        didSet {
            if storedElapsed != oldValue {
                idleAnchorTimestamp = ProcessInfo.processInfo.systemUptime
            }
        }
    }
    var elapsed: Double {
        get { timelineAnchor.elapsed() }
        set {
            storedElapsed = newValue
            if !updatingTime && !applyingState {
                lastAutoMixHandoff = nil
                audio?.seek(to: newValue)
                saveQueue()
                updateNowPlaying()
            }
        }
    }
    var repeatMode = RepeatMode.all {
        didSet {
            if !applyingState {
                if repeatMode != .off { stopAutomaticContinuation() }
                prepareNext()
            }
            updateRemoteCommandAvailability()
            saveQueue()
            if !applyingState { onWidgetStateChange?() }
        }
    }
    var isShuffled = false { didSet {
        guard !applyingState, oldValue != isShuffled, hasCurrent else { return }
        if isShuffled { originalOrder = entryIDs + suspended.map(\.id) }
        let start = currentIndex + 1
        let order = Dictionary(originalOrder.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { a, _ in a })
        if isShuffled {
            suspended.shuffle()
            occurrences[start...].shuffle()
        } else {
            func precedes(_ lhs: QueueOccurrence, _ rhs: QueueOccurrence) -> Bool {
                order[lhs.id, default: Int.max] < order[rhs.id, default: Int.max]
            }
            suspended.sort(by: precedes)
            occurrences[start...].sort(by: precedes)
        }
        prepareNext(); saveQueue()
    } }
    static let guestSourceOwnerID = "guest"

    private var savedSourceTitle: String?
    private var sourceOwnerID: String?
    private var sourceTitleAwaitingIdentity = false
    var sourceTitle: String? {
        get {
            if sourceTitleAwaitingIdentity { return nil }
            if hasResolvedOnlineIdentity, !Self.sourceOwner(sourceOwnerID, matches: resolvedOnlineOwnerID) { return nil }
            return savedSourceTitle
        }
        set { savedSourceTitle = newValue }
    }
    var continuation: PlaybackQueueContinuation? { didSet { updateRemoteCommandAvailability() } }
    var userQueuedIDs: Set<UUID> = []
    var pendingPlay: PendingPlay?
    var onCollectionPlaybackStarted: ((PlaybackCollectionReference) -> Void)?
    struct PlaybackReportingEvent: Equatable {
        let song: LibrarySongItem
        let collection: PlaybackCollectionReference?
        let playedSeconds: Int
        let completed: Bool
    }
    @ObservationIgnored var onPlaybackConfirmed: ((LibrarySongItem, PlaybackCollectionReference?) -> Void)?
    @ObservationIgnored var onPlaybackFinished: ((PlaybackReportingEvent) -> Void)?
    var queueContinues: Bool { continuation != nil }
    var replenishQueue: ((_ continuation: PlaybackQueueContinuation, _ shouldAdvance: Bool, _ playbackEnded: Bool) -> Void)?
    var recommendationOwner: ((LibrarySongItem) -> String?)?
    var fetchRecommendations: (@MainActor (LibrarySongItem) async throws -> [LibrarySongItem])?
    var onRecommendationsQueued: (() -> Void)?
    @ObservationIgnored var onRecommendationUnavailable: (() -> Void)?
    var canAutomaticallyContinue: Bool { hasCurrent && recommendationOwner?(current) != nil }
    var pendingRecommendation: PlaybackQueueContinuation? { didSet { updateRemoteCommandAvailability() } }
    var isAutomaticContinuationEnabled: Bool { pendingRecommendation != nil || continuation?.kind == .recommendations }
    var hasRecommendationBatch = false
    var suspended: [QueueOccurrence] = [] { didSet { cachedQueueContent = nil } }
    var recommendedEntries = Set<UUID>()
    @ObservationIgnored var recommendationTask: Task<Void, Never>?
    var advanceAfterRecommendations: UUID?
    var endedWaitingForRecommendations = false

    private var pendingCollection: PlaybackCollectionReference?
    @ObservationIgnored private var activeCollection: PlaybackCollectionReference?
    private struct ActiveReportingSession {
        let generation: UInt64
        let entryID: UUID
        let song: LibrarySongItem
        let collection: PlaybackCollectionReference?
        var maxElapsed: Double
    }
    @ObservationIgnored private var activeReportingSession: ActiveReportingSession?

    struct PendingPlay: Identifiable {
        var songs: [LibrarySongItem]
        let source: String
        let shuffled: Bool
        var startingIndex: Int? = nil
        var collection: PlaybackCollectionReference? = nil
        var continuation: PlaybackQueueContinuation? = nil
        var sourceOwnerID: String? = nil
        var onStarted: (() -> Void)? = nil
        let id = UUID()

        @MainActor func belongs(to ownerID: String?, canPlayOffline: @MainActor (LibrarySongItem) -> Bool) -> Bool {
            NowPlayingModel.sourceOwner(sourceOwnerID, matches: ownerID)
                && NowPlayingModel.sourceOwner(collection?.ownerID, matches: ownerID)
                && NowPlayingModel.sourceOwner(continuation?.ownerID, matches: ownerID)
                && songs.allSatisfy { $0.onlineOwnerID == nil || $0.onlineOwnerID == ownerID || canPlayOffline($0) }
        }
    }

    static let unifiedPlaybackErrorMessage = "暂时无法播放此歌曲，请稍后重试。"
    static let defaultPlaybackRetryDelays: [Duration] = [.milliseconds(350), .milliseconds(800)]

    init(queue: [LibrarySongItem], currentIndex: Int, isPlaying: Bool = true, elapsed: Double = 1,
         playbackRetryDelays: [Duration] = NowPlayingModel.defaultPlaybackRetryDelays,
         makeAudioEngine: @escaping @MainActor () -> LocalPlaybackEngine = { LocalPlaybackEngine() }) {
        self.occurrences = queue.map { QueueOccurrence($0) }
        self.currentIndex = min(max(0, currentIndex), max(0, queue.count - 1))
        self.isPlaying = isPlaying
        self.storedElapsed = elapsed
        self.playbackRetryDelays = playbackRetryDelays
        self.makeAudioEngine = makeAudioEngine
    }

    var hasCurrent: Bool { occurrences.indices.contains(currentIndex) }
    var current: LibrarySongItem { hasCurrent ? occurrences[currentIndex].song : LibrarySongItem(id: "", title: "未在播放", artist: "", album: "", albumArtist: "", trackNumber: 0, artwork: .missing) }
    var duration: Double {
        if let duration = audio?.duration, duration > 0 { return duration }
        return Double(max(current.duration, 1))
    }
    var timelineAnchor: PlaybackTimelineAnchor {
        if let audio, hasCurrent, loadedEntry == occurrences[currentIndex].id {
            let anchor = audio.timelineAnchor
            let effectiveRate = (isPlaying && !audio.isLoading && audio.error == nil) ? anchor.rate : 0
            return PlaybackTimelineAnchor(
                baseElapsed: anchor.baseElapsed,
                hostTimestamp: anchor.hostTimestamp,
                rate: effectiveRate,
                duration: anchor.duration
            )
        }
        return PlaybackTimelineAnchor(
            baseElapsed: storedElapsed,
            hostTimestamp: idleAnchorTimestamp,
            rate: 0,
            duration: 0
        )
    }
    var liveElapsed: Double { timelineAnchor.elapsed() }
    var isLoading: Bool { resolvingResource || retryingPlayback || (audio?.isLoading ?? false) || (audio?.isActivating ?? false) }
    var spectrumAnalyzer: ThreadSafeSpectrumAnalyzer? { audio?.spectrumAnalyzer }

    func spectrumLevels() -> [Float] { audio?.spectrumLevels() ?? Array(repeating: 0, count: 5) }
    var autoMixThreshold = AutoMixThreshold(rawValue: UserDefaults.standard.string(forKey: AppDefaultsKey.autoMixThreshold) ?? "") ?? .standard {
        didSet {
            UserDefaults.standard.set(autoMixThreshold.rawValue, forKey: AppDefaultsKey.autoMixThreshold)
            audio?.autoMixThreshold = autoMixThreshold
        }
    }
    var isAutoMixEnabled = UserDefaults.standard.bool(forKey: AppDefaultsKey.autoMixEnabled) {
        didSet {
            UserDefaults.standard.set(isAutoMixEnabled, forKey: AppDefaultsKey.autoMixEnabled)
            audio?.autoMixEnabled = isAutoMixEnabled
        }
    }
    private var lastAutoMixHandoff: (outgoing: LibrarySongItem, timing: AutoMixHandoff, generation: UInt64)?
    var activeAutoMixDestination: (index: Int, timing: AutoMixHandoff)? {
        guard isPlaying, isAutoMixEnabled, let handoff = audio?.autoMixHandoff,
              let index = nextPlaybackIndex, index != currentIndex, preparedEntry == occurrences[index].id else { return nil }
        return (index, handoff)
    }
    var presentedAutoMix: (LibrarySongItem, AutoMixHandoff)? {
        if let destination = activeAutoMixDestination { return (current, destination.timing) }
        guard isPlaying, isAutoMixEnabled, let handoff = lastAutoMixHandoff,
              handoff.generation == playbackGeneration else { return nil }
        return (handoff.outgoing, handoff.timing)
    }
    var autoMixStatus: String? { audio?.autoMixStatus }

    private(set) var isCrossfadeEnabled = false
    func toggleCrossfade() { isCrossfadeEnabled.toggle(); audio?.crossfadeEnabled = isCrossfadeEnabled; saveQueue() }

    var previous: LibrarySongItem? { occurrences.indices.contains(currentIndex - 1) ? occurrences[currentIndex - 1].song : nil }
    var next: LibrarySongItem? { occurrences.indices.contains(currentIndex + 1) ? occurrences[currentIndex + 1].song : nil }
    private var tailContinuation: PlaybackQueueContinuation? {
        continuation ?? (repeatMode == .off ? pendingRecommendation : nil)
    }
    var canSkipForward: Bool { hasCurrent && (next != nil || tailContinuation != nil || repeatMode == .all) }
    var upcoming: [LibrarySongItem] { occurrences.dropFirst(currentIndex + 1).map(\.song) }
    var hasUserQueuedUpcoming: Bool { occurrences.dropFirst(currentIndex + 1).contains { userQueuedIDs.contains($0.id) } }

    func togglePlayback() {
        guard hasCurrent else { return }
        isPlaying.toggle()
        if isPlaying {
            if loadedEntry == occurrences[currentIndex].id, audio?.error == nil, !retryingPlayback { audio?.play() }
            else { startCurrent(at: elapsed) }
        } else {
            cancelPlaybackRetry()
            lastAutoMixHandoff = nil
            advanceAfterRecommendations = nil
            endedWaitingForRecommendations = false
            audio?.pause()
            saveQueue()
            updateNowPlaying()
        }
    }

    func retryCurrentPlayback() {
        guard hasCurrent else { errorMessage = nil; return }
        errorMessage = nil
        isPlaying = true
        startCurrent(at: elapsed)
    }

    func skipForward() {
        guard canSkipForward else { return }
        guard next != nil else {
            if let tailContinuation { replenish(tailContinuation, true, false); return }
            if repeatMode == .all && hasCurrent { select(0) }
            return
        }
        select(currentIndex + 1)
        if let continuation { replenish(continuation, false, false) }
    }

    func skipBackward() {
        if liveElapsed > 3 {
            seek(to: 0, source: .previous)
            return
        }
        let targetIndex: Int? = if occurrences.indices.contains(currentIndex - 1) {
            currentIndex - 1
        } else if repeatMode == .all, !queueContinues, occurrences.count > 1 {
            occurrences.count - 1
        } else {
            nil
        }
        guard let targetIndex else {
            seek(to: 0, source: .previous)
            return
        }
        history.returnToPrevious(generation: playbackGeneration, entry: currentEntryID,
            targetEntry: occurrences[targetIndex].id, owner: resolvedOnlineOwnerID)
        select(targetIndex)
    }

    func select(_ index: Int, at position: Double = 0) {
        guard occurrences.indices.contains(index) else { return }
        if index != currentIndex {
            finishReportingSession(completed: false)
        }
        if position == 0, index != currentIndex, hasCurrent,
           loadedEntry == occurrences[currentIndex].id, preparedEntry == occurrences[index].id,
           audio?.advancePrepared() == true {
            return
        }
        let selectedEntry = occurrences[index].id
        currentIndex = index
        userQueuedIDs.remove(selectedEntry)
        playbackGeneration &+= 1
        history.carryRecording(for: selectedEntry, to: playbackGeneration)
        lastAutoMixHandoff = nil
        updatingTime = true; elapsed = position; updatingTime = false
        startCurrent(at: position)
        if let continuation { replenish(continuation, false, false) }
    }

    func reorderUpcoming(indices: [Int], fromOffsets: IndexSet, toOffset: Int) {
        guard indices.allSatisfy({ occurrences.indices.contains($0) && $0 != currentIndex }),
              Set(indices).count == indices.count, fromOffsets.allSatisfy({ indices.indices.contains($0) }),
              toOffset >= 0, toOffset <= indices.count else { return }
        var moved = indices.map { occurrences[$0] }
        moved.move(fromOffsets: fromOffsets, toOffset: toOffset)
        var reordered = occurrences
        for (slot, entry) in zip(indices, moved) { reordered[slot] = entry }
        occurrences = reordered
        prepareNext(); saveQueue()
    }
    func removeQueueEntry(at index: Int) {
        guard occurrences.indices.contains(index), index != currentIndex else { return }
        let entry = occurrences.remove(at: index).id
        recommendedEntries.remove(entry)
        if index < currentIndex { currentIndex -= 1 }
        originalOrder.removeAll { $0 == entry }; userQueuedIDs.remove(entry)
        prepareNext(); saveQueue()
    }

    func canPlayOffline(_ song: LibrarySongItem) -> Bool {
        if song.isOnline || song.displaySource.isCatalogGuest { return offlineSong?(song.id) != nil }
        return song.unavailabilityReason == nil
    }

    func requestPlay(_ songs: [LibrarySongItem], from source: String, shuffled: Bool,
                     collection: PlaybackCollectionReference? = nil,
                     continuation: PlaybackQueueContinuation? = nil, sourceOwnerID: String? = nil, givesFeedback: Bool = true,
                     onStarted: (() -> Void)? = nil) {
        requestPlay(PendingPlay(songs: songs, source: source, shuffled: shuffled, collection: collection,
                                continuation: continuation, sourceOwnerID: sourceOwnerID, onStarted: onStarted), givesFeedback: givesFeedback)
    }

    func requestPlay(_ songs: [LibrarySongItem], startingAt index: Int, from source: String,
                     collection: PlaybackCollectionReference? = nil,
                     continuation: PlaybackQueueContinuation? = nil, sourceOwnerID: String? = nil, givesFeedback: Bool = true,
                     onStarted: (() -> Void)? = nil) {
        guard songs.indices.contains(index) else { return }
        requestPlay(PendingPlay(songs: songs, source: source, shuffled: false, startingIndex: index,
                                collection: collection, continuation: continuation, sourceOwnerID: sourceOwnerID, onStarted: onStarted),
                    givesFeedback: givesFeedback)
    }

    private func requestPlay(_ request: PendingPlay, givesFeedback: Bool) {
        guard !request.songs.isEmpty else { return }
        var selection = request
        if LibraryNetworkAccess.isOffline {
            let indices = request.songs.indices.filter { canPlayOffline(request.songs[$0]) }
            if indices.isEmpty || request.startingIndex.map({ !indices.contains($0) }) == true {
                _ = LibraryNetworkAccess.allowOnlineAction()
                return
            }
            selection.startingIndex = request.startingIndex.flatMap { indices.firstIndex(of: $0) }
            selection.songs = indices.map { request.songs[$0] }
        }
        selection.sourceOwnerID = playbackOwner(for: selection.songs, collection: selection.collection,
                                                    continuation: selection.continuation, explicitOwner: selection.sourceOwnerID)
        guard !hasResolvedOnlineIdentity || selection.belongs(to: resolvedOnlineOwnerID, canPlayOffline: canPlayOffline) else { return }
        if givesFeedback { LibraryHaptics.impact() }
        if hasUserQueuedUpcoming { pendingPlay = selection }
        else { start(selection) }
    }

    func confirmPendingPlay() {
        guard let pending = pendingPlay else { return }
        pendingPlay = nil
        start(pending)
    }

    private func start(_ pending: PendingPlay) {
        guard !hasResolvedOnlineIdentity || pending.belongs(to: resolvedOnlineOwnerID, canPlayOffline: canPlayOffline) else { return }
        if let index = pending.startingIndex {
            play(pending.songs, startingAt: index, from: pending.source, collection: pending.collection, continuation: pending.continuation,
                 sourceOwnerID: pending.sourceOwnerID)
        } else {
            play(pending.songs, from: pending.source, shuffled: pending.shuffled, collection: pending.collection, continuation: pending.continuation,
                 sourceOwnerID: pending.sourceOwnerID)
        }
        pending.onStarted?()
    }

    private static func sourceOwner(_ sourceOwnerID: String?, matches ownerID: String?) -> Bool {
        sourceOwnerID == nil || sourceOwnerID == (ownerID ?? guestSourceOwnerID)
    }

    private func playbackOwner(for songs: [LibrarySongItem], collection: PlaybackCollectionReference?,
                               continuation: PlaybackQueueContinuation?, explicitOwner: String?) -> String? {
        explicitOwner ?? collection?.ownerID ?? continuation?.ownerID ?? songs.lazy.compactMap { song in
            guard let owner = song.onlineOwnerID else { return nil }
            if self.hasResolvedOnlineIdentity, owner != self.resolvedOnlineOwnerID, self.canPlayOffline(song) { return nil }
            return owner
        }.first
    }

    func play(_ songs: [LibrarySongItem], from source: String, shuffled: Bool,
              collection: PlaybackCollectionReference? = nil, continuation: PlaybackQueueContinuation? = nil,
              sourceOwnerID: String? = nil) {
        guard !songs.isEmpty else { return }
        finishReportingSession(completed: false)
        pendingPlay = nil
        stopAutomaticContinuation()
        pendingCollection = collection
        activeCollection = collection
        queueRestorationFailed = false
        pendingRestoredSongs = [:]
        userQueuedIDs = []
        applyingState = true
        let original = songs.map { QueueOccurrence($0) }
        occurrences = shuffled ? original.shuffled() : original
        originalOrder = original.map(\.id)
        currentIndex = 0
        elapsed = 0
        isShuffled = shuffled
        applyingState = false
        queueGeneration &+= 1
        playbackGeneration &+= 1
        isPlaying = true
        self.sourceOwnerID = playbackOwner(for: songs, collection: collection, continuation: continuation, explicitOwner: sourceOwnerID)
        savedSourceTitle = source
        sourceTitleAwaitingIdentity = false
        startQueue(continuation: continuation)
    }

    func play(_ songs: [LibrarySongItem], startingAt index: Int, from source: String,
              collection: PlaybackCollectionReference? = nil, continuation: PlaybackQueueContinuation? = nil,
              sourceOwnerID: String? = nil) {
        guard songs.indices.contains(index) else { return }
        finishReportingSession(completed: false)
        pendingPlay = nil
        stopAutomaticContinuation()
        pendingCollection = collection
        activeCollection = collection
        queueRestorationFailed = false
        pendingRestoredSongs = [:]
        userQueuedIDs = []
        applyingState = true
        occurrences = songs.map { QueueOccurrence($0) }
        originalOrder = entryIDs
        isShuffled = false
        currentIndex = index
        elapsed = 0
        applyingState = false
        queueGeneration &+= 1
        playbackGeneration &+= 1
        isPlaying = true
        self.sourceOwnerID = playbackOwner(for: songs, collection: collection, continuation: continuation, explicitOwner: sourceOwnerID)
        savedSourceTitle = source
        sourceTitleAwaitingIdentity = false
        startQueue(continuation: continuation)
    }

    private func startQueue(continuation: PlaybackQueueContinuation?) {
        self.continuation = continuation
        if continuation?.kind == .recommendations {
            hasRecommendationBatch = true
            recommendedEntries = Set(entryIDs)
            repeatMode = .off
        }
        startCurrent()
    }

    func insertNext(_ songs: [LibrarySongItem], userQueued: Bool = true) {
        guard !songs.isEmpty else { return }
        queueRestorationFailed = false
        let additions = songs.map { QueueOccurrence($0) }
        let ids = additions.map(\.id)
        let position = min(currentIndex + 1, occurrences.count)
        occurrences.insert(contentsOf: additions, at: position)
        originalOrder.append(contentsOf: ids)
        if userQueued { userQueuedIDs.formUnion(ids) }
        prepareNext()
        saveQueue()
    }

    func appendLater(_ songs: [LibrarySongItem]) {
        appendToEnd(songs, userQueued: true)
    }

    func appendContinuing(_ songs: [LibrarySongItem]) {
        appendToEnd(songs, userQueued: false)
    }

    func appendToEnd(_ songs: [LibrarySongItem], userQueued: Bool, recommended: Bool = false) {
        guard !songs.isEmpty else { return }
        let previousNextEntry = nextPlaybackIndex.map { occurrences[$0].id }
        queueRestorationFailed = false
        let additions = songs.map { QueueOccurrence($0) }
        let ids = additions.map(\.id)
        occurrences.append(contentsOf: additions)
        originalOrder.append(contentsOf: ids)
        if recommended { recommendedEntries.formUnion(ids) }
        if userQueued { userQueuedIDs.formUnion(ids) }
        if recommended || nextPlaybackIndex.map({ occurrences[$0].id }) != previousNextEntry { prepareNext() }
        saveQueue()
    }

    func cycleRepeat() {
        repeatMode = switch repeatMode {
        case .off: .all
        case .all: .one
        case .one: .off
        }
    }
    private var audio: LocalPlaybackEngine?
    @ObservationIgnored private let makeAudioEngine: @MainActor () -> LocalPlaybackEngine
    var hasAudioEngine: Bool { audio != nil }
    @ObservationIgnored private var mediaSession: PlaybackMediaSession?
    @ObservationIgnored private var lastPublishedPlaybackRate: Double?
    @ObservationIgnored private var lastPublishedEntryID: UUID?
    @ObservationIgnored private var bufferingPublishTask: Task<Void, Never>?
    @ObservationIgnored var bufferingPublishGracePeriod: Duration = .milliseconds(400)
    private var loadedEntry: UUID? { didSet { loadedResourceURL = nil } }
    @ObservationIgnored private var loadedResourceURL: URL?
    @ObservationIgnored private var preparedEntry: UUID? { didSet { preparedResourceMetadata = nil } }
    @ObservationIgnored private var preparedResourceMetadata: (url: URL, quality: String?)?
    @ObservationIgnored private var configuringAudio = false
    @ObservationIgnored private var lastSavedPlaybackTime = Date.distantPast
    @ObservationIgnored private var resolveResource: (@MainActor (String) async throws -> PlaybackResource)?
    @ObservationIgnored var shouldRetainSavedFavorite: ((LibrarySongItem) -> Bool)?
    @ObservationIgnored private var offlineSong: (@MainActor (String) -> LibrarySongItem?)?
    @ObservationIgnored private var downloadedHistorySong: (@MainActor (String, URL) -> LibrarySongItem?)?
    private var offlineSongIDs: Set<String> = []
    @ObservationIgnored private var resourceTask: Task<Void, Never>?
    private struct PreloadTarget: Equatable {
        let entry: UUID
        let songID: String
        let needsNetwork: Bool
    }

    @ObservationIgnored private var requestedNext: PreloadTarget?
    @ObservationIgnored private var nextResourceTask: Task<Void, Never>?
    @ObservationIgnored private var resourceRevision = UUID()
    private var resolvingResource = false
    private var retryingPlayback = false
    @ObservationIgnored private var playbackRetryTask: Task<Void, Never>?
    @ObservationIgnored private var playbackRetryCount = 0
    @ObservationIgnored private let playbackRetryDelays: [Duration]
    private(set) var actualQuality: String?
    @ObservationIgnored private var resolveURL: ((String) -> URL?)?
    @ObservationIgnored private var persistenceURL: URL?
    @ObservationIgnored private let queuePersistence = PlaybackQueuePersistence()
    @ObservationIgnored private let persistenceQueue = BackgroundTaskPersistenceQueue()
    @ObservationIgnored private var queuePersistenceDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var updatingTime = false
    var errorMessage: String?
    private(set) var queuePersistenceError: String?
    private(set) var unavailableIDs: Set<String> = []
    @ObservationIgnored private var hasResolvedOnlineIdentity = false {
        didSet { cachedQueueContent = nil }
    }
    private var resolvedOnlineOwnerID: String?
    @ObservationIgnored private var queueRestorationFailed = false
    @ObservationIgnored private var pendingRestoredSongs: [String: PlaybackSongSnapshot] = [:] {
        didSet { cachedQueueContent = nil }
    }
    @ObservationIgnored private var cachedQueueContent: (revision: UInt64, id: UUID, entries: [UUID], ids: [String], songs: [PlaybackSongSnapshot])?

    struct SavedQueue: Codable, Sendable {
        var snapshotID: UUID? = nil
        var ids: [String]
        var index: Int
        var elapsed: Double
        var repeatMode: RepeatMode
        var shuffled: Bool
        var source: String?
        var sourceOwnerID: String? = nil
        var sourceIsLocal: Bool? = nil
        var entryIDs: [UUID]? = nil
        var originalOrder: [UUID]? = nil
        var userQueuedIDs: Set<UUID>? = nil
        var suspendedCount: Int? = nil
        var hasRecommendationBatch: Bool? = nil
        var recommendedEntries: Set<UUID>? = nil
        var crossfadeEnabled: Bool? = nil
        var songs: [PlaybackSongSnapshot]? = nil
        var continuation: PlaybackQueueContinuation? = nil
    }

    @ObservationIgnored var resolveFavoriteState: (@MainActor (LibrarySongItem) -> Bool?)?
    @ObservationIgnored var toggleFavoriteAction: (@MainActor (LibrarySongItem) -> Void)?
    @ObservationIgnored var onWidgetStateChange: (@MainActor () -> Void)?

    func configurePlayback(resolveURL: @escaping (String) -> URL?, persistenceURL: URL) {
        self.resolveURL = resolveURL
        self.persistenceURL = persistenceURL
        guard mediaSession == nil else { return }
        mediaSession = PlaybackMediaSession(play: { [weak self] in if let self, !self.isPlaying { self.togglePlayback() } },
            pause: { [weak self] in if let self, self.isPlaying { self.togglePlayback() } },
            togglePlayPause: { [weak self] in self?.togglePlayback() },
            next: { [weak self] in self?.skipForward() }, previous: { [weak self] in self?.skipBackward() },
            seek: { [weak self] in self?.seek(to: $0, source: .remote) },
            toggleFavorite: { [weak self] in self?.toggleCurrentFavoriteFromRemote() })
        updateRemoteCommandAvailability()
    }

    func configurePlayback(resolveResource: @escaping @MainActor (String) async throws -> PlaybackResource, persistenceURL: URL) {
        configurePlayback(resolveURL: { _ in nil }, persistenceURL: persistenceURL)
        self.resolveResource = resolveResource
    }

    func waitForResourceResolution() async { await resourceTask?.value }

    func configureOfflineSongs(historySong: (@MainActor (String, URL) -> LibrarySongItem?)? = nil,
                               _ resolver: @escaping @MainActor (String) -> LibrarySongItem?) {
        offlineSong = resolver
        downloadedHistorySong = historySong
        reconcileOfflineAvailability()
    }

    func reconcileOfflineAvailability() {
        let previous = queue, previousUnavailable = unavailableIDs
        let currentSongs = previous.filter { song in
            song.isOnline || (!offlineSongIDs.contains(song.id) && !previousUnavailable.contains(song.id))
        }
        reconcileAvailability(songs: currentSongs)
        if previous != queue || previousUnavailable != unavailableIDs { saveQueue() }
    }

    var hasOfflineCurrentSong: Bool { hasCurrent && offlineSongIDs.contains(current.id) }

    func remapSongReferences(_ replacements: [String: LibrarySongItem]) {
        let replacements = replacements.filter { $0.key != $0.value.id }
        guard !replacements.isEmpty else { return }
        func remapped(_ entry: QueueOccurrence) -> QueueOccurrence {
            guard let replacement = replacements[entry.song.id] else { return entry }
            return QueueOccurrence(replacement, id: entry.id)
        }
        let updated = occurrences.map(remapped)
        let parked = suspended.map(remapped)
        if parked != suspended { suspended = parked; saveQueue() }
        if var pending = pendingPlay {
            let songs = pending.songs.map { replacements[$0.id] ?? $0 }
            if songs != pending.songs {
                pending.songs = songs
                pendingPlay = pending
            }
        }
        for (id, replacement) in replacements where pendingRestoredSongs[id] != nil {
            pendingRestoredSongs.removeValue(forKey: id)
            pendingRestoredSongs[replacement.id] = PlaybackSongSnapshot(replacement)
        }
        guard updated != occurrences else { return }
        for song in queue {
            guard let replacement = replacements[song.id] else { continue }
            unavailableIDs.remove(song.id)
            if replacement.unavailabilityReason == nil { unavailableIDs.remove(replacement.id) }
            else { unavailableIDs.insert(replacement.id) }
            offlineSongIDs.remove(song.id)
            if offlineSong?(replacement.id) != nil { offlineSongIDs.insert(replacement.id) }
        }
        occurrences = updated
        prepareNext()
        updateNowPlaying()
        saveQueue()
    }

    func reloadCurrentResource(onFailure: @escaping (String) -> Void = { _ in }) {
        guard hasCurrent else { return }
        if resolvingResource, loadedEntry != currentEntryID, current.isOnline {
            resolveCurrent(at: elapsed)
            return
        }
        guard loadedEntry == currentEntryID else { return }
        if current.isOnline {
            if isAutoMixEnabled { clearNextPreparation() }
            resolveCurrent(at: elapsed, replacing: true, onReplacementFailure: onFailure)
        } else if requestedNext?.needsNetwork == true {
            clearNextPreparation()
            prepareNext()
        }
    }

    func restoreOnlineIdentity(ownerID: String?) {
        guard !hasResolvedOnlineIdentity || resolvedOnlineOwnerID != ownerID else { return }
        PerformanceDiagnostics.restoration("player.identity.resolved signedIn=\(ownerID != nil) pendingMetadata=\(pendingRestoredSongs.count)")
        hasResolvedOnlineIdentity = true
        resolvedOnlineOwnerID = ownerID
        invalidateOnlinePlayback(ownerID: ownerID, persist: false)
        var updated = occurrences
        for index in updated.indices {
            let item = updated[index].song
            if let offline = offlineSong?(item.id) {
                updated[index].song = mergingFavorite(into: offline, from: pendingRestoredSongs[item.id]?.song ?? item)
                unavailableIDs.remove(item.id)
                continue
            }
            guard let owner = item.onlineOwnerID, owner == ownerID,
                  let snapshot = pendingRestoredSongs[item.id] else { continue }
            updated[index].song = snapshot.song
            if updated[index].song.unavailabilityReason == nil { unavailableIDs.remove(item.id) }
        }
        for index in suspended.indices {
            let song = suspended[index].song
            if let offline = offlineSong?(song.id) {
                suspended[index].song = mergingFavorite(into: offline, from: pendingRestoredSongs[song.id]?.song ?? song)
            }
            else if song.onlineOwnerID == ownerID, let snapshot = pendingRestoredSongs[song.id] {
                suspended[index].song = snapshot.song
            }
        }
        pendingRestoredSongs = [:]
        if updated != occurrences { occurrences = updated }
        updateNowPlaying()
        saveQueue()
    }

    func invalidateOnlinePlayback(ownerID: String?, persist: Bool = true) {
        if hasResolvedOnlineIdentity {
            resolvedOnlineOwnerID = ownerID
            pendingRestoredSongs = pendingRestoredSongs.filter { $0.value.onlineOwnerID == ownerID }
        }
        let interruptedPlayback = isPlaying || resolvingResource
        if hasResolvedOnlineIdentity || !sourceTitleAwaitingIdentity {
            discardSourceTitle(unlessOwnedBy: ownerID)
            sourceTitleAwaitingIdentity = false
        }
        if let activeOwner = activeReportingSession?.song.onlineOwnerID, activeOwner != ownerID {
            finishReportingSession(completed: false)
        }
        if let owner = pendingCollection?.ownerID, owner != ownerID { pendingCollection = nil }
        if let owner = activeCollection?.ownerID, owner != ownerID { activeCollection = nil }
        if pendingPlay?.belongs(to: ownerID, canPlayOffline: canPlayOffline) == false { pendingPlay = nil }
        if let owner = pendingRecommendation?.ownerID, owner != ownerID { stopAutomaticContinuation() }
        if let owner = continuation?.ownerID, owner != ownerID { stopAutomaticContinuation(); continuation = nil }
        let retryOffline = hasCurrent && resolvingResource && offlineSong?(current.id) != nil
            && (ownerID == nil || current.onlineOwnerID != ownerID)
        if hasCurrent, current.isOnline, offlineSong?(current.id) == nil,
           ownerID == nil || current.onlineOwnerID != ownerID {
            resourceRevision = UUID()
            resourceTask?.cancel(); resourceTask = nil; resolvingResource = false
        }
        clearNextPreparation()
        for index in occurrences.indices where occurrences[index].song.id.hasPrefix("netease:") {
            let id = occurrences[index].song.id
            if let offline = offlineSong?(id) {
                occurrences[index].song = mergingFavorite(into: offline, from: occurrences[index].song)
                unavailableIDs.remove(id)
                offlineSongIDs.insert(id)
                continue
            }
            guard ownerID == nil || !id.hasPrefix("netease:\(ownerID!):") else { continue }
            occurrences[index].song = Self.unavailableOnlineSong(id)
            unavailableIDs.insert(id)
        }
        if hasCurrent, unavailableIDs.contains(current.id), current.id.hasPrefix("netease:") {
            cancelPlaybackRetry()
            audio?.stop(); loadedEntry = nil; isPlaying = false; actualQuality = nil
            if interruptedPlayback { errorMessage = "请登录原账号后重试" }
        }
        updateNowPlaying()
        if retryOffline { resolveCurrent(at: elapsed) }
        else { prepareNext() }
        if persist { saveQueue() }
    }

    private func discardSourceTitle(unlessOwnedBy ownerID: String?) {
        if !Self.sourceOwner(sourceOwnerID, matches: ownerID) {
            savedSourceTitle = nil
            self.sourceOwnerID = nil
        }
    }

    private static func blocksPlayback(_ song: LibrarySongItem) -> Bool {
        guard let reason = song.unavailabilityReason else { return false }
        return reason != "暂无完整音源"
    }

    private static func unavailableOnlineSong(_ id: String) -> LibrarySongItem {
        LibrarySongItem(id: id, title: "在线歌曲不可用", artist: "登录原账号后可用", album: "", albumArtist: "", trackNumber: 0,
                        artwork: .missing, unavailabilityReason: "请登录原账号后重试")
    }

    private func cancelPlaybackRetry(resetCount: Bool = true) {
        playbackRetryTask?.cancel()
        playbackRetryTask = nil
        retryingPlayback = false
        if resetCount { playbackRetryCount = 0 }
    }

    static func actionablePlaybackErrorMessage(for error: Error) -> String? {
        if let classified = error as? PlaybackErrorClassifying {
            return classified.actionablePlaybackMessage
        }
        if let cocoa = error as? CocoaError,
           cocoa.code == .fileReadNoSuchFile || cocoa.code == .fileNoSuchFile {
            return "文件已移除或不可用"
        }
        if let urlError = error as? URLError, urlError.code == .userAuthenticationRequired {
            return "请登录网易云音乐。"
        }
        return nil
    }

    static func actionableEngineErrorMessage(for message: String) -> String? {
        message == "音乐文件不可用" ? "文件已移除或不可用" : nil
    }

    private func resolveCurrent(at position: Double, replacing: Bool = false, requiringDownloadedFile: Bool = false,
                                resetRetries: Bool = true,
                                onReplacementFailure: ((String) -> Void)? = nil) {
        guard hasCurrent, let resolveResource else { return }
        AppLogger.playback.notice("player.resource.request online=\(self.current.onlineOwnerID != nil) replacing=\(replacing) resume=\(position > 0) target=\(position)")
        cancelPlaybackRetry(resetCount: resetRetries)
        clearNextPreparation()
        if offlineSong?(current.id) == nil, let owner = current.onlineOwnerID,
           (hasResolvedOnlineIdentity ? owner != resolvedOnlineOwnerID : unavailableIDs.contains(current.id)) {
            resourceRevision = UUID()
            resourceTask?.cancel(); resourceTask = nil; resolvingResource = false
            configuringAudio = true
            audio?.stop(); loadedEntry = nil; preparedEntry = nil
            configuringAudio = false
            isPlaying = false; actualQuality = nil
            errorMessage = "请登录原账号后重试"
            updateNowPlaying(); saveQueue()
            return
        }
        resourceTask?.cancel()
        let revision = UUID(), entry = occurrences[currentIndex].id, songID = current.id
        resourceRevision = revision
        let intent = isPlaying
        if !replacing {
            configuringAudio = true
            audio?.stop(); loadedEntry = nil; preparedEntry = nil
            configuringAudio = false
            updatingTime = true; elapsed = max(0, position); updatingTime = false
            isPlaying = intent
            actualQuality = nil
            updateNowPlaying()
        }
        resolvingResource = true; errorMessage = nil
        resourceTask = Task { [weak self] in
            var replacementSwapped = false
            while true {
                do {
                    var resource = try await resolveResource(songID)
                    resource.songID = songID
                    try Task.checkCancellation()
                    guard let self, self.resourceRevision == revision, self.hasCurrent,
                          self.occurrences[self.currentIndex].id == entry else { return }
                    if !resource.isValid || (requiringDownloadedFile && !resource.url.isFileURL) {
                        throw URLError(.resourceUnavailable)
                    }
                    let autoplay = self.isPlaying
                    let resume = self.elapsed
                    if replacing {
                        let replacementQuality = resource.quality
                        let replacementURL = resource.url
                        try await self.ensureAudioEngine().replaceResource(resource, onSwapped: {
                            replacementSwapped = true
                            if self.resourceRevision == revision, self.currentEntryID == entry {
                                self.actualQuality = replacementQuality
                                self.loadedResourceURL = replacementURL
                            }
                        }, shouldResume: { self.isPlaying })
                        guard self.resourceRevision == revision, !Task.isCancelled else { return }
                    } else {
                        self.configuringAudio = true
                        self.loadedEntry = entry
                        self.loadedResourceURL = resource.url
                        self.ensureAudioEngine().load(resource: resource, position: resume, autoplay: autoplay)
                        self.configuringAudio = false
                    }
                    AppLogger.playback.notice("player.resource.ready replacing=\(replacing) resume=\(resume > 0)")
                    self.resolvingResource = false
                    self.actualQuality = resource.quality
                    self.resourceTask = nil
                    self.syncTransport(); self.saveQueue()
                    return
                } catch is CancellationError {
                    guard let self, self.resourceRevision == revision else { return }
                    self.resolvingResource = false; self.resourceTask = nil
                    self.syncTransport()
                    return
                } catch {
                    guard let self, self.resourceRevision == revision, !Task.isCancelled else { return }
                    let playbackError = self.audio?.error
                    let actionableMessage: String? = if let playbackError {
                        Self.actionableEngineErrorMessage(for: playbackError)
                    } else {
                        Self.actionablePlaybackErrorMessage(for: error)
                    }
                    if actionableMessage == nil, !replacementSwapped,
                       self.playbackRetryCount < self.playbackRetryDelays.count {
                        let delay = self.playbackRetryDelays[self.playbackRetryCount]
                        self.playbackRetryCount += 1
                        AppLogger.playback.notice("player.resource.retry attempt=\(self.playbackRetryCount)")
                        do {
                            try await Task.sleep(for: delay)
                        } catch {
                            guard self.resourceRevision == revision else { return }
                            self.resolvingResource = false; self.resourceTask = nil
                            self.syncTransport()
                            return
                        }
                        guard self.resourceRevision == revision, !Task.isCancelled, self.hasCurrent,
                              self.occurrences[self.currentIndex].id == entry else { return }
                        continue
                    }
                    AppLogger.playback.notice("player.resource.failed")
                    self.resolvingResource = false; self.resourceTask = nil
                    if !replacing { self.isPlaying = false; self.loadedEntry = nil }
                    if replacementSwapped {
                        let failedPosition = self.elapsed
                        self.configuringAudio = true
                        self.audio?.stop()
                        self.loadedEntry = nil
                        self.actualQuality = nil
                        self.storedElapsed = failedPosition
                        self.isPlaying = false
                        self.configuringAudio = false
                    }
                    if let onReplacementFailure, !replacementSwapped, playbackError == nil {
                        onReplacementFailure(actionableMessage ?? "请稍后重试。")
                    } else {
                        self.errorMessage = actionableMessage ?? Self.unifiedPlaybackErrorMessage
                    }
                    self.updateNowPlaying(); self.saveQueue()
                    return
                }
            }
        }
    }

    private func ensureAudioEngine() -> LocalPlaybackEngine {
        if let audio { return audio }
        let engine = makeAudioEngine()
        engine.autoMixThreshold = autoMixThreshold
        engine.autoMixEnabled = isAutoMixEnabled
        engine.crossfadeEnabled = isCrossfadeEnabled
        audio = engine
        engine.onStateChange = { [weak self] in self?.syncTransport() }
        engine.onTimeChange = { [weak self] in self?.syncTransport(publishNowPlaying: false) }
        engine.onAdvanced = { [weak self] handoff in
            guard let self, let entry = self.preparedEntry, let index = self.occurrences.firstIndex(where: { $0.id == entry }) else { return }
            if self.resolvingResource {
                self.resourceRevision = UUID()
                self.resourceTask?.cancel()
                self.resourceTask = nil
                self.resolvingResource = false
            }
            self.finishReportingSession(completed: true)
            let outgoing = self.current
            let resource = self.preparedResourceMetadata
            self.preparedEntry = nil
            self.requestedNext = nil
            self.currentIndex = index
            self.userQueuedIDs.remove(entry)
            self.playbackGeneration &+= 1
            self.lastAutoMixHandoff = handoff.map { (outgoing, $0, self.playbackGeneration) }
            self.history.carryRecording(for: entry, to: self.playbackGeneration)
            self.loadedEntry = entry
            self.loadedResourceURL = resource?.url
            self.actualQuality = resource?.quality
            self.cancelPlaybackRetry()
            self.errorMessage = nil
            self.syncTransport()
            if self.resolveResource == nil { self.prepareNext() }
            self.saveQueue()
            if let continuation = self.continuation { self.replenish(continuation, false, false) }
        }
        engine.onFinished = { [weak self] in
            guard let self else { return }
            self.finishReportingSession(completed: true)
            if self.repeatMode == .one {
                self.playbackGeneration &+= 1
                self.isPlaying = true
                self.startCurrent()
            }
            else if self.occurrences.indices.contains(self.currentIndex + 1) {
                self.isPlaying = true
                self.select(self.currentIndex + 1)
                if let continuation = self.continuation { self.replenish(continuation, false, false) }
            } else if let continuation = self.tailContinuation {
                self.isPlaying = true
                self.replenish(continuation, true, true)
            } else if let index = self.nextPlaybackIndex { self.isPlaying = true; self.select(index) }
            else { self.syncTransport() }
        }
        return engine
    }

    var nextPlaybackIndex: Int? {
        guard hasCurrent else { return nil }
        if repeatMode == .one { return currentIndex }
        if occurrences.indices.contains(currentIndex + 1) { return currentIndex + 1 }
        if queueContinues { return nil }
        return repeatMode == .all ? 0 : nil
    }
    private func clearNextPreparation() {
        nextResourceTask?.cancel()
        nextResourceTask = nil
        requestedNext = nil
        if preparedEntry != nil {
            preparedEntry = nil
            audio?.prepareNext(url: nil)
        }
    }

    func prepareNext() {
        guard !applyingState, !configuringAudio, let audio else { return }
        let next = nextPlaybackIndex
        guard let resolveResource else {
            preparedEntry = next.map { occurrences[$0].id }
            let nextURL = next.flatMap { resolveURL?(occurrences[$0].song.id) }
            preparedResourceMetadata = nextURL.map { ($0, nil) }
            audio.prepareNext(url: nextURL, songID: next.map { occurrences[$0].song.id })
            return
        }
        guard !resolvingResource, hasCurrent, loadedEntry == currentEntryID, let next,
              !unavailableIDs.contains(occurrences[next].song.id), !Self.blocksPlayback(occurrences[next].song) else {
            clearNextPreparation()
            return
        }
        let song = occurrences[next].song
        let needsNetwork = song.isOnline && offlineSong?(song.id) == nil
        if needsNetwork {
            guard hasResolvedOnlineIdentity, let owner = song.onlineOwnerID, owner == resolvedOnlineOwnerID,
                  !LibraryNetworkAccess.isOffline,
                  audio.error == nil, !(audio.isPlaying && audio.isLoading && !audio.isCrossfading) else {
                clearNextPreparation()
                return
            }
        }
        let target = PreloadTarget(entry: occurrences[next].id, songID: song.id, needsNetwork: needsNetwork)
        guard requestedNext != target else { return }
        clearNextPreparation()
        guard !needsNetwork || (audio.isPlaybackConfirmed && audio.canPreloadNetwork) else { return }
        requestedNext = target
        nextResourceTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let resource = try? await resolveResource(target.songID)
            guard !Task.isCancelled, let self, self.requestedNext == target else { return }
            self.nextResourceTask = nil
            guard var resource, resource.isValid else { return }
            resource.songID = target.songID
            self.preparedEntry = target.entry
            self.preparedResourceMetadata = (resource.url, resource.quality)
            audio.prepareNext(resource: resource)
        }
    }

    private func syncTransport(publishNowPlaying: Bool = true) {
        guard !configuringAudio, let audio else { return }
        if resolvingResource, !hasCurrent || loadedEntry != occurrences[currentIndex].id { return }
        if let error = audio.error {
            handleEnginePlaybackError(error, audio: audio)
            return
        }
        let stopped = isPlaying && !audio.isPlaying && !audio.isActivating
        if abs(elapsed - audio.elapsed) > 0.0001 {
            updatingTime = true
            elapsed = audio.elapsed
            updatingTime = false
        }
        if !audio.isActivating, isPlaying != audio.isPlaying { isPlaying = audio.isPlaying }
        if audio.isPlaybackConfirmed, !audio.isLoading, !resolvingResource, hasCurrent,
           let loadedEntry, loadedEntry == currentEntryID {
            playbackRetryCount = 0
            history.record(historySong(), generation: playbackGeneration,
                           entry: loadedEntry, owner: resolvedOnlineOwnerID)
            beginOrUpdateReportingSession(entry: loadedEntry, currentElapsed: audio.elapsed)
            if recommendedEntries.contains(loadedEntry) {
                recommendedEntries.remove(loadedEntry)
                consumeMatchingOriginal(for: current.id)
                saveQueue()
            }
        } else if let session = activeReportingSession,
                  session.generation == playbackGeneration,
                  session.entryID == currentEntryID {
            activeReportingSession?.maxElapsed = max(session.maxElapsed, audio.elapsed)
        }
        if audio.isPlaybackConfirmed, let collection = pendingCollection {
            pendingCollection = nil
            if collection.ownerID == nil || collection.ownerID == resolvedOnlineOwnerID {
                onCollectionPlaybackStarted?(collection)
            }
        }
        if resolveResource != nil { prepareNext() }
        if Date().timeIntervalSince(lastSavedPlaybackTime) >= 5 || stopped { saveQueue() }
        let rate = timelineAnchor.rate
        let rateChanged = lastPublishedPlaybackRate.map { last in
            (rate == 0) != (last == 0) || abs(rate - last) > 0.08
        } ?? true
        if publishNowPlaying || rateChanged { updateNowPlaying() }
    }

    private func handleEnginePlaybackError(_ error: String, audio: LocalPlaybackEngine) {
        let resumePosition = max(0, audio.elapsed)
        if abs(elapsed - resumePosition) > 0.0001 {
            updatingTime = true
            elapsed = resumePosition
            updatingTime = false
        }
        let shouldResume = isPlaying
        let actionable = Self.actionableEngineErrorMessage(for: error)
        if actionable == nil, hasCurrent, playbackRetryCount < playbackRetryDelays.count {
            let delay = playbackRetryDelays[playbackRetryCount]
            playbackRetryCount += 1
            let entry = occurrences[currentIndex].id
            let generation = playbackGeneration
            AppLogger.playback.notice("player.engine.retry attempt=\(self.playbackRetryCount)")
            configuringAudio = true
            audio.stop()
            loadedEntry = nil
            configuringAudio = false
            isPlaying = shouldResume
            errorMessage = nil
            retryingPlayback = true
            playbackRetryTask?.cancel()
            playbackRetryTask = Task { [weak self] in
                do { try await Task.sleep(for: delay) } catch { return }
                guard !Task.isCancelled, let self,
                      self.hasCurrent,
                      self.occurrences[self.currentIndex].id == entry,
                      self.playbackGeneration == generation else { return }
                self.playbackRetryTask = nil
                self.retryingPlayback = false
                self.startCurrent(at: resumePosition, resetRetries: false)
            }
            updateNowPlaying()
            return
        }
        cancelPlaybackRetry(resetCount: false)
        isPlaying = false
        errorMessage = actionable ?? Self.unifiedPlaybackErrorMessage
        saveQueue()
        updateNowPlaying()
    }

    private func historySong() -> LibrarySongItem {
        let song = current
        guard let loadedResourceURL, loadedResourceURL.isFileURL, song.onlineOwnerID != nil else { return song }
        return downloadedHistorySong?(song.id, loadedResourceURL) ?? song
    }

    private func seek(to position: Double, source: LocalPlaybackEngine.SeekSource) {
        guard position.isFinite else { return }
        lastAutoMixHandoff = nil
        let target = max(0, position)
        storedElapsed = target
        audio?.seek(to: target, source: source)
        saveQueue(); updateNowPlaying()
    }
    func startCurrent(at position: Double = 0) {
        startCurrent(at: position, resetRetries: true)
    }

    private func startCurrent(at position: Double, resetRetries: Bool) {
        cancelPlaybackRetry(resetCount: resetRetries)
        if resolveResource != nil { resolveCurrent(at: position, resetRetries: resetRetries); return }
        guard let resolveURL else { return }
        let autoplay = isPlaying
        configuringAudio = true
        defer { configuringAudio = false; syncTransport(); saveQueue() }
        guard hasCurrent, let url = resolveURL(current.id) else {
            audio?.stop(); loadedEntry = nil; isPlaying = false
            errorMessage = "文件已移除或不可用"; updateNowPlaying(); return
        }
        errorMessage = nil
        loadedEntry = occurrences[currentIndex].id
        loadedResourceURL = url
        let next = nextPlaybackIndex
        preparedEntry = next.map { occurrences[$0].id }
        let nextURL = next.flatMap { resolveURL(occurrences[$0].song.id) }
        preparedResourceMetadata = nextURL.map { ($0, nil) }
        ensureAudioEngine().load(url: url, nextURL: nextURL, songID: current.id,
                                 nextSongID: next.map { occurrences[$0].song.id }, position: position, autoplay: autoplay)
    }

    func saveQueue(immediate: Bool = false) {
        guard !applyingState, !queueRestorationFailed, let persistenceURL else { return }
        lastSavedPlaybackTime = Date()
        queuePersistenceDebounceTask?.cancel()
        queuePersistenceDebounceTask = nil
        if !immediate {
            queuePersistenceDebounceTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.queuePersistenceDebounceTask = nil
                self.commitQueueSave(to: persistenceURL)
            }
            return
        }
        commitQueueSave(to: persistenceURL)
    }

    private func commitQueueSave(to persistenceURL: URL) {
        guard !applyingState, !queueRestorationFailed else { return }
        if cachedQueueContent?.revision != queueRevision {
            var seen = Set<String>()
            let allEntries = occurrences + suspended
            let metadata = allEntries.compactMap { entry -> PlaybackSongSnapshot? in
                let song = entry.song
                guard seen.insert(song.id).inserted else { return nil }
                return !hasResolvedOnlineIdentity ? pendingRestoredSongs[song.id] ?? PlaybackSongSnapshot(song) : PlaybackSongSnapshot(song)
            }
            cachedQueueContent = (queueRevision, UUID(), allEntries.map(\.id), allEntries.map(\.song.id), metadata)
        }
        guard let content = cachedQueueContent else { return }
        let state = SavedQueue(ids: content.ids, index: currentIndex, elapsed: liveElapsed,
                               repeatMode: repeatMode, shuffled: isShuffled, source: savedSourceTitle, sourceOwnerID: sourceOwnerID,
                               sourceIsLocal: savedSourceTitle != nil && sourceOwnerID == nil ? true : nil, entryIDs: content.entries, originalOrder: originalOrder, userQueuedIDs: userQueuedIDs,
                               suspendedCount: suspended.count, hasRecommendationBatch: hasRecommendationBatch,
                               recommendedEntries: recommendedEntries, crossfadeEnabled: isCrossfadeEnabled, songs: content.songs, continuation: continuation)
        let persistence = queuePersistence
        persistenceQueue.enqueue { [weak self] in
            do {
                try await persistence.save(state, contentID: content.id, to: persistenceURL)
                if self?.persistenceURL == persistenceURL { self?.queuePersistenceError = nil }
            } catch {
                AppLogger.failure(AppLogger.playback, "queue.persist.failed", error: error)
                if self?.persistenceURL == persistenceURL {
                    self?.queuePersistenceError = "播放状态保存失败：" + error.localizedDescription
                }
            }
        }
    }

    func flushQueuePersistence() async {
        flushDebouncedQueueSave()
        await persistenceQueue.flush()
    }

    private func flushDebouncedQueueSave() {
        if queuePersistenceDebounceTask != nil, let persistenceURL {
            queuePersistenceDebounceTask?.cancel()
            queuePersistenceDebounceTask = nil
            commitQueueSave(to: persistenceURL)
        }
    }

    func saveQueueForBackground() {
        guard persistenceURL != nil else { return }
        persistenceQueue.saveInBackground(named: "Save playback queue") {
            saveQueue(immediate: true)
            flushDebouncedQueueSave()
        }
    }

    @discardableResult
    func restoreQueue(songs: [LibrarySongItem], restoredState: Result<SavedQueue?, Error>? = nil) -> Bool {
        var songsByID: [String: LibrarySongItem]?
        return restoreQueue(songForID: { id in
            if songsByID == nil {
                songsByID = Dictionary(songs.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            }
            return songsByID?[id]
        }, restoredState: restoredState)
    }

    @discardableResult
    func restoreQueue(songForID: (String) -> LibrarySongItem?,
                      restoredState: Result<SavedQueue?, Error>? = nil) -> Bool {
        guard let persistenceURL else { return true }
        resourceRevision = UUID(); resourceTask?.cancel(); clearNextPreparation(); resourceTask = nil; resolvingResource = false
        do {
            let saved: SavedQueue?
            if let restoredState { saved = try restoredState.get() }
            else { saved = try PlaybackQueuePersistence.load(from: persistenceURL) }
            queueRestorationFailed = false
            guard let state = saved else {
                PerformanceDiagnostics.restoration("queue.restore.empty")
                return true
            }
            pendingRecommendation = nil
            recommendationTask?.cancel()
            recommendationTask = nil
            advanceAfterRecommendations = nil
            endedWaitingForRecommendations = false
            let snapshots = Dictionary((state.songs ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            pendingRestoredSongs = [:]
            offlineSongIDs = []
            let restoredSongs = state.ids.map { id -> LibrarySongItem in
                if let offline = offlineSong?(id) {
                    offlineSongIDs.insert(id)
                    if !hasResolvedOnlineIdentity, snapshots[id]?.onlineOwnerID != nil {
                        pendingRestoredSongs[id] = snapshots[id]
                    }
                    return mergingFavorite(into: offline, from: snapshots[id]?.song)
                }
                let metadata = songForID(id).map { mergingFavorite(into: $0, from: snapshots[id]?.song) } ?? snapshots[id]?.song
                guard let owner = metadata?.onlineOwnerID ?? snapshots[id]?.onlineOwnerID else {
                    return metadata ?? .unavailable(id)
                }
                if !hasResolvedOnlineIdentity {
                    if let metadata { pendingRestoredSongs[id] = PlaybackSongSnapshot(metadata) }
                    return Self.unavailableOnlineSong(id)
                }
                guard owner == resolvedOnlineOwnerID else { return Self.unavailableOnlineSong(id) }
                return metadata ?? .unavailable(id)
            }
            applyingState = true
            defer { applyingState = false }
            configuringAudio = true
            audio?.stop()
            configuringAudio = false
            let restored: [QueueOccurrence]
            if let ids = state.entryIDs, ids.count == restoredSongs.count, Set(ids).count == ids.count {
                restored = zip(restoredSongs, ids).map { QueueOccurrence($0.0, id: $0.1) }
            } else {
                restored = restoredSongs.map { QueueOccurrence($0) }
            }
            let count = min(max(0, state.suspendedCount ?? 0), max(0, restored.count - 1))
            occurrences = Array(restored.dropLast(count))
            suspended = Array(restored.suffix(count))
            hasRecommendationBatch = state.hasRecommendationBatch ?? false
            originalOrder = state.originalOrder ?? entryIDs
            userQueuedIDs = state.userQueuedIDs ?? []
            currentIndex = min(max(0, state.index), max(0, occurrences.count - 1))
            isCrossfadeEnabled = state.crossfadeEnabled ?? false
            audio?.crossfadeEnabled = isCrossfadeEnabled
            repeatMode = state.repeatMode
            isShuffled = state.shuffled
            savedSourceTitle = state.source
            recommendedEntries = state.recommendedEntries ?? []
            sourceOwnerID = state.sourceOwnerID
            if state.source != nil, sourceOwnerID == nil, state.sourceIsLocal != true {
                sourceOwnerID = state.continuation.flatMap { $0.kind == nil ? $0.ownerID : nil } ?? restored.lazy
                    .filter { !self.userQueuedIDs.contains($0.id) && !self.recommendedEntries.contains($0.id) }
                    .compactMap { OnlineSongIdentity.snapshotOwnerID($0.song.id) }.first
            }
            sourceTitleAwaitingIdentity = !hasResolvedOnlineIdentity && sourceOwnerID != nil
            if hasResolvedOnlineIdentity { discardSourceTitle(unlessOwnedBy: resolvedOnlineOwnerID) }
            continuation = state.continuation
            if hasResolvedOnlineIdentity, continuation?.ownerID != resolvedOnlineOwnerID { stopAutomaticContinuation(); continuation = nil }
            isPlaying = false
            elapsed = state.elapsed.isFinite ? max(0, state.elapsed) : 0
            unavailableIDs = Set(restoredSongs.lazy.filter { $0.unavailabilityReason != nil }.map(\.id))
            errorMessage = nil
            updateNowPlaying()
            loadedEntry = nil
            preparedEntry = nil
            PerformanceDiagnostics.restoration("queue.restore.success count=\(occurrences.count) snapshots=\(snapshots.count) current=\(hasCurrent) resume=\(elapsed > 0)")
            return true
        } catch {
            queueRestorationFailed = true
            PerformanceDiagnostics.restoration("queue.restore.failed")
            return false
        }
    }

    @ObservationIgnored private var artworkQueueIndex: (revision: UInt64, indices: [String: [Int]])?

    func updateArtwork(_ replacements: [String: LibrarySongItem]) {
        guard !replacements.isEmpty else { return }
        if artworkQueueIndex?.revision != queueRevision {
            artworkQueueIndex = (queueRevision, Dictionary(grouping: occurrences.indices, by: { occurrences[$0].song.id }))
        }
        var changed = false
        var currentChanged = false
        var historyArtwork: [String: (song: LibrarySongItem, isOffline: Bool)] = [:]
        for (id, incoming) in replacements {
            let queueIndices = artworkQueueIndex?.indices[id]
            let inHistory = history.containsSongID(id)
            guard queueIndices != nil || inHistory else { continue }
            let offline = offlineSong?(id)
            var replacement = incoming
            if let offline {
                let file: URL?
                if let url = offline.artworkURL { file = url }
                else if case .file(let url) = offline.artwork { file = url }
                else { file = nil }
                if let file, file.isFileURL, FileManager.default.fileExists(atPath: file.path) {
                    replacement = offline
                }
            }
            if let indices = queueIndices, let first = indices.first {
                if offline != nil || occurrences[first].song.onlineOwnerID == nil
                    || (hasResolvedOnlineIdentity && occurrences[first].song.onlineOwnerID == resolvedOnlineOwnerID) {
                    if hasCurrent, current.id == id {
                        currentChanged = current.publishArtwork(from: replacement) || currentChanged
                    }
                    for index in indices where index != currentIndex {
                        changed = occurrences[index].song.publishArtwork(from: replacement) || changed
                    }
                }
            }
            if inHistory {
                historyArtwork[id] = (replacement, offline != nil)
            }
        }
        if !historyArtwork.isEmpty {
            changed = history.updateArtwork(hasResolvedIdentity: hasResolvedOnlineIdentity, owner: resolvedOnlineOwnerID,
                                            lookup: { historyArtwork[$0] }) || changed
        }
        if changed || currentChanged {
            cachedQueueContent = nil
            onWidgetStateChange?()
        }
        if currentChanged { updateNowPlaying() }
    }

    private func mergingFavorite(into item: LibrarySongItem, from previous: LibrarySongItem?) -> LibrarySongItem {
        guard let previous, previous.id == item.id, previous.unavailabilityReason == nil,
              item.unavailabilityReason == nil,
              previous.isFavorite != item.isFavorite || previous.favoriteAddedAt != item.favoriteAddedAt,
              shouldRetainSavedFavorite?(item) == true else { return item }
        var updated = item
        updated.isFavorite = previous.isFavorite
        updated.favoriteAddedAt = previous.favoriteAddedAt
        return updated
    }

    func reconcileAvailability(songs: some Sequence<LibrarySongItem>) {
        reconcileAvailability(candidates: { _ in songs })
    }

    func reconcileAvailability(songForID: (String) -> LibrarySongItem?) {
        reconcileAvailability(candidates: { ids in ids.compactMap(songForID) })
    }

    private func reconcileAvailability<Candidates: Sequence>(
        candidates: (Set<String>) -> Candidates
    ) where Candidates.Element == LibrarySongItem {
        guard !occurrences.isEmpty else {
            if !offlineSongIDs.isEmpty { offlineSongIDs = [] }
            if !unavailableIDs.isEmpty { unavailableIDs = [] }
            return
        }
        let queueIDs = Set(occurrences.map(\.song.id))
        var offline: [String: LibrarySongItem] = [:]
        offline.reserveCapacity(queueIDs.count)
        for id in queueIDs {
            if let resolved = offlineSong?(id) { offline[id] = resolved }
        }
        let nextOfflineIDs = Set(offline.keys)
        let currentBecameAvailableOffline = hasCurrent && !offlineSongIDs.contains(current.id)
            && nextOfflineIDs.contains(current.id)
        if offlineSongIDs != nextOfflineIDs {
            offlineSongIDs = nextOfflineIDs
        }

        var refreshed: [String: LibrarySongItem] = [:]
        refreshed.reserveCapacity(queueIDs.count)
        for song in candidates(queueIDs) where queueIDs.contains(song.id) {
            if let owner = song.onlineOwnerID, !(hasResolvedOnlineIdentity && owner == resolvedOnlineOwnerID) {
                continue
            }
            if refreshed[song.id] == nil { refreshed[song.id] = song }
        }

        let previousCurrent = hasCurrent ? occurrences[currentIndex].song : nil
        let previousCurrentUnavailable = previousCurrent.map { unavailableIDs.contains($0.id) } ?? false
        var updated: [QueueOccurrence]?
        var ids = Set(refreshed.keys)
        ids.formUnion(offline.keys)
        var unavailable: Set<String> = []
        for index in occurrences.indices {
            let song = occurrences[index].song
            let next: LibrarySongItem
            if let downloaded = offline[song.id] {
                next = mergingFavorite(into: downloaded, from: song)
            } else if let owner = song.onlineOwnerID, !hasResolvedOnlineIdentity || owner != resolvedOnlineOwnerID {
                next = Self.unavailableOnlineSong(song.id)
            } else {
                next = refreshed[song.id].map { mergingFavorite(into: $0.retainingArtwork(from: song), from: song) } ?? song
            }
            if next != song {
                if updated == nil { updated = occurrences }
                updated?[index].song = next
            }
            if next.onlineOwnerID != nil && hasResolvedOnlineIdentity && next.onlineOwnerID == resolvedOnlineOwnerID && !Self.blocksPlayback(next) {
                ids.insert(next.id)
            } else if !ids.contains(next.id) || Self.blocksPlayback(next) {
                unavailable.insert(next.id)
            }
        }
        let queueChanged = updated != nil
        if let updated { occurrences = updated }
        if hasCurrent, unavailableIDs.contains(current.id), !unavailable.contains(current.id) { errorMessage = nil }
        if unavailable != unavailableIDs { unavailableIDs = unavailable }
        var playbackInterrupted = false
        if hasCurrent && unavailableIDs.contains(current.id) {
            let interruptedPlayback = isPlaying || resolvingResource || retryingPlayback
            playbackInterrupted = interruptedPlayback
            cancelPlaybackRetry()
            resourceRevision = UUID(); resourceTask?.cancel(); clearNextPreparation()
            resourceTask = nil; resolvingResource = false
            audio?.stop(); loadedEntry = nil; isPlaying = false; actualQuality = nil
            if interruptedPlayback {
                errorMessage = current.unavailabilityReason ?? (current.isOnline ? "在线歌曲当前不可用，请重试" : "当前文件已移除")
            }
        }
        if currentBecameAvailableOffline, loadedEntry == currentEntryID, audio?.isStreamingNetwork == true {
            resolveCurrent(at: elapsed, replacing: true, requiringDownloadedFile: true)
        }
        let nextCurrent = hasCurrent ? occurrences[currentIndex].song : nil
        let nextCurrentUnavailable = nextCurrent.map { unavailableIDs.contains($0.id) } ?? false
        let currentChanged = playbackInterrupted
            || (queueChanged && (
                previousCurrent?.id != nextCurrent?.id
                || previousCurrent?.title != nextCurrent?.title
                || previousCurrent?.artist != nextCurrent?.artist
                || previousCurrent?.album != nextCurrent?.album
                || previousCurrent?.artworkURL != nextCurrent?.artworkURL
                || previousCurrent?.artworkData != nextCurrent?.artworkData
                || previousCurrent?.duration != nextCurrent?.duration
            ))
            || previousCurrentUnavailable != nextCurrentUnavailable
        if currentChanged { updateNowPlaying() } else { refreshRemoteFavoriteState() }
        if resolveResource != nil { prepareNext() }
    }

    private func beginOrUpdateReportingSession(entry: UUID, currentElapsed: Double) {
        let observed = max(0, currentElapsed)
        if let existing = activeReportingSession,
           existing.generation == playbackGeneration,
           existing.entryID == entry {
            activeReportingSession?.maxElapsed = max(existing.maxElapsed, observed)
            return
        }
        finishReportingSession(completed: false)
        let reportedSong = historySong()
        activeReportingSession = ActiveReportingSession(
            generation: playbackGeneration,
            entryID: entry,
            song: reportedSong,
            collection: activeCollection,
            maxElapsed: observed
        )
        onPlaybackConfirmed?(reportedSong, activeCollection)
    }

    private func finishReportingSession(completed: Bool) {
        guard let session = activeReportingSession else { return }
        activeReportingSession = nil
        let matchesCurrent = session.generation == playbackGeneration && session.entryID == currentEntryID
        let observedElapsed = matchesCurrent ? max(session.maxElapsed, liveElapsed, elapsed) : session.maxElapsed
        let trackDuration = max(session.song.duration, matchesCurrent ? Int(duration.rounded()) : 0)
        let playedSeconds: Int
        if completed {
            playedSeconds = max(1, trackDuration > 0 ? trackDuration : Int(observedElapsed.rounded()))
        } else {
            let raw = Int(observedElapsed.rounded(.towardZero))
            playedSeconds = trackDuration > 0 ? min(raw, trackDuration) : raw
        }
        guard completed || playedSeconds >= 3 else { return }
        onPlaybackFinished?(PlaybackReportingEvent(
            song: session.song,
            collection: session.collection,
            playedSeconds: playedSeconds,
            completed: completed
        ))
    }

    func shutdownPlayback() {
        finishReportingSession(completed: false)
        cancelPlaybackRetry()
        pendingRecommendation = nil
        recommendationTask?.cancel(); recommendationTask = nil
        pendingCollection = nil
        activeCollection = nil
        pendingPlay = nil
        queuePersistenceDebounceTask?.cancel(); queuePersistenceDebounceTask = nil
        bufferingPublishTask?.cancel(); bufferingPublishTask = nil
        lastPublishedPlaybackRate = nil; lastPublishedEntryID = nil
        resourceRevision = UUID(); resourceTask?.cancel(); clearNextPreparation(); resourceTask = nil; resolvingResource = false
        audio?.onStateChange = nil; audio?.onTimeChange = nil; audio?.onAdvanced = nil; audio?.onFinished = nil
        audio?.shutdown(); audio = nil; mediaSession?.shutdown(); mediaSession = nil
        loadedEntry = nil; preparedEntry = nil; isPlaying = false
    }

    func refreshRemoteFavoriteState() {
        guard let mediaSession else { return }
        guard hasCurrent, toggleFavoriteAction != nil else {
            mediaSession.setFavoriteState(enabled: false, isFavorite: false)
            return
        }
        if let resolveFavoriteState {
            if let isFavorite = resolveFavoriteState(current) {
                mediaSession.setFavoriteState(enabled: true, isFavorite: isFavorite)
            } else {
                mediaSession.setFavoriteState(enabled: false, isFavorite: false)
            }
        } else {
            mediaSession.setFavoriteState(enabled: true, isFavorite: current.isFavorite)
        }
    }

    private func toggleCurrentFavoriteFromRemote() {
        guard hasCurrent, let toggleFavoriteAction else { return }
        toggleFavoriteAction(current)
        refreshRemoteFavoriteState()
    }

    private func updateRemoteCommandAvailability() {
        mediaSession?.setCanSkipForward(canSkipForward)
        refreshRemoteFavoriteState()
    }

    var mediaSessionPublishCountForTesting: Int { mediaSession?.publishCount ?? 0 }

    private func isTransientMidTrackBuffering(playbackRate: Double) -> Bool {
        guard playbackRate == 0,
              hasCurrent,
              let entry = currentEntryID,
              entry == lastPublishedEntryID,
              (lastPublishedPlaybackRate ?? 0) > 0,
              isPlaying,
              !resolvingResource,
              !retryingPlayback,
              let audio,
              audio.isPlaying,
              audio.isLoading,
              audio.error == nil else {
            return false
        }
        return true
    }

    private func updateNowPlaying(allowBufferingGrace: Bool = true) {
        defer { onWidgetStateChange?() }
        guard hasCurrent, let mediaSession else {
            bufferingPublishTask?.cancel()
            bufferingPublishTask = nil
            return
        }
        let playbackRate = timelineAnchor.rate
        if allowBufferingGrace, isTransientMidTrackBuffering(playbackRate: playbackRate) {
            if bufferingPublishTask == nil {
                let entry = currentEntryID
                let delay = bufferingPublishGracePeriod
                bufferingPublishTask = Task { [weak self] in
                    do { try await Task.sleep(for: delay) } catch { return }
                    guard !Task.isCancelled, let self else { return }
                    self.bufferingPublishTask = nil
                    guard self.currentEntryID == entry else { return }
                    self.updateNowPlaying(allowBufferingGrace: false)
                }
            }
            refreshRemoteFavoriteState()
            return
        }
        bufferingPublishTask?.cancel()
        bufferingPublishTask = nil
        lastPublishedPlaybackRate = playbackRate
        lastPublishedEntryID = currentEntryID
        mediaSession.update(
            .init(id: current.id, title: current.title, artist: current.artist, album: current.album,
                  artwork: current.artworkData, artworkURL: current.artworkURL,
                  queueIndex: currentIndex, queueCount: occurrences.count),
            elapsed: liveElapsed,
            duration: duration,
            playbackRate: playbackRate
        )
        refreshRemoteFavoriteState()
    }
}

extension NowPlayingModel: FrontAMTrackPlayback {
    var currentSongID: String? { hasCurrent ? current.id : nil }
    var playbackSourceTitle: String? { sourceTitle }
    var playbackSpectrum: (any FrontAMSpectrumSource)? { spectrumAnalyzer }
}
