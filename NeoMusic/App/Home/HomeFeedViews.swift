import FrontAMCore
import FrontAMPages
import SwiftUI
import UIKit

struct NeoMusicHomeFeedView: View {
    let model: HomeContentModel
    let heroModel: HomeHeroDeckModel
    @Environment(\.openLibraryRoute) private var openRoute
    @Environment(\.horizontalSizeClass) private var sizeClass
    private struct HeroDeckSnapshot: Equatable {
        let usesHeroItems: Bool
        let ids: [String]
    }

    @State private var heroScrollID: String?
    @State private var isPullRefreshing = false
    @State private var quickActionSource: (() -> UIView?)?
    @State private var artworkSources = LibraryArtworkSources()

    private var displayedHeroItems: [HomeHeroDeckItem] {
        if !heroModel.items.isEmpty { return heroModel.items }
        return model.quickActions.map(HomeHeroDeckItem.quickAction)
    }

    var body: some View {
        let isRegular = sizeClass == .regular
        let margin = HomeMetrics.margin(isRegular: isRegular)
        let cardSpacing = HomeMetrics.cardSpacing(isRegular: isRegular)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: HomeMetrics.sectionSpacing(isRegular: isRegular)) {
                if model.isGuest {
                    HStack(spacing: 16) {
                        Text("登录，发现为你推荐的音乐").font(.subheadline).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        Button("登录", action: model.login).font(.subheadline.weight(.semibold))
                    }
                    .padding(.horizontal, margin)
                }
                if !displayedHeroItems.isEmpty {
                    ScrollView(.horizontal) {
                        LazyHStack(spacing: cardSpacing) {
                            ForEach(displayedHeroItems) { entry in
                                switch entry {
                                case .quickAction(let item):
                                    HomeQuickActionCard(
                                        item: item,
                                        state: model.quickActionStates[item.action] ?? .idle,
                                        sources: artworkSources,
                                        sourceID: "\(model.navigationOwnerID ?? "public"):quick:\(item.id)",
                                        allowsImmediateFeedback: false,
                                        captureSource: { quickActionSource = $0 }
                                    ) {
                                        model.performQuickAction(item.action)
                                    }
                                    .id(entry.id)
                                case .coverCard(let card):
                                    let fallbackSimilarState: HomeQuickActionState = {
                                        if case .playSimilar(let seedSongID, _) = card.action, seedSongID > 0 {
                                            let cardID = HomeMusicIntegration.fallbackSimilarCardID(seedSongID: seedSongID)
                                            return heroModel.similarArtistStates[cardID] ?? .idle
                                        }
                                        return model.quickActionStates[.similarSongs] ?? .idle
                                    }()
                                    HomeFeaturedCoverHeroCard(
                                        card: card,
                                        similarState: fallbackSimilarState,
                                        ownerID: model.navigationOwnerID,
                                        sources: artworkSources,
                                        sourceID: "\(model.navigationOwnerID ?? "public"):hero:\(card.id)",
                                        prepareNavigation: model.prepareNavigation,
                                        playSimilarSeed: heroModel.playSimilarSeed
                                    )
                                    .id(entry.id)
                                case .similarArtists(let card):
                                    HomeSimilarArtistsHeroCard(
                                        card: card,
                                        state: heroModel.similarArtistStates[card.id] ?? .idle
                                    ) {
                                        heroModel.playSimilarArtists(card.id, card.artistIDs, card.title)
                                    }
                                    .id(entry.id)
                                case .similarSongs(let card):
                                    HomeSimilarSongsHeroCard(
                                        card: card,
                                        state: heroModel.similarArtistStates[card.id] ?? .idle
                                    ) {
                                        heroModel.playSimilarSongs(card.id, card.songIDs, card.title)
                                    }
                                    .id(entry.id)
                                case .radarPlaylist(let card):
                                    HomeRadarPlaylistHeroCard(
                                        card: card,
                                        ownerID: model.navigationOwnerID,
                                        sources: artworkSources,
                                        sourceID: "\(model.navigationOwnerID ?? "public"):hero:\(card.id)",
                                        prepareNavigation: model.prepareNavigation
                                    )
                                    .id(entry.id)
                                #if DEBUG
                                case .placeholder(let card):
                                    HomeHeroPlaceholderHeroCard(card: card)
                                        .id(entry.id)
                                #else
                                case .placeholder:
                                    EmptyView()
                                #endif
                                }
                            }
                        }
                        .scrollTargetLayout()
                    }
                    .contentMargins(.horizontal, margin, for: .scrollContent)
                    .scrollTargetBehavior(.viewAligned)
                    .scrollIndicators(.hidden)
                    .scrollClipDisabled()
                    .scrollPosition(id: $heroScrollID, anchor: .leading)
                    .onChange(
                        of: HeroDeckSnapshot(
                            usesHeroItems: !heroModel.items.isEmpty,
                            ids: displayedHeroItems.map(\.id)
                        ),
                        initial: true
                    ) { previous, current in
                        guard let firstID = current.ids.first else {
                            heroScrollID = nil
                            return
                        }
                        let switchedDeckSource = !previous.ids.isEmpty && previous.usesHeroItems != current.usesHeroItems
                        let wasAtLeading = heroScrollID == nil || heroScrollID == previous.ids.first
                        let leadingChanged = !previous.ids.isEmpty && previous.ids.first != firstID
                        if wasAtLeading || switchedDeckSource || leadingChanged || !current.ids.contains(where: { $0 == heroScrollID }) {
                            heroScrollID = firstID
                        }
                    }
                    .accessibilityIdentifier("home.quick-actions")
                }
                ForEach(model.feedIssues.filter { $0.sectionID == nil }) { issue in
                    HomeFeedIssueRow(issue: issue) { await model.retryIssue(issue.id) }
                        .padding(.horizontal, margin)
                }
                ForEach(model.sections) { section in
                    if let memory = heroModel.memorySections[section.id] {
                        HomeMemoryPlaylistShelf(
                            section: memory,
                            ownerID: model.navigationOwnerID,
                            sources: artworkSources,
                            prepareNavigation: model.prepareNavigation
                        )
                    } else {
                        #if DEBUG
                        if let placeholder = heroModel.placeholderSections[section.id] {
                            HomePlaceholderShelf(section: placeholder)
                        } else {
                            contentShelf(for: section)
                        }
                        #else
                        contentShelf(for: section)
                        #endif
                    }
                }
                if model.isLoading && !isPullRefreshing && model.sections.isEmpty {
                    ProgressView().frame(maxWidth: .infinity).padding()
                }
            }
            .padding(.top, 15)
            .padding(.bottom, isRegular ? 88 : 24)
        }
        .refreshable {
            isPullRefreshing = true
            defer { isPullRefreshing = false }
            await model.refresh()
        }
        .environment(\.songMenuActions, heroModel.songMenuActions)
        .onChange(of: model.quickActionRoute, initial: true) { _, route in
            guard let route else { return }
            let sourceProvider = quickActionSource
            let preview = model.quickActionPreview
            model.quickActionRoute = nil
            model.quickActionPreview = nil
            quickActionSource = nil
            if let preview { openRoute(route, preview: preview, sourceProvider: sourceProvider ?? { nil }) }
            else if let sourceProvider { openRoute(route, sourceProvider: sourceProvider) }
            else { openRoute(route) }
        }
        .accessibilityIdentifier("home.feed")
        .background(Color(.systemBackground))
        .libraryNavigationTitle("主页")
        .libraryHomeNavigation(title: "主页")
        .toolbar { AccountToolbar() }
    }

    private func contentShelf(for section: HomeContentSection) -> some View {
        let issue = model.feedIssues.first { $0.sectionID == section.id }
        return NeoMusicHomeContentShelf(
            section: section,
            issue: issue,
            ownerID: model.navigationOwnerID,
            sources: artworkSources,
            feedSongsByID: heroModel.feedSongsByID,
            roamingStates: heroModel.similarArtistStates,
            prepareNavigation: model.prepareNavigation,
            retry: { if let issue { await model.retryIssue(issue.id) } }
        ) { item in
            model.play(section.id, item.id)
        }
    }
}

