import FrontAMCore
import FrontAMPages
import SwiftUI
import UIKit

/// Generic `LibraryArtworkSurfaceView` host that registers its backing `UIView` in `LibraryArtworkSources`
/// for smooth Apple Music zoom transitions without type-erasing content into `AnyView`.
struct HostedLibraryCardArtwork<Content: View>: UIViewRepresentable {
    let sources: LibraryArtworkSources
    let sourceID: String
    let cornerRadius: CGFloat
    let content: Content

    init(
        sources: LibraryArtworkSources,
        sourceID: String,
        cornerRadius: CGFloat,
        @ViewBuilder content: () -> Content
    ) {
        self.sources = sources
        self.sourceID = sourceID
        self.cornerRadius = cornerRadius
        self.content = content()
    }

    final class Coordinator {
        var sources: LibraryArtworkSources
        var sourceID: String

        init(_ sources: LibraryArtworkSources, _ sourceID: String) {
            self.sources = sources
            self.sourceID = sourceID
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(sources, sourceID)
    }

    func makeUIView(context: Context) -> LibraryArtworkSurfaceView {
        let view = LibraryArtworkSurfaceView()
        view.isUserInteractionEnabled = false
        sources.register(view, for: sourceID)
        view.layer.cornerRadius = cornerRadius
        view.clipsToBounds = true
        return view
    }

    func updateUIView(_ view: LibraryArtworkSurfaceView, context: Context) {
        if context.coordinator.sourceID != sourceID || context.coordinator.sources !== sources {
            context.coordinator.sources.remove(view, for: context.coordinator.sourceID)
            context.coordinator.sources = sources
            context.coordinator.sourceID = sourceID
        }
        sources.register(view, for: sourceID)
        view.layer.cornerRadius = cornerRadius
        view.clipsToBounds = true
        let configuration = UIHostingConfiguration {
            content.libraryHostedAppearance(context.environment)
        }.margins(.all, 0)
        if let hosted = view.subviews.first as? any UIContentView {
            hosted.configuration = configuration
        } else {
            let hosted = configuration.makeContentView()
            hosted.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(hosted)
            NSLayoutConstraint.activate([
                hosted.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                hosted.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                hosted.topAnchor.constraint(equalTo: view.topAnchor),
                hosted.bottomAnchor.constraint(equalTo: view.bottomAnchor)
            ])
        }
    }

    static func dismantleUIView(_ view: LibraryArtworkSurfaceView, coordinator: Coordinator) {
        coordinator.sources.remove(view, for: coordinator.sourceID)
    }
}

/// Shared Apple Music-style hero card container unifying typography, brand badge,
/// rounded clipping, drop shadow, and optional zoom-source hosting without `AnyView`.
struct HeroCardShell<Background: View>: View {
    struct ZoomSource {
        let sources: LibraryArtworkSources
        let sourceID: String
    }

    let eyebrow: String?
    let title: String
    var subtitle: String? = nil
    var titleLineLimit: Int? = 2
    var brandColor: Color = .white
    var showsBrandDropShadow: Bool = false
    var trailingInset: CGFloat = DesignTokens.Spacing.heroCardInset
    var zoomSource: ZoomSource? = nil
    let action: () -> Void
    @ViewBuilder let background: () -> Background

    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.horizontalSizeClass) private var sizeClass
    @ScaledMetric(relativeTo: .footnote) private var subtitleLineSpacing: CGFloat = 4

    private var heroWidth: CGFloat { HomeMetrics.heroWidth(isRegular: sizeClass == .regular) }
    private var heroHeight: CGFloat { HomeMetrics.heroHeight(isRegular: sizeClass == .regular) }

