import SwiftUI

@MainActor
protocol LibraryDownloadCommandHandling {
    func canDownload(_ song: LibrarySongItem) -> Bool
    func canRemove(_ song: LibrarySongItem) -> Bool
    func download(_ songs: [LibrarySongItem])
    func stop(_ songs: [LibrarySongItem])
    func remove(_ songs: [LibrarySongItem])
    func retryStorageRestore() async
}

@MainActor @Observable
final class LibraryDownloads {
    typealias SongState = FrontAMDownloadState
    typealias CollectionState = FrontAMCollectionDownloadState
    @ObservationIgnored private var songValues: [String: SongState] = [:]
    @ObservationIgnored private var collectionValues: [LibraryRoute: CollectionState] = [:]
    @ObservationIgnored private var localIDs: Set<String> = []
    @ObservationIgnored private var remoteStates: [String: SongState] = [:]
    private var individualSongIDs: Set<String> = []
    private(set) var managedSongIDs: Set<String> = []
    private(set) var downloadedSongIDs: Set<String> = []
    private(set) var pendingRemoval: [LibrarySongItem] = []
    var storageRestoreError: String?
    @ObservationIgnored private var commandHandler: (any LibraryDownloadCommandHandling)?

    func configureCommands(_ handler: (any LibraryDownloadCommandHandling)?) {
        commandHandler = handler
    }

    var canRetryStorageRestore: Bool { commandHandler != nil }

    func retryStorageRestore() async {
        await commandHandler?.retryStorageRestore()
    }

    // Read-only forwarding property required by FrontAMDownloadSource.
    var isDownloadable: (LibrarySongItem) -> Bool {
        { [weak self] song in self?.commandHandler?.canDownload(song) ?? false }
    }

    var states: [String: SongState] {
        access(keyPath: \.states)
        return songValues
    }

    private subscript(song id: String) -> SongState? {
        access(keyPath: \.[song: id])
        return songValues[id]
    }

    private subscript(collection route: LibraryRoute) -> CollectionState? {
        access(keyPath: \.[collection: route])
        return collectionValues[route]
    }

    func state(of songID: String) -> SongState? { self[song: songID] }
    func isDownloadedSong(_ songID: String) -> Bool { downloadedSongIDs.contains(songID) }
    func collectionState(of route: LibraryRoute) -> CollectionState? { self[collection: route] }

    private func resolvedSongValue(_ id: String) -> SongState? {
        remoteStates[id] ?? (!managedSongIDs.contains(id) && localIDs.contains(id) ? .downloaded : nil)
    }

    private func applySongChanges(_ candidateIDs: some Sequence<String>) {
        var updates: [(String, SongState?)] = []
        var downloadedChanged = false
        for id in candidateIDs {
            let value = resolvedSongValue(id)
            guard songValues[id] != value else { continue }
            updates.append((id, value))
            if (songValues[id] == .downloaded) != (value == .downloaded) {
                downloadedChanged = true
            }
        }
        guard !updates.isEmpty else { return }
        withMutation(keyPath: \.states) {
            for (id, value) in updates {
                withMutation(keyPath: \.[song: id]) { songValues[id] = value }
            }
        }
        if downloadedChanged {
            var nextDownloaded = downloadedSongIDs
            for (id, value) in updates {
                if value == .downloaded { nextDownloaded.insert(id) } else { nextDownloaded.remove(id) }
            }
            if nextDownloaded != downloadedSongIDs { downloadedSongIDs = nextDownloaded }
        }
    }

    private func publishCollectionValue(_ value: CollectionState?, for route: LibraryRoute) {
        guard collectionValues[route] != value else { return }
        withMutation(keyPath: \.[collection: route]) { collectionValues[route] = value }
    }

    func publish(states: [String: SongState], managedSongIDs: Set<String>, individualSongIDs: Set<String> = []) {
        if self.individualSongIDs != individualSongIDs { self.individualSongIDs = individualSongIDs }
        var changed = Set<String>()
        for (id, oldVal) in remoteStates where states[id] != oldVal { changed.insert(id) }
        for (id, newVal) in states where remoteStates[id] != newVal { changed.insert(id) }
        if self.managedSongIDs != managedSongIDs {
            changed.formUnion(self.managedSongIDs.symmetricDifference(managedSongIDs))
            self.managedSongIDs = managedSongIDs
        }
        remoteStates = states
        if !changed.isEmpty { applySongChanges(changed) }
    }