#if DEBUG
private struct HomePlaceholderShelf: View {
    let section: HomePlaceholderSection
    @Environment(\.horizontalSizeClass) private var sizeClass
    @ScaledMetric(relativeTo: .title3) private var headingSize: CGFloat = 20

    var body: some View {
        let isRegular = sizeClass == .regular
        let margin = HomeMetrics.margin(isRegular: isRegular)
        let cardSpacing = HomeMetrics.cardSpacing(isRegular: isRegular)
        let coverSize = HomeMetrics.artworkSize(isRegular: isRegular)
        VStack(alignment: .leading, spacing: HomeMetrics.headingSpacing) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(section.title)
                    .font(.system(size: isRegular ? headingSize + 2 : headingSize, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("home.heading.\(section.id)")
                Text("占位样式")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color(.tertiarySystemFill), in: Capsule())
            }
            .padding(.horizontal, margin)

            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: cardSpacing) {
                    ForEach(section.items) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
                                .fill(Color(.secondarySystemBackground))
                                .frame(width: coverSize, height: coverSize)
                                .overlay {
                                    RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
                                        .strokeBorder(Color.secondary.opacity(0.28), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                                }
                                .overlay {
                                    Image(systemName: "square.dashed")
                                        .font(.title2)
                                        .foregroundStyle(.tertiary)
                                }
                            Text(item.title)
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                            if !item.subtitle.isEmpty {
                                Text(item.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .frame(width: coverSize, alignment: .leading)
                        .accessibilityIdentifier("home.placeholder-item.\(item.id)")
                    }
                }
                .scrollTargetLayout()
            }
            .contentMargins(.horizontal, margin, for: .scrollContent)
            .scrollIndicators(.hidden)
            .accessibilityIdentifier("home.placeholder-shelf.\(section.id)")
        }
    }
}
#endif