    var body: some View {
        if let zoomSource {
            Button(action: action) {
                Color.clear
                    .frame(width: heroWidth, height: heroHeight)
                    .overlay {
                        HostedLibraryCardArtwork(
                            sources: zoomSource.sources,
                            sourceID: zoomSource.sourceID,
                            cornerRadius: DesignTokens.Radius.heroCard
                        ) {
                            cardSurface(fixedHeight: true)
                        }
                        .allowsHitTesting(false)
                    }
                    .contentShape(.rect(cornerRadius: DesignTokens.Radius.heroCard))
                    .shadow(color: .black.opacity(0.18), radius: 16, x: 0, y: 12)
            }
            .buttonStyle(.plain)
        } else {
            Button(action: action) {
                cardSurface(fixedHeight: false)
                    .background {
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.heroCard)
                            .fill(Color(.systemBackground))
                            .shadow(color: .black.opacity(0.18), radius: 16, x: 0, y: 12)
                    }
                    .contentShape(.rect(cornerRadius: DesignTokens.Radius.heroCard))
            }
            .buttonStyle(HomePlaybackHeroButtonStyle())
        }
    }

    private func cardSurface(fixedHeight: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Spacer(minLength: (!fixedHeight && textSize.isAccessibilitySize) ? heroHeight - DesignTokens.Spacing.heroCardInset : 0)
            if let eyebrow, !eyebrow.isEmpty {
                Text(eyebrow)
                    .font(.footnote)
                    .foregroundStyle(Color(.sRGB, white: 0.55, opacity: 1))
                    .blendMode(.plusLighter)
                    .lineLimit(textSize.isAccessibilitySize ? nil : 1)
            }
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(brandColor)
                .lineLimit(textSize.isAccessibilitySize ? nil : titleLineLimit)
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(Color(.sRGB, white: 0.55, opacity: 1))
                    .blendMode(.plusLighter)
                    .lineSpacing(subtitleLineSpacing)
                    .lineLimit(textSize.isAccessibilitySize ? 2 : 3)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .multilineTextAlignment(.leading)
        .padding([.leading, .bottom], DesignTokens.Spacing.heroCardInset)
        .padding(.top, fixedHeight ? 0 : DesignTokens.Spacing.heroCardInset)
        .padding(.trailing, trailingInset)
        .frame(width: heroWidth, alignment: .leading)
        .fixedSize(horizontal: false, vertical: !fixedHeight && textSize.isAccessibilitySize)
        .frame(
            minHeight: heroHeight,
            maxHeight: fixedHeight ? heroHeight : nil,
            alignment: .bottomLeading
        )
        .background {
            background()
        }
        .overlay(alignment: .topTrailing) {
            brandBadge
        }
        .clipShape(.rect(cornerRadius: DesignTokens.Radius.heroCard))
        .contentShape(.rect(cornerRadius: DesignTokens.Radius.heroCard))
    }

    private var brandBadge: some View {
        Text(verbatim: "NeoMusic")
            .font(.system(size: 15, weight: .heavy)).tracking(-0.5)
            .scaleEffect(x: 1.2, y: 1, anchor: .trailing)
            .foregroundStyle(brandColor)
            .shadow(color: showsBrandDropShadow ? .black.opacity(0.24) : .clear, radius: 4, x: 0, y: 1)
            .padding(.top, 8).padding(.trailing, 11)
            .accessibilityHidden(true)
    }
}

private struct HomePlaybackHeroButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.contentShape(.rect(cornerRadius: DesignTokens.Radius.heroCard))
    }
}

struct HomeSimilarArtistsHeroCard: View {
    let card: HomeSimilarArtistsCardItem
    let state: HomeQuickActionState
    let action: () -> Void
    @Environment(\.artworkLoadAction) private var loadArtwork
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var resolvedPaletteURL: URL?
    @State private var resolvedPalette: SimilarArtistCardPalette?

    private var isLoading: Bool { state == .loading }

    private var primaryFileURL: URL? {
        guard let primary = card.portraits.first else { return nil }
        if case .file(let url) = primary.artwork { return url }
        if let id = primary.artwork.loadID { return loadArtwork.provider.resolvedURL(for: id) }
        return nil
    }

