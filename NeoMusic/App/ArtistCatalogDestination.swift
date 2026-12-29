import SwiftUI

extension LibraryRoute {
    var isCatalogAlbum: Bool { if case .album = self { true } else { false } }
}

struct ArtistCatalogDestination: View {
    let route: LibraryRoute
    let integration: ArtistMusicIntegration
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.libraryNavigationPreview) private var navigationPreview
    @State private var needsForegroundReload = false
    @State private var foregroundReloadTask: Task<Void, Never>?

    var body: some View {
        Group {
            if let id = ArtistMusicIntegration.number(route) {
                if case .album = route {
                    album(id)
                } else if let detail = integration.artistDetail(id) {
                    artistPage(detail)
                } else if let error = integration.error(route) {
                    ContentUnavailableView {
                        Label("暂时无法读取", systemImage: "exclamationmark.circle")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("重试") {
                            Task { await integration.load(route) }
                        }
                    }
                } else if case .artist = route {
                    Color.black.ignoresSafeArea()
                } else {
                    CatalogLoadingFeedback(title: "正在载入艺人")
                }
            }
        }
        .environment(\.songMenuActions, integration.songActions(route))
        .environment(\.collectionMenuActions, integration.collectionActions)
        .task(id: "\(route):\(integration.sessionIdentity)") { await integration.load(route) }
        .onChange(of: scenePhase) { _, new in
            if new == .background {
                needsForegroundReload = true
                foregroundReloadTask?.cancel()
                foregroundReloadTask = nil
            } else if new == .active, needsForegroundReload {
                needsForegroundReload = false
                foregroundReloadTask?.cancel()
                foregroundReloadTask = Task {
                    try? await Task.sleep(for: .milliseconds(350))
                    guard !Task.isCancelled else { return }
                    await integration.load(route)
                }
            }
        }
        .onDisappear {
            foregroundReloadTask?.cancel()
            foregroundReloadTask = nil
        }
    }

    @ViewBuilder private func artistPage(_ detail: ArtistDetail) -> some View {
        let playSongRow: (LibrarySongItem) -> Void = { integration.play(route, song: $0, givesFeedback: false) }
        if case .artistSection(_, let section) = route {
            ArtistSectionView(detail: detail, section: section, playSong: playSongRow)
        } else {
            ArtistDetailView(
                detail: detail,
                playSong: { integration.play(route, song: $0) },
                playSongRow: playSongRow,
                toggleFavorite: { integration.toggle(route) },
                collectRelease: { item in integration.collectRelease(item) },
                retry: { key in Task { await integration.retryArtistDetail(route, key: key) } }
            )
        }
    }

    private func album(_ id: Int64) -> some View {
        let preview = navigationPreview.flatMap { $0.route == route ? $0 : nil }
        let loadedDetail = integration.albumDetail(id)
        let error = LibraryNetworkAccess.isOffline && loadedDetail != nil ? nil : integration.error(route)
        let membership = integration.albumMembershipState(id)
        let detail = loadedDetail ?? preview.map {
            CollectionDetail(kind: .album, title: $0.title, subtitle: $0.subtitle, artwork: $0.artwork,
                             tint: .clear, albumBackdrop: $0.albumBackdrop,
                             isInLibrary: membership.isInLibrary, isPinned: membership.isPinned, songs: [], route: route)
        }
        return CollectionDetailView(detail: detail, awaitingDetail: loadedDetail == nil && error == nil,
                                    loadError: error, retry: { Task { await integration.load(route) } })
    }
}

struct CatalogLoadingFeedback: View {
    let title: LocalizedStringKey
    @State private var showsProgress = false

    var body: some View {
        Group {
            if showsProgress {
                ProgressView(title)
                    .accessibilityIdentifier("catalog.loading")
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            showsProgress = false
            do {
                try await Task.sleep(for: .seconds(3))
                try Task.checkCancellation()
                showsProgress = true
            } catch {}
        }
        .onDisappear { showsProgress = false }
    }
}