private struct HomeSongRowGroup: Identifiable {
    let id: String
    let items: [HomeContentItem]
}

private struct NeoMusicHomeContentShelf: View {
    let section: HomeContentSection
    let issue: HomeFeedIssue?
    let ownerID: String?
    let sources: LibraryArtworkSources
    var feedSongsByID: [String: LibrarySongItem] = [:]
    var roamingStates: [String: HomeQuickActionState] = [:]
    let prepareNavigation: (LibraryNavigationPreview) -> Void
    let retry: () async -> Void
    let play: (HomeContentItem) -> Void
    @Environment(\.horizontalSizeClass) private var sizeClass
    @ScaledMetric(relativeTo: .title3) private var headingSize: CGFloat = 20
    private var isRegular: Bool { sizeClass == .regular }

    private var songGroups: [HomeSongRowGroup] {
        var rawGroups: [[HomeContentItem]] = []
        for item in section.items {
            if let last = rawGroups.last, last.count < 3, last.first?.groupID == item.groupID {
                rawGroups[rawGroups.count - 1].append(item)
            } else {
                rawGroups.append([item])
            }
        }
        return rawGroups.enumerated().compactMap { index, items in
            guard let first = items.first else { return nil }
            return HomeSongRowGroup(id: "\(first.id)#\(index)", items: items)
        }
    }

    var body: some View {
        let margin = HomeMetrics.margin(isRegular: isRegular)
        VStack(alignment: .leading, spacing: HomeMetrics.headingSpacing) {
            if !section.title.isEmpty {
                Text(section.title)
                    .font(.system(size: isRegular ? headingSize + 2 : headingSize, weight: .bold))
                    .padding(.horizontal, margin)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("home.heading.\(section.id)")
            }
            if !section.items.isEmpty {
                if section.kind == .songs || section.kind == .hero {
                    scrollContent.scrollTargetBehavior(.viewAligned)
                } else {
                    scrollContent
                }
            }
            if let issue {
                HomeFeedIssueRow(issue: issue, retry: retry)
                    .padding(.horizontal, margin)
            }
        }
    }