    private var displayedPalette: SimilarArtistCardPalette {
        if let url = primaryFileURL {
            if let cached = SimilarArtistCardPaletteCache.cached(for: url) {
                return cached
            }
            if resolvedPaletteURL == url, let resolvedPalette {
                return resolvedPalette
            }
        }
        return .neutralGraphite
    }

    private var eyebrowText: String {
        switch state {
        case .idle, .loading: card.eyebrow
        case .failed: "轻点重试"
        }
    }

    private var accessibilityHintText: String {
        if case .failed = state { return "重新尝试播放相似艺人电台" }
        return "开始播放相似艺人推荐歌曲"
    }

    var body: some View {
        HeroCardShell(
            eyebrow: eyebrowText,
            title: card.title,
            action: action
        ) {
            ZStack(alignment: .topLeading) {
                LinearGradient(
                    colors: [displayedPalette.topColor, displayedPalette.bottomColor],
                    startPoint: .top,
                    endPoint: .bottom
                )
                artistCluster
            }
        }
        .disabled(isLoading)
        .animation(.easeOut(duration: 0.2), value: resolvedPalette)
        .task(id: primaryFileURL) {
            await resolvePalette()
        }
        .accessibilityLabel("\(card.eyebrow)，\(card.title)")
        .accessibilityValue(isLoading ? "正在准备播放" : "")
        .accessibilityHint(accessibilityHintText)
        .accessibilityIdentifier("home.hero-similar-artists.\(card.id)")
    }

    @ViewBuilder
    private var artistCluster: some View {
        let isRegular = sizeClass == .regular
        let heroWidth = HomeMetrics.heroWidth(isRegular: isRegular)
        let heroHeight = HomeMetrics.heroHeight(isRegular: isRegular)
        let scale = heroWidth / HomeMetrics.heroWidth
        let portraits = Array(card.portraits.prefix(3))
        ZStack(alignment: .topLeading) {
            Color.clear
            if portraits.indices.contains(0) {
                portraitCircle(portraits[0], diameter: 142 * scale, index: 0)
                    .position(x: portraits.count == 1 ? heroWidth * 0.5 : 87 * scale, y: 86 * scale)
            }
            if portraits.indices.contains(1) {
                portraitCircle(portraits[1], diameter: 80 * scale, index: 1)
                    .position(x: 192 * scale, y: 140 * scale)
            }
            if portraits.indices.contains(2) {
                portraitCircle(portraits[2], diameter: 72 * scale, index: 2)
                    .position(x: 127 * scale, y: 191 * scale)
            }
        }
        .frame(width: heroWidth, height: heroHeight)
        .allowsHitTesting(false)
    }

    private func portraitCircle(_ portrait: HomeSimilarArtistPortrait, diameter: CGFloat, index: Int) -> some View {
        ZStack {
            Circle().fill(Color.black.opacity(0.16))
            ArtworkView(
                artwork: portrait.artwork,
                contentID: "hero-similar-artist:\(card.id):\(index):\(portrait.id)",
                cornerRadius: 0,
                showsBorder: false,
                fillsSlot: true
            )
            .environment(\.nativeArtworkSurfaceEnabled, false)
        }
        .frame(width: diameter, height: diameter)
        .clipShape(Circle())
    }

    private func resolvePalette() async {
        guard let url = primaryFileURL else { return }
        if let hit = SimilarArtistCardPaletteCache.cached(for: url) {
            resolvedPaletteURL = url
            resolvedPalette = hit
            return
        }
        guard let extracted = await SimilarArtistCardPaletteCache.resolve(fileURL: url),
              !Task.isCancelled else { return }
        resolvedPaletteURL = url
        resolvedPalette = extracted
    }
}

struct HomeSimilarSongsHeroCard: View {
    let card: HomeSimilarSongsCardItem
    let state: HomeQuickActionState
    let action: () -> Void

    private var isLoading: Bool { state == .loading }

    private var eyebrowText: String {
        switch state {
        case .idle, .loading: card.eyebrow
        case .failed: "轻点重试"
        }
    }

    private var accessibilityHintText: String {
        if case .failed = state { return "重新尝试播放相似歌曲" }
        return "开始播放相似歌曲"
    }

