import SwiftUI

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
    private(set) var pendingRemoval: [LibrarySongItem] = []
    var storageRestoreError: String?
    var retryStorageRestore: (() async -> Void)?
    var downloadAction: ([LibrarySongItem]) -> Void = { _ in }
    var stopAction: ([LibrarySongItem]) -> Void = { _ in }
    var removeAction: ([LibrarySongItem]) -> Void = { _ in }
    var isDownloadable: (LibrarySongItem) -> Bool = { _ in false }
    var isRemovable: (LibrarySongItem) -> Bool = { _ in false }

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
    func collectionState(of route: LibraryRoute) -> CollectionState? { self[collection: route] }

    private func publishSongValue(_ id: String) {
        let value = remoteStates[id] ?? (!managedSongIDs.contains(id) && localIDs.contains(id) ? .downloaded : nil)
        guard songValues[id] != value else { return }
        withMutation(keyPath: \.states) {
            withMutation(keyPath: \.[song: id]) { songValues[id] = value }
        }
    }

    private func publishCollectionValue(_ value: CollectionState?, for route: LibraryRoute) {
        guard collectionValues[route] != value else { return }
        withMutation(keyPath: \.[collection: route]) { collectionValues[route] = value }
    }

    func publish(states: [String: SongState], managedSongIDs: Set<String>, individualSongIDs: Set<String> = []) {
        if self.individualSongIDs != individualSongIDs { self.individualSongIDs = individualSongIDs }
        let changed = Set(remoteStates.keys).union(states.keys).union(self.managedSongIDs).union(managedSongIDs)
        remoteStates = states
        if self.managedSongIDs != managedSongIDs { self.managedSongIDs = managedSongIDs }
        for id in changed { publishSongValue(id) }
    }

    func update(states: [String: SongState], collections: [LibraryRoute: CollectionState]) {
        for (id, value) in states {
            remoteStates[id] = value
            if !managedSongIDs.contains(id) { managedSongIDs.insert(id) }
            publishSongValue(id)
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
        for id in changed { publishSongValue(id) }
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
    func canRemove(_ song: LibrarySongItem) -> Bool { managedSongIDs.contains(song.id) && isRemovable(song) }
    func beginDownload() -> Bool {
        guard LibraryNetworkAccess.allowOnlineAction() else { return false }
        LibraryHaptics.impact()
        return true
    }

    func download(_ songs: [LibrarySongItem]) {
        let selection = songs.filter(isDownloadable)
        guard !selection.isEmpty, beginDownload() else { return }
        downloadAction(selection)
    }

    func stop(_ songs: [LibrarySongItem]) {
        let selection = songs.filter { state(of: $0.id)?.isActive == true }
        guard !selection.isEmpty else { return }
        LibraryHaptics.impact()
        stopAction(selection)
    }
    func remove(_ songs: [LibrarySongItem]) {
        let removable = songs.filter(canRemove)
        if !removable.isEmpty { removeAction(removable) }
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