    private var scrollContent: some View {
        let margin = HomeMetrics.margin(isRegular: isRegular)
        let spacing = section.kind == .songs
            ? HomeMetrics.songColumnSpacing(isRegular: isRegular)
            : HomeMetrics.cardSpacing(isRegular: isRegular)
        return ScrollView(.horizontal) {
            LazyHStack(alignment: .top, spacing: spacing) {
                if section.kind == .songs {
                    ForEach(songGroups) { group in
                        VStack(spacing: 0) {
                            ForEach(group.items) { item in
                                let songKey = item.playbackSongID ?? item.id
                                NeoMusicHomeSongRow(
                                    item: item,
                                    resolvedSong: feedSongsByID[songKey],
                                    ownerID: ownerID,
                                    prepareNavigation: prepareNavigation
                                ) {
                                    play(item)
                                }
                                if item.id != group.items.last?.id {
                                    Divider().padding(.leading, DesignTokens.Spacing.rowDividerInset)
                                }
                            }
                        }
                        .containerRelativeFrame(.horizontal) { width, _ in
                            HomeMetrics.songColumnWidth(containerWidth: width, isRegular: isRegular)
                        }
                    }
                } else {
                    ForEach(section.items) { item in
                        let roamingCardID = HomeMusicIntegration.feedRoamingCardID(sectionID: section.id, itemID: item.id)
                        NeoMusicHomeCoverCard(
                            item: item,
                            large: section.kind == .hero,
                            isLoading: roamingStates[roamingCardID] == .loading,
                            ownerID: ownerID,
                            sources: sources,
                            sourceID: "\(ownerID ?? "public"):\(section.id):\(item.id)",
                            prepareNavigation: prepareNavigation
                        ) {
                            play(item)
                        }
                    }
                }
            }
            .scrollTargetLayout()
        }
        .contentMargins(.horizontal, margin, for: .scrollContent)
        .scrollIndicators(.hidden)
        .scrollClipDisabled()
        .accessibilityIdentifier("home.shelf.\(section.id)")
    }
}

private struct NeoMusicHomeSongRow: View {
    let item: HomeContentItem
    let resolvedSong: LibrarySongItem?
    let ownerID: String?
    let prepareNavigation: (LibraryNavigationPreview) -> Void
    let play: () -> Void
    @Environment(\.openLibraryRoute) private var openRoute
    @Environment(\.dynamicTypeSize) private var textSize

    private var menuSong: LibrarySongItem {
        if var resolvedSong {
            if case .file(let url) = item.artwork, resolvedSong.artworkURL == nil {
                resolvedSong.artwork = item.artwork
                resolvedSong.artworkURL = url
            } else if resolvedSong.artwork == .missing, item.artwork != .missing {
                resolvedSong.artwork = item.artwork
            }
            return resolvedSong
        }
        var fallback = LibrarySongItem(
            id: item.playbackSongID ?? item.id,
            title: item.title,
            artist: item.subtitle,
            album: "",
            albumArtist: item.subtitle,
            trackNumber: 0,
            artwork: item.artwork
        )
        if case .file(let url) = item.artwork {
            fallback.artworkURL = url
        }
        return fallback
    }