    var body: some View {
        HeroCardShell(
            eyebrow: eyebrowText,
            title: card.title,
            showsBrandDropShadow: true,
            action: action
        ) {
            HomeQuickActionArtwork(
                item: HomeQuickActionItem(action: .similarSongs, artwork: card.artwork, subtitle: "")
            )
        }
        .disabled(isLoading)
        .accessibilityLabel("\(card.eyebrow)，\(card.title)")
        .accessibilityValue(isLoading ? "正在准备播放" : "")
        .accessibilityHint(accessibilityHintText)
        .accessibilityIdentifier("home.hero-similar-songs.\(card.id)")
    }
}

struct HomeRadarPlaylistHeroCard: View {
    let card: HomeRadarPlaylistCardItem
    let ownerID: String?
    let sources: LibraryArtworkSources
    let sourceID: String
    let prepareNavigation: (LibraryNavigationPreview) -> Void
    @Environment(\.openLibraryRoute) private var openRoute
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var coverVisible = false
    @ScaledMetric(relativeTo: .footnote) private var featuredCreditLineSpacing: CGFloat = 4

    private var fittedArtistCredits: String {
        let category = UIContentSizeCategory(textSize)
        let traits = UITraitCollection(preferredContentSizeCategory: category)
        let font = UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: traits)
        let creditWidth = HomeMetrics.heroWidth(isRegular: sizeClass == .regular) - DesignTokens.Spacing.heroCardInset - 14 - 6
        return HeroArtistCreditsFormatter.fit(
            card.artistNames,
            maxWidth: creditWidth,
            maxLines: textSize.isAccessibilitySize ? 2 : 3,
            font: font,
            lineSpacing: featuredCreditLineSpacing
        )
    }

    var body: some View {
        let credits = fittedArtistCredits
        HeroCardShell(
            eyebrow: nil,
            title: card.title,
            subtitle: credits,
            titleLineLimit: 1,
            brandColor: card.theme.brandRGB.color,
            showsBrandDropShadow: card.theme.needsDarkTextScrim,
            trailingInset: 14,
            zoomSource: .init(sources: sources, sourceID: sourceID),
            action: openDetail
        ) {
            ZStack(alignment: .bottom) {
                RadarHeroWaveBackdrop(
                    theme: card.theme,
                    isActive: coverVisible && scenePhase != .background
                )
                if card.theme.needsDarkTextScrim {
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.45),
                            .init(color: .black.opacity(0.28), location: 0.74),
                            .init(color: .black.opacity(0.46), location: 1.0)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .allowsHitTesting(false)
                }
            }
        }
        .onScrollVisibilityChange(threshold: 0.01) { coverVisible = $0 }
        .accessibilityLabel(card.title)
        .accessibilityValue(credits)
        .accessibilityHint("打开歌单详情")
        .accessibilityIdentifier("home.hero-radar.\(card.id)")
    }

    private func openDetail() {
        let credits = fittedArtistCredits
        let preview = LibraryNavigationPreview(
            route: card.route,
            ownerID: ownerID,
            title: card.title,
            subtitle: credits.isEmpty ? nil : credits,
            artwork: RadarPlaylistArtworkStore.cardArtwork(for: card.theme),
            albumBackdrop: card.theme.detailBackdrop
        )
        prepareNavigation(preview)
        openRoute(card.route, preview: preview, sourceProvider: { [sources, sourceID] in sources.view(for: sourceID) })
    }
}

