import SwiftUI
import UIKit
import FrontAMCore
import FrontAMPages

struct HomeMemoryCardItem: Identifiable, Equatable {
    let id: String
    let playlistID: Int64
    let descriptor: NeteaseMemoryPlaylist.Descriptor
    @ArtworkResource var artwork: Artwork
    let route: LibraryRoute

    init(
        id: String,
        playlistID: Int64,
        descriptor: NeteaseMemoryPlaylist.Descriptor,
        artwork: Artwork,
        route: LibraryRoute
    ) {
        self.id = id
        self.playlistID = playlistID
        self.descriptor = descriptor
        self.artwork = artwork
        self.route = route
    }
}

struct HomeMemorySection: Identifiable, Equatable {
    let id: String
    let title: String
    let items: [HomeMemoryCardItem]
}

struct HomeMemoryPlaylistShelf: View {
    let section: HomeMemorySection
    let ownerID: String?
    let sources: LibraryArtworkSources
    let prepareNavigation: (LibraryNavigationPreview) -> Void
    @Environment(\.horizontalSizeClass) private var sizeClass
    @ScaledMetric(relativeTo: .title3) private var headingSize: CGFloat = 20

    var body: some View {
        let isRegular = sizeClass == .regular
        let margin = HomeMetrics.margin(isRegular: isRegular)
        let cardSpacing = HomeMetrics.cardSpacing(isRegular: isRegular)
        VStack(alignment: .leading, spacing: HomeMetrics.headingSpacing) {
            if !section.title.isEmpty {
                Text(section.title)
                    .font(.system(size: isRegular ? headingSize + 2 : headingSize, weight: .bold))
                    .padding(.horizontal, margin)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("home.heading.\(section.id)")
            }
            if !section.items.isEmpty {
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: cardSpacing) {
                        ForEach(section.items) { item in
                            HomeMemoryPlaylistCard(
                                item: item,
                                ownerID: ownerID,
                                sources: sources,
                                sourceID: "\(ownerID ?? "public"):\(section.id):\(item.id)",
                                prepareNavigation: prepareNavigation
                            )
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
    }
}

private struct HomeMemoryPlaylistCard: View {
    let item: HomeMemoryCardItem
    let ownerID: String?
    let sources: LibraryArtworkSources
    let sourceID: String
    let prepareNavigation: (LibraryNavigationPreview) -> Void
    @Environment(\.openLibraryRoute) private var openRoute
    @Environment(\.artworkLoadAction) private var loadArtwork
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.horizontalSizeClass) private var sizeClass

    private var coverSize: CGFloat {
        HomeMetrics.artworkSize(isRegular: sizeClass == .regular)
    }

    var body: some View {
        Button {
            let cachedBackdrop = loadArtwork.provider.cachedBackdrop(for: item.artwork)
            let preview = LibraryNavigationPreview(
                route: item.route,
                ownerID: ownerID,
                title: item.descriptor.title,
                subtitle: item.descriptor.byline,
                artwork: item.artwork,
                albumBackdrop: cachedBackdrop
            )
            prepareNavigation(preview)
            openRoute(item.route, preview: preview, sourceProvider: { [sources, sourceID] in sources.view(for: sourceID) })
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HostedLibraryCardArtwork(
                    sources: sources,
                    sourceID: sourceID,
                    cornerRadius: DesignTokens.Radius.card
                ) {
                    cardArtworkSurface
                }
                .frame(width: coverSize, height: coverSize)
                .clipShape(.rect(cornerRadius: DesignTokens.Radius.card))
                .overlay {
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
                        .strokeBorder(.black.opacity(0.10), lineWidth: 1 / displayScale)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(item.descriptor.title)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .lineLimit(textSize.isAccessibilitySize ? nil : 1)
                    if !item.descriptor.artistsText.isEmpty {
                        Text(item.descriptor.artistsText)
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
        .accessibilityLabel(accessibilityLabelText)
        .accessibilityHint("打开歌单详情")
        .accessibilityIdentifier("home.item.\(item.id)")
    }

    private var accessibilityLabelText: String {
        var parts = [item.descriptor.title]
        if let year = item.descriptor.year, !item.descriptor.isAnnual {
            parts.insert("\(year)年", at: 0)
        }
        if !item.descriptor.artistsText.isEmpty {
            parts.append(item.descriptor.artistsText)
        }
        return parts.joined(separator: "，")
    }

    private var cardArtworkSurface: some View {
        ZStack {
            ArtworkView(artwork: item.artwork, contentID: sourceID, cornerRadius: 0, showsBorder: false, fillsSlot: true)
                .environment(\.nativeArtworkSurfaceEnabled, false)

            // Soft top & bottom scrims keep Apple-style Replay typography legible over bright gradients.
            VStack(spacing: 0) {
                LinearGradient(
                    colors: [.black.opacity(0.20), .clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 56)
                Spacer(minLength: 0)
                LinearGradient(
                    colors: [.clear, .black.opacity(0.36)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 86)
            }

            VStack(alignment: .leading, spacing: 0) {
                Text(item.descriptor.eyebrow)
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(0.3)
                    .foregroundStyle(.white.opacity(0.88))
                    .shadow(color: .black.opacity(0.18), radius: 3, x: 0, y: 1)

                Spacer(minLength: 0)

                cardBadgeView
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        }
        .frame(width: coverSize, height: coverSize)
    }

    @ViewBuilder
    private var cardBadgeView: some View {
        switch item.descriptor.period {
        case .monthly(let year, _):
            if let primary = item.descriptor.primaryBadge {
                HStack(alignment: .bottom, spacing: 6) {
                    Text(primary)
                        .font(.system(size: 46, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .tracking(-1.5)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    VStack(alignment: .leading, spacing: 1) {
                        if let abbr = item.descriptor.monthAbbreviation {
                            Text(abbr)
                                .font(.system(size: 14, weight: .semibold, design: .rounded))
                                .foregroundStyle(.white.opacity(0.95))
                        }
                        if let year {
                            Text(String(year))
                                .font(.system(size: 11, weight: .medium, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.white.opacity(0.82))
                        }
                    }
                    .padding(.bottom, 7)
                }
                .shadow(color: .black.opacity(0.20), radius: 6, x: 0, y: 2)
            }
        case .annual:
            if let primary = item.descriptor.primaryBadge {
                VStack(alignment: .leading, spacing: 1) {
                    Text("年度报告")
                        .font(.system(size: 11, weight: .semibold))
                        .tracking(0.4)
                        .foregroundStyle(.white.opacity(0.86))
                    Text(primary)
                        .font(.system(size: 38, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .tracking(-1.2)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .shadow(color: .black.opacity(0.20), radius: 6, x: 0, y: 2)
            }
        case .footprint:
            EmptyView()
        }
    }
}

@MainActor
enum MemoryPlaylistDetailStyleBuilder {
    static let fallbackBackdrop = AlbumArtworkBackdrop(red: 0.16, green: 0.22, blue: 0.30)

    static func artistsBackground(from backdrop: AlbumArtworkBackdrop) -> Color {
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 0
        guard backdrop.uiColor.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha) else {
            return backdrop.color
        }
        let adjustedBrightness: CGFloat = backdrop.colorScheme == .dark
            ? max(0.08, brightness * 0.80)
            : max(0.62, brightness * 0.90)
        let adjustedSaturation = min(1.0, saturation * 1.06)
        return Color(UIColor(hue: hue, saturation: adjustedSaturation, brightness: adjustedBrightness, alpha: 1))
    }

    static func detailStyle(
        descriptor: NeteaseMemoryPlaylist.Descriptor,
        artwork: Artwork,
        previewArtwork: Artwork?,
        contentID: String,
        backdrop: AlbumArtworkBackdrop
    ) -> FeaturedPlaylistDetailStyle {
        FeaturedPlaylistDetailStyle(
            byline: descriptor.byline,
            updateCaption: descriptor.updateCaption,
            backdrop: backdrop,
            artistsBackground: artistsBackground(from: backdrop),
            headerArtwork: AnyView(
                MemoryDetailHeroArtwork(
                    artwork: artwork,
                    previewArtwork: previewArtwork,
                    contentID: contentID,
                    descriptor: descriptor
                )
            ),
            heroSquareSize: nil,
            usesRelativeUpdateDate: false,
            allowsCollectAndDownload: true
        )
    }
}

private struct MemoryDetailHeroArtwork: View {
    let artwork: Artwork
    let previewArtwork: Artwork?
    let contentID: String
    let descriptor: NeteaseMemoryPlaylist.Descriptor

    var body: some View {
        ZStack {
            ArtworkView(
                artwork: artwork,
                contentID: contentID,
                previewArtwork: previewArtwork,
                cornerRadius: 0,
                hidesLoadingPlaceholder: true,
                showsBorder: false,
                fillsSlot: true
            )
            .environment(\.nativeArtworkSurfaceEnabled, false)

            // Position the Apple Music Replay–style emblem in the safe center above the title block.
            GeometryReader { geo in
                let minSide = min(geo.size.width, geo.size.height)
                let scale = min(1.0, max(0.5, minSide / 360.0))
                let isCompactSquare = minSide < 300
                heroEmblem(scale: scale)
                    .frame(maxWidth: min(280, geo.size.width * (isCompactSquare ? 0.82 : 0.64)))
                    .position(x: geo.size.width * 0.5, y: geo.size.height * (isCompactSquare ? 0.50 : 0.45))
            }
        }
    }

    @ViewBuilder
    private func heroEmblem(scale: CGFloat) -> some View {
        switch descriptor.period {
        case .monthly(let year, _):
            if let primary = descriptor.primaryBadge {
                VStack(spacing: 4 * scale) {
                    Text(descriptor.eyebrow)
                        .font(.system(size: max(10, 13 * scale), weight: .semibold))
                        .tracking(1.2 * scale)
                        .foregroundStyle(.white.opacity(0.86))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    HStack(alignment: .bottom, spacing: 10 * scale) {
                        Text(primary)
                            .font(.system(size: 76 * scale, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .tracking(-2.5 * scale)
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                        VStack(alignment: .leading, spacing: 2 * scale) {
                            if let abbr = descriptor.monthAbbreviation {
                                Text(abbr)
                                    .font(.system(size: max(13, 22 * scale), weight: .semibold, design: .rounded))
                                    .foregroundStyle(.white.opacity(0.95))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.6)
                            }
                            if let year {
                                Text(String(year))
                                    .font(.system(size: max(11, 16 * scale), weight: .medium, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(.white.opacity(0.84))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.6)
                            }
                        }
                        .padding(.bottom, 12 * scale)
                    }
                }
                .shadow(color: .black.opacity(0.22), radius: 12 * scale, x: 0, y: 4 * scale)
            }
        case .annual:
            if let primary = descriptor.primaryBadge {
                VStack(spacing: 4 * scale) {
                    Text(descriptor.eyebrow)
                        .font(.system(size: max(10, 13 * scale), weight: .semibold))
                        .tracking(1.2 * scale)
                        .foregroundStyle(.white.opacity(0.86))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    Text(primary)
                        .font(.system(size: 68 * scale, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .tracking(-2.0 * scale)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                    Text("年度听歌报告")
                        .font(.system(size: max(11, 14 * scale), weight: .semibold))
                        .tracking(1.4 * scale)
                        .foregroundStyle(.white.opacity(0.88))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                }
                .shadow(color: .black.opacity(0.22), radius: 12 * scale, x: 0, y: 4 * scale)
            }
        case .footprint:
            EmptyView()
        }
    }
}

struct MemoryPlaylistDetailScope<Content: View>: View {
    let playlistID: String
    let library: PlaylistLibrary
    let fallbackDescriptor: NeteaseMemoryPlaylist.Descriptor?
    let disabled: Bool
    var overrideStyle: FeaturedPlaylistDetailStyle? = nil
    @ViewBuilder let content: () -> Content
    @Environment(NeteaseAccount.self) private var account: NeteaseAccount?
    @Environment(\.artworkLoadAction) private var loadArtwork
    @Environment(\.libraryNavigationPreview) private var navigationPreview
    @State private var sampledBackdrop: (artwork: Artwork, backdrop: AlbumArtworkBackdrop)?

    private var numericPlaylistID: Int64? {
        switch PlaylistRouteIdentity(playlistID) {
        case .homePlaylist(let id): id
        case .account(_, let id): id
        case .downloaded(let id): id
        default: nil
        }
    }

    private var resolvedDescriptor: NeteaseMemoryPlaylist.Descriptor? {
        guard !disabled else { return nil }
        let item = library.playlist(playlistID)
        let cachedDetail = numericPlaylistID.flatMap { account?.home?.cachedDetail(id: $0) }
        let memoryResource = numericPlaylistID.flatMap { account?.home?.memoryResource(id: $0) }

        if let detail = cachedDetail,
           let parsed = NeteaseMemoryPlaylist.parseDescriptor(
               rawTitle: detail.playlist.title,
               creator: detail.playlist.creator,
               blockCode: memoryResource != nil ? NeteaseMemoryPlaylist.blockCode : nil,
               meta: memoryResource?.memoryMeta,
               description: detail.playlist.description,
               updateFrequency: detail.playlist.updateFrequency
           ) {
            return parsed
        }
        if let item,
           let parsed = NeteaseMemoryPlaylist.parseDescriptor(
               rawTitle: item.title,
               creator: item.subtitle ?? "",
               blockCode: memoryResource != nil ? NeteaseMemoryPlaylist.blockCode : nil,
               meta: memoryResource?.memoryMeta,
               description: item.description.isEmpty ? nil : item.description
           ) {
            if let fallbackDescriptor, parsed.year == nil, let fallbackYear = fallbackDescriptor.year, let month = parsed.month {
                return NeteaseMemoryPlaylist.Descriptor(
                    period: .monthly(year: fallbackYear, month: month),
                    title: parsed.title,
                    eyebrow: parsed.eyebrow,
                    artistsText: parsed.artistsText.isEmpty ? fallbackDescriptor.artistsText : parsed.artistsText,
                    byline: "\(fallbackYear)年 · \(NeteaseMemoryPlaylist.creatorName)",
                    updateCaption: parsed.updateCaption ?? fallbackDescriptor.updateCaption
                )
            }
            return parsed
        }
        return fallbackDescriptor
    }

    private var activeArtwork: Artwork {
        if let item = library.playlist(playlistID) {
            let displayed = library.displayArtwork(of: item)
            if displayed != .playlist, displayed != .missing {
                return displayed
            }
        }
        if let preview = navigationPreview {
            return preview.backdropFile.map(Artwork.file) ?? preview.artwork
        }
        return .playlist
    }

    private var resolvedBackdrop: AlbumArtworkBackdrop {
        let artwork = activeArtwork
        if let cached = loadArtwork.provider.cachedBackdrop(for: artwork) {
            return cached
        }
        if sampledBackdrop?.artwork == artwork, let backdrop = sampledBackdrop?.backdrop {
            return backdrop
        }
        if let previewBackdrop = navigationPreview?.albumBackdrop {
            return previewBackdrop
        }
        return MemoryPlaylistDetailStyleBuilder.fallbackBackdrop
    }

    var body: some View {
        let descriptor = overrideStyle == nil ? resolvedDescriptor : nil
        let artwork = descriptor != nil ? activeArtwork : .playlist
        let style: FeaturedPlaylistDetailStyle? = overrideStyle ?? descriptor.map {
            let contentID = navigationPreview?.contentID ?? "memory:\(playlistID)"
            return MemoryPlaylistDetailStyleBuilder.detailStyle(
                descriptor: $0,
                artwork: artwork,
                previewArtwork: navigationPreview?.artwork,
                contentID: contentID,
                backdrop: resolvedBackdrop
            )
        }
        content()
            .environment(\.featuredPlaylistDetailStyle, style)
            .task(id: descriptor != nil ? artwork : nil) {
                guard descriptor != nil else { return }
                guard loadArtwork.provider.cachedBackdrop(for: artwork) == nil else { return }
                if let resolved = await CollectionBackdropResolver.resolve(artwork: artwork, loadArtwork: loadArtwork),
                   !Task.isCancelled {
                    sampledBackdrop = (artwork, resolved)
                }
            }
    }
}