    var body: some View {
        let song = menuSong
        HStack(spacing: 8) {
            Button {
                switch item.action {
                case .navigate(let route):
                    let preview = LibraryNavigationPreview(route: route, ownerID: ownerID, title: item.title, subtitle: item.subtitle, artwork: item.artwork)
                    prepareNavigation(preview)
                    openRoute(route, preview: preview, sourceProvider: { nil })
                case .playSong:
                    play()
                }
            } label: {
                HStack(spacing: 12) {
                    ArtworkView(
                        artwork: item.artwork,
                        contentID: "\(ownerID ?? "public"):\(item.id)",
                        cornerRadius: DesignTokens.Radius.songRowCover
                    )
                    .environment(\.nativeArtworkSurfaceEnabled, false)
                    .songPlaybackOverlay(songID: item.playbackSongID ?? item.id, cornerRadius: DesignTokens.Radius.songRowCover)
                    .frame(width: DesignTokens.Artwork.rowCoverSize, height: DesignTokens.Artwork.rowCoverSize)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title)
                            .font(.callout)
                            .foregroundStyle(song.unavailabilityReason == nil ? .primary : .secondary)
                            .lineLimit(textSize.isAccessibilitySize ? nil : 1)
                        if let caption = song.unavailabilityReason ?? (item.subtitle.isEmpty ? nil : item.subtitle),
                           !caption.isEmpty {
                            Text(caption)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(textSize.isAccessibilitySize ? nil : 1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("home.item.\(item.id)")

            SongDownloadStatus(
                song: song,
                showsImported: false,
                secondaryStyle: AnyShapeStyle(Color.primary.opacity(0.26))
            )
            TrackMoreButton(
                song: song,
                color: .secondary,
                font: .subheadline.weight(.semibold),
                trailingPadding: -8
            )
        }
        .frame(minHeight: 60)
        .fixedSize(horizontal: false, vertical: true)
        .songContextMenu(song)
    }
}

private struct NeoMusicHomeCoverCard: View {
    let item: HomeContentItem
    let large: Bool
    var isLoading: Bool = false
    let ownerID: String?
    let sources: LibraryArtworkSources
    let sourceID: String
    let prepareNavigation: (LibraryNavigationPreview) -> Void
    let play: () -> Void
    @Environment(\.openLibraryRoute) private var openRoute
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        let coverSize = HomeMetrics.artworkSize(isRegular: sizeClass == .regular)
        if large {
            HomeFeaturedCoverHeroCard(
                card: .init(
                    id: item.id,
                    eyebrow: item.eyebrow ?? "",
                    title: item.title,
                    subtitle: item.subtitle,
                    artwork: item.artwork,
                    action: {
                        if case .navigate(let route) = item.action { return .navigate(route) }
                        return .playSimilar(seedSongID: 0, seedTitle: item.title)
                    }()
                ),
                ownerID: ownerID,
                sources: sources,
                sourceID: sourceID,
                prepareNavigation: prepareNavigation,
                playSimilarSeed: { _, _ in play() }
            )
        } else {
            Button {
                switch item.action {
                case .navigate(let route):
                    let preview = LibraryNavigationPreview(
                        route: route,
                        ownerID: ownerID,
                        title: item.title,
                        subtitle: item.subtitle.isEmpty ? nil : item.subtitle,
                        artwork: item.artwork
                    )
                    prepareNavigation(preview)
                    openRoute(route, preview: preview, sourceProvider: { [sources, sourceID] in sources.view(for: sourceID) })
                case .playSong:
                    play()
                }
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HostedLibraryCardArtwork(
                        sources: sources,
                        sourceID: sourceID,
                        cornerRadius: DesignTokens.Radius.card
                    ) {
                        ArtworkView(artwork: item.artwork, contentID: sourceID, cornerRadius: 0, showsBorder: false, fillsSlot: true)
                            .environment(\.nativeArtworkSurfaceEnabled, false)
                    }
                    .frame(width: coverSize, height: coverSize)
                    .clipShape(.rect(cornerRadius: DesignTokens.Radius.card))
                    .overlay {
                        if isLoading {
                            ZStack {
                                Color.black.opacity(0.32)
                                ProgressView()
                                    .tint(.white)
                            }
                            .clipShape(.rect(cornerRadius: DesignTokens.Radius.card))
                        }
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
                            .strokeBorder(.black.opacity(0.10), lineWidth: 1 / displayScale)
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        Text(item.title)
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .lineLimit(textSize.isAccessibilitySize ? nil : 2)
                        if !item.subtitle.isEmpty {
                            Text(item.subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(textSize.isAccessibilitySize ? nil : 1)
                        }
                    }
                }
                .frame(width: coverSize, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(isLoading)
            .accessibilityLabel(item.subtitle.isEmpty ? item.title : "\(item.title)，\(item.subtitle)")
            .accessibilityValue(isLoading ? "正在准备播放" : "")
            .accessibilityIdentifier("home.item.\(item.id)")
        }
    }
}