struct HomeHeroPlaceholderHeroCard: View {
    let card: HomeHeroPlaceholderCardItem
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.horizontalSizeClass) private var sizeClass
    @ScaledMetric(relativeTo: .caption) private var eyebrowSize: CGFloat = 12
    @ScaledMetric(relativeTo: .footnote) private var subtitleSize: CGFloat = 13

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("占位样式")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color(.tertiarySystemFill), in: Capsule())

            Spacer(minLength: textSize.isAccessibilitySize ? 60 : 0)

            if !card.eyebrow.isEmpty {
                Text(card.eyebrow)
                    .font(.system(size: eyebrowSize, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(textSize.isAccessibilitySize ? nil : 1)
            }
            Text(card.title)
                .font(.title3.bold())
                .foregroundStyle(.primary)
                .lineLimit(textSize.isAccessibilitySize ? nil : 2)
            if !card.subtitle.isEmpty {
                Text(card.subtitle)
                    .font(.system(size: subtitleSize))
                    .foregroundStyle(.secondary)
                    .lineLimit(textSize.isAccessibilitySize ? nil : 1)
            }
        }
        .multilineTextAlignment(.leading)
        .padding(DesignTokens.Spacing.heroCardInset)
        .frame(width: HomeMetrics.heroWidth(isRegular: sizeClass == .regular), alignment: .leading)
        .frame(minHeight: HomeMetrics.heroHeight(isRegular: sizeClass == .regular), alignment: .bottomLeading)
        .background(Color(.secondarySystemBackground))
        .clipShape(.rect(cornerRadius: DesignTokens.Radius.heroCard))
        .overlay {
            RoundedRectangle(cornerRadius: DesignTokens.Radius.heroCard)
                .strokeBorder(Color.secondary.opacity(0.28), style: StrokeStyle(lineWidth: 1, dash: [6, 4]))
        }
        .accessibilityLabel("\(card.eyebrow)，\(card.title)，样式占位")
        .accessibilityIdentifier("home.hero-placeholder.\(card.id)")
    }
}

struct HomeFeaturedCoverHeroCard: View {
    let card: HomeFeaturedCoverCardItem
    var similarState: HomeQuickActionState = .idle
    let ownerID: String?
    let sources: LibraryArtworkSources
    let sourceID: String
    let prepareNavigation: (LibraryNavigationPreview) -> Void
    let playSimilarSeed: (Int64, String) -> Void
    @Environment(\.openLibraryRoute) private var openRoute

    private var effectiveState: HomeQuickActionState {
        if case .playSimilar = card.action { return similarState }
        return .idle
    }

    private var isLoading: Bool { effectiveState == .loading }

    private var eyebrowText: String {
        switch effectiveState {
        case .idle: card.eyebrow
        case .loading: "正在准备播放"
        case .failed: "轻点重试"
        }
    }

    private var accessibilityHintText: String {
        switch card.action {
        case .navigate:
            return "打开详情"
        case .playSimilar:
            if case .failed = effectiveState { return "重新尝试相似歌曲推荐" }
            return "开始播放相似歌曲"
        }
    }

    var body: some View {
        HeroCardShell(
            eyebrow: eyebrowText,
            title: card.title,
            subtitle: effectiveState == .idle ? card.subtitle : nil,
            showsBrandDropShadow: true,
            trailingInset: 14,
            zoomSource: .init(sources: sources, sourceID: sourceID),
            action: activate
        ) {
            HomeQuickActionArtwork(
                item: HomeQuickActionItem(action: .similarSongs, artwork: card.artwork, subtitle: "")
            )
        }
        .disabled(isLoading)
        .accessibilityLabel("\(card.eyebrow)，\(card.title)")
        .accessibilityValue(card.subtitle)
        .accessibilityHint(accessibilityHintText)
        .accessibilityIdentifier("home.hero-cover.\(card.id)")
    }

    private func activate() {
        switch card.action {
        case .navigate(let route):
            let preview = LibraryNavigationPreview(
                route: route,
                ownerID: ownerID,
                title: card.title,
                subtitle: card.subtitle.isEmpty ? nil : card.subtitle,
                artwork: card.artwork,
                albumBackdrop: card.albumBackdrop
            )
            prepareNavigation(preview)
            openRoute(route, preview: preview, sourceProvider: { [sources, sourceID] in sources.view(for: sourceID) })
        case .playSimilar(let seedSongID, let seedTitle):
            playSimilarSeed(seedSongID, seedTitle)
        }
    }
}