    func update(states: [String: SongState], collections: [LibraryRoute: CollectionState]) {
        if !states.isEmpty {
            var newManaged: Set<String>?
            for (id, value) in states {
                remoteStates[id] = value
                if !managedSongIDs.contains(id) {
                    if newManaged == nil { newManaged = managedSongIDs }
                    newManaged?.insert(id)
                }
            }
            if let newManaged { managedSongIDs = newManaged }
            applySongChanges(states.keys)
        }
        for (route, value) in collections { publishCollectionValue(value, for: route) }
    }

    func publishCollections(_ values: [LibraryRoute: CollectionState]) {
        for route in Set(collectionValues.keys).union(values.keys) {
            publishCollectionValue(values[route], for: route)
        }
    }

    func setLocalSongs(_ songs: [LibrarySongItem]) {
        let updated = Set(songs.map(\.id)), changed = localIDs.symmetricDifference(updated)
        localIDs = updated
        if !changed.isEmpty { applySongChanges(changed) }
    }
    func isDownloaded(_ songs: [LibrarySongItem]) -> Bool {
        !songs.isEmpty && songs.allSatisfy { state(of: $0.id) == .downloaded }
    }
    func isDownloading(_ songs: [LibrarySongItem]) -> Bool {
        songs.contains { !individualSongIDs.contains($0.id) && state(of: $0.id)?.isActive == true }
    }
    func progress(of songs: [LibrarySongItem]) -> Double {
        guard !songs.isEmpty else { return 0 }
        return songs.reduce(0) { total, song in
            switch state(of: song.id) {
            case .downloaded, .finishing: return total + 1
            case .downloading(let progress) where !individualSongIDs.contains(song.id):
                return total + min(1, max(0, progress))
            default: return total
            }
        } / Double(songs.count)
    }
    func canRemove(_ song: LibrarySongItem) -> Bool {
        managedSongIDs.contains(song.id) && (commandHandler?.canRemove(song) ?? false)
    }
    func beginDownload() -> Bool {
        guard LibraryNetworkAccess.allowOnlineAction() else { return false }
        LibraryHaptics.impact()
        return true
    }

    func download(_ songs: [LibrarySongItem]) {
        guard let commandHandler else { return }
        let selection = songs.filter { commandHandler.canDownload($0) }
        guard !selection.isEmpty, beginDownload() else { return }
        commandHandler.download(selection)
    }

    func stop(_ songs: [LibrarySongItem]) {
        let selection = songs.filter { state(of: $0.id)?.isActive == true }
        guard !selection.isEmpty else { return }
        LibraryHaptics.impact()
        commandHandler?.stop(selection)
    }
    func remove(_ songs: [LibrarySongItem]) {
        let removable = songs.filter(canRemove)
        if !removable.isEmpty { commandHandler?.remove(removable) }
    }
    func requestRemoval(_ songs: [LibrarySongItem]) { pendingRemoval = songs.filter(canRemove) }
    func cancelRemoval() { pendingRemoval = [] }
    func confirmRemoval() {
        let songs = pendingRemoval
        pendingRemoval = []
        guard !songs.isEmpty else { return }
        LibraryHaptics.lightImpact()
        remove(songs)
    }
}

extension View {
    func downloadRemovalConfirmation(colorScheme: ColorScheme? = nil) -> some View {
        modifier(DownloadRemovalConfirmation(colorScheme: colorScheme))
    }
}
private struct DownloadRemovalConfirmation: ViewModifier {
    let colorScheme: ColorScheme?
    @Environment(\.libraryDownloads) private var downloads

    func body(content: Content) -> some View {
        content.nativeAlert(
            message: "将移除所选歌曲的本机文件。使用同一文件的其他播放列表也需要联网播放，收藏和播放列表会保留。",
            isPresented: Binding(
                get: { downloads?.pendingRemoval.isEmpty == false },
                set: { if !$0 { downloads?.cancelRemoval() } }
            ),
            colorScheme: colorScheme,
            actions: [
                NativeAlertAction("移除下载", style: .destructive) { downloads?.confirmRemoval() },
                NativeAlertAction("取消", style: .cancel),
            ]
        )
    }
}

extension LibraryDownloads: FrontAMDownloadSource {}
