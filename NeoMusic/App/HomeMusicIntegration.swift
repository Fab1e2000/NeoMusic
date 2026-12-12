import SwiftUI
import Observation
import UIKit
import ImageIO
import FrontAMCore

struct HomeFeaturedCoverCardItem: Identifiable, Equatable {
    enum Action: Equatable {
        case navigate(LibraryRoute)
        case playSimilar(seedSongID: Int64, seedTitle: String)
    }

    let id: String
    let eyebrow: String
    let title: String
    let subtitle: String
    @ArtworkResource var artwork: Artwork
    var albumBackdrop: AlbumArtworkBackdrop? = nil
    let action: Action

    init(id: String,
         eyebrow: String,
         title: String,
         subtitle: String,
         artwork: Artwork,
         albumBackdrop: AlbumArtworkBackdrop? = nil,
         action: Action) {
        self.id = id
        self.eyebrow = eyebrow
        self.title = title
        self.subtitle = subtitle
        self.artwork = artwork
        self.albumBackdrop = albumBackdrop
        self.action = action
    }
}

struct HomeSimilarArtistPortrait: Identifiable, Equatable {
    let id: Int64
    let name: String
    @ArtworkResource var artwork: Artwork

    init(id: Int64, name: String, artwork: Artwork) {
        self.id = id
        self.name = name
        self.artwork = artwork
    }
}

struct HomeSimilarArtistsCardItem: Identifiable, Equatable {
    let id: String
    let eyebrow: String
    let title: String
    let artistIDs: [Int64]
    let portraits: [HomeSimilarArtistPortrait]
}

struct HomeSimilarSongsCardItem: Identifiable, Equatable {
    let id: String
    let eyebrow: String
    let title: String
    let songIDs: [Int64]
    @ArtworkResource var artwork: Artwork

    init(id: String, eyebrow: String, title: String, songIDs: [Int64], artwork: Artwork) {
        self.id = id
        self.eyebrow = eyebrow
        self.title = title
        self.songIDs = songIDs
        self.artwork = artwork
    }
}

struct HomeRadarPlaylistCardItem: Identifiable, Equatable {
    let id: String
    let playlistID: Int64
    let theme: RadarPlaylistTheme
    let title: String
    let artistNames: [String]
    let route: LibraryRoute
}

enum HeroArtistCreditsFormatter {
    static let overflowSuffix = "以及其它"
    static let defaultWidth: CGFloat = HomeMetrics.heroWidth - DesignTokens.Spacing.heroCardInset - 14 - 6

    static func fit(
        _ names: [String],
        maxWidth: CGFloat = defaultWidth,
        maxLines: Int = 3,
        font: UIFont = .preferredFont(forTextStyle: .footnote),
        lineSpacing: CGFloat = 4
    ) -> String {
        let cleaned = names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !cleaned.isEmpty, maxWidth > 0, maxLines > 0 else { return "" }
        let full = cleaned.joined(separator: "、")
        if lineCount(of: full, width: maxWidth, font: font, lineSpacing: lineSpacing) <= maxLines {
            return full
        }
        var best: String?
        for count in 1..<cleaned.count {
            let candidate = cleaned.prefix(count).joined(separator: "、") + overflowSuffix
            if lineCount(of: candidate, width: maxWidth, font: font, lineSpacing: lineSpacing) <= maxLines {
                best = candidate
            } else {
                break
            }
        }
        return best ?? (cleaned[0] + overflowSuffix)
    }

    static func fitForCurrentTrait(_ names: [String], maxLines: Int? = nil, maxWidth: CGFloat = defaultWidth) -> String {
        let traits = UITraitCollection.current
        let isAccessibility = traits.preferredContentSizeCategory.isAccessibilityCategory
        let font = UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: traits)
        let metrics = UIFontMetrics(forTextStyle: .footnote)
        let lineSpacing = metrics.scaledValue(for: 4, compatibleWith: traits)
        let resolvedLines = maxLines ?? (isAccessibility ? 2 : 3)
        return fit(
            names,
            maxWidth: maxWidth,
            maxLines: resolvedLines,
            font: font,
            lineSpacing: lineSpacing
        )
    }

    private static func lineCount(of text: String, width: CGFloat, font: UIFont, lineSpacing: CGFloat) -> Int {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        style.lineBreakMode = .byWordWrapping
        let contentStorage = NSTextContentStorage()
        contentStorage.attributedString = NSAttributedString(
            string: text,
            attributes: [.font: font, .paragraphStyle: style]
        )
        let layoutManager = NSTextLayoutManager()
        contentStorage.addTextLayoutManager(layoutManager)
        let container = NSTextContainer(size: CGSize(width: width, height: 10_000))
        container.lineFragmentPadding = 0
        container.lineBreakMode = .byWordWrapping
        layoutManager.textContainer = container
        var lines = 0
        layoutManager.enumerateTextLayoutFragments(
            from: layoutManager.documentRange.location,
            options: [.ensuresLayout]
        ) { fragment in
            lines += fragment.textLineFragments.count
            return true
        }
        return max(lines, 1)
    }
}

struct HomeHeroPlaceholderCardItem: Identifiable, Equatable {
    let id: String
    let eyebrow: String
    let title: String
    let subtitle: String
}

struct HomePlaceholderItem: Identifiable, Equatable {
    let id: String
    let title: String
    let subtitle: String
}

struct HomePlaceholderSection: Identifiable, Equatable {
    let id: String
    let title: String
    let items: [HomePlaceholderItem]
}

enum HomeHeroDeckItem: Identifiable, Equatable {
    case quickAction(HomeQuickActionItem)
    case coverCard(HomeFeaturedCoverCardItem)
    case similarArtists(HomeSimilarArtistsCardItem)
    case similarSongs(HomeSimilarSongsCardItem)
    case radarPlaylist(HomeRadarPlaylistCardItem)
    case placeholder(HomeHeroPlaceholderCardItem)

    var id: String {
        switch self {
        case .quickAction(let item): "quick:\(item.id.rawValue)"
        case .coverCard(let card): "cover:\(card.id)"
        case .similarArtists(let card): "similarArtists:\(card.id)"
        case .similarSongs(let card): "similarSongs:\(card.id)"
        case .radarPlaylist(let card): "radar:\(card.id)"
        case .placeholder(let card): "placeholder:\(card.id)"
        }
    }
}

@MainActor @Observable final class HomeHeroDeckModel {
    var items: [HomeHeroDeckItem] = []
    var memorySections: [String: HomeMemorySection] = [:]
    var placeholderSections: [String: HomePlaceholderSection] = [:]
    var feedSongsByID: [String: LibrarySongItem] = [:]
    var songMenuActions = SongMenuActions()
    var similarArtistStates: [String: HomeQuickActionState] = [:]
    var playSimilarSeed: (Int64, String) -> Void = { _, _ in }
    var playSimilarArtists: (String, [Int64], String) -> Void = { _, _, _ in }
    var playSimilarSongs: (String, [Int64], String) -> Void = { _, _, _ in }
}

struct NeoMusicHomeFeedView: View {
    let model: HomeContentModel
    let heroModel: HomeHeroDeckModel
    @Environment(\.openLibraryRoute) private var openRoute
    @State private var heroScrollID: String?
    @State private var quickActionSource: (() -> UIView?)?
    @State private var artworkSources = LibraryArtworkSources()

    private var displayedHeroItems: [HomeHeroDeckItem] {
        if !heroModel.items.isEmpty { return heroModel.items }
        return model.quickActions.map(HomeHeroDeckItem.quickAction)
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: HomeMetrics.sectionSpacing) {
                if model.isGuest {
                    HStack(spacing: 16) {
                        Text("登录，发现为你推荐的音乐").font(.subheadline).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        Button("登录", action: model.login).font(.subheadline.weight(.semibold))
                    }
                    .padding(.horizontal, HomeMetrics.margin)
                }
                if !displayedHeroItems.isEmpty {
                    ScrollView(.horizontal) {
                        LazyHStack(spacing: HomeMetrics.cardSpacing) {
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
                                    HomeFeaturedCoverHeroCard(
                                        card: card,
                                        similarState: model.quickActionStates[.similarSongs] ?? .idle,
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
                                case .placeholder(let card):
                                    HomeHeroPlaceholderHeroCard(card: card)
                                        .id(entry.id)
                                }
                            }
                        }
                        .scrollTargetLayout()
                    }
                    .contentMargins(.horizontal, HomeMetrics.margin, for: .scrollContent)
                    .scrollTargetBehavior(.viewAligned)
                    .scrollIndicators(.hidden)
                    .scrollClipDisabled()
                    .scrollPosition(id: $heroScrollID, anchor: .leading)
                    .onChange(of: displayedHeroItems.map(\.id), initial: true) { _, ids in
                        guard let firstID = ids.first else {
                            heroScrollID = nil
                            return
                        }
                        if heroScrollID == nil || !ids.contains(where: { $0 == heroScrollID }) {
                            heroScrollID = firstID
                        }
                    }
                    .accessibilityIdentifier("home.quick-actions")
                }
                ForEach(model.feedIssues.filter { $0.sectionID == nil }) { issue in
                    HomeFeedIssueRow(issue: issue) { await model.retryIssue(issue.id) }
                        .padding(.horizontal, HomeMetrics.margin)
                }
                ForEach(model.sections) { section in
                    if let memory = heroModel.memorySections[section.id] {
                        HomeMemoryPlaylistShelf(
                            section: memory,
                            ownerID: model.navigationOwnerID,
                            sources: artworkSources,
                            prepareNavigation: model.prepareNavigation
                        )
                    } else if let placeholder = heroModel.placeholderSections[section.id] {
                        HomePlaceholderShelf(section: placeholder)
                    } else {
                        let issue = model.feedIssues.first { $0.sectionID == section.id }
                        NeoMusicHomeContentShelf(
                            section: section,
                            issue: issue,
                            ownerID: model.navigationOwnerID,
                            sources: artworkSources,
                            feedSongsByID: heroModel.feedSongsByID,
                            prepareNavigation: model.prepareNavigation,
                            retry: { if let issue { await model.retryIssue(issue.id) } }
                        ) { item in
                            model.play(section.id, item.id)
                        }
                    }
                }
                if model.isLoading && model.sections.isEmpty {
                    ProgressView().frame(maxWidth: .infinity).padding()
                }
            }
            .padding(.top, 15)
            .padding(.bottom, 24)
        }
        .refreshable { await model.refresh() }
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
}

struct SimilarArtistCardPalette: Codable, Equatable, Sendable {
    let topRed: Double
    let topGreen: Double
    let topBlue: Double
    let bottomRed: Double
    let bottomGreen: Double
    let bottomBlue: Double

    static let neutralGraphite = SimilarArtistCardPalette(
        topRed: 0.15, topGreen: 0.16, topBlue: 0.19,
        bottomRed: 0.30, bottomGreen: 0.33, bottomBlue: 0.38
    )

    static let fallback = neutralGraphite

    var topColor: Color { Color(.sRGB, red: topRed, green: topGreen, blue: topBlue) }
    var bottomColor: Color { Color(.sRGB, red: bottomRed, green: bottomGreen, blue: bottomBlue) }

    var bottomUIColor: UIColor {
        UIColor(red: bottomRed, green: bottomGreen, blue: bottomBlue, alpha: 1)
    }

    var eyebrowColor: Color {
        CollectionPagePalette(background: bottomUIColor, isDark: true).secondaryColor
    }

    /// Reuses FrontAMCore's k-means artwork clustering and chroma-weighted accent selection,
    /// then maps the dominant hue into an Apple Music-style top-dark to bottom-vivid vertical ramp
    /// while capping bottom OKLab lightness so crisp white typography always remains legible.
    static func extract(from cgImage: CGImage) -> SimilarArtistCardPalette {
        autoreleasepool {
            let candidates = AlbumArtworkBackdrop.candidates(from: CIImage(cgImage: cgImage))
            return from(candidates: candidates)
        }
    }

    static func extract(fromFileURL url: URL) -> SimilarArtistCardPalette? {
        autoreleasepool {
            let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
                return nil
            }
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: 64
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary)
                    ?? CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                return nil
            }
            return extract(from: cgImage)
        }
    }

    static func from(candidates: [AlbumArtworkBackdrop.Candidate]) -> SimilarArtistCardPalette {
        let accents = candidates.filter { $0.weight >= 0.04 && $0.chroma >= 0.10 }
        let selected = accents.max { $0.weight * $0.chroma < $1.weight * $1.chroma }
            ?? candidates.max { $0.weight < $1.weight }
        guard let color = selected?.color else { return .fallback }

        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 0
        guard UIColor(red: color.red, green: color.green, blue: color.blue, alpha: 1)
            .getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha) else {
            return .fallback
        }

        if saturation < 0.14 {
            return .neutralGraphite
        }

        let vividSat = min(max(Double(saturation), 0.68), 0.96)
        let bottomB = solveLegibleBottomBrightness(hue: Double(hue), saturation: vividSat, maxOKLabL: 0.59)
        let topB = max(0.20, bottomB * 0.46)
        let topRGB = hsbToSRGB(hue: Double(hue), saturation: vividSat, brightness: topB)
        let bottomRGB = hsbToSRGB(hue: Double(hue), saturation: vividSat, brightness: bottomB)

        return SimilarArtistCardPalette(
            topRed: topRGB.r, topGreen: topRGB.g, topBlue: topRGB.b,
            bottomRed: bottomRGB.r, bottomGreen: bottomRGB.g, bottomBlue: bottomRGB.b
        )
    }

    private static func solveLegibleBottomBrightness(hue: Double, saturation: Double, maxOKLabL: Double) -> Double {
        let maxB = 0.94
        if okLabLightness(hue: hue, saturation: saturation, brightness: maxB) <= maxOKLabL {
            return maxB
        }
        var low = 0.42
        var high = maxB
        for _ in 0..<12 {
            let mid = (low + high) * 0.5
            if okLabLightness(hue: hue, saturation: saturation, brightness: mid) <= maxOKLabL {
                low = mid
            } else {
                high = mid
            }
        }
        return low
    }

    private static func okLabLightness(hue: Double, saturation: Double, brightness: Double) -> Double {
        let rgb = hsbToSRGB(hue: hue, saturation: saturation, brightness: brightness)
        let lr = ArtworkColorSpace.sRGBToLinear(rgb.r, power: pow)
        let lg = ArtworkColorSpace.sRGBToLinear(rgb.g, power: pow)
        let lb = ArtworkColorSpace.sRGBToLinear(rgb.b, power: pow)
        return ArtworkColorSpace.linearToOKLab(r: lr, g: lg, b: lb, cubeRoot: cbrt).l
    }

    private static func hsbToSRGB(hue: Double, saturation: Double, brightness: Double) -> (r: Double, g: Double, b: Double) {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(hue: hue, saturation: saturation, brightness: brightness, alpha: 1)
            .getRed(&r, green: &g, blue: &b, alpha: &a)
        return (Double(min(1, max(0, r))), Double(min(1, max(0, g))), Double(min(1, max(0, b))))
    }
}

@MainActor private enum SimilarArtistCardPaletteCache {
    private static var entries: [String: SimilarArtistCardPalette] = [:]
    private static var loadedFromDisk = false
    private static var inFlight: [String: Task<SimilarArtistCardPalette?, Never>] = [:]
    private static var persistTask: Task<Void, Never>?

    private static var storeURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("NeteaseHome", isDirectory: true)
            .appendingPathComponent("similar-artist-palettes.json", isDirectory: false)
    }

    private static func key(for url: URL) -> String {
        url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
    }

    private static func ensureLoaded() {
        guard !loadedFromDisk else { return }
        loadedFromDisk = true
        guard let url = storeURL,
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: SimilarArtistCardPalette].self, from: data) else {
            return
        }
        entries = decoded
    }

    static func cached(for url: URL) -> SimilarArtistCardPalette? {
        ensureLoaded()
        return entries[key(for: url)]
    }

    static func preheat(fileURL: URL) {
        ensureLoaded()
        let cacheKey = key(for: fileURL)
        guard entries[cacheKey] == nil, inFlight[cacheKey] == nil else { return }
        _ = startTask(for: fileURL, cacheKey: cacheKey)
    }

    static func resolve(fileURL: URL) async -> SimilarArtistCardPalette? {
        ensureLoaded()
        let cacheKey = key(for: fileURL)
        if let hit = entries[cacheKey] { return hit }
        let task = inFlight[cacheKey] ?? startTask(for: fileURL, cacheKey: cacheKey)
        return await task.value
    }

    private static func startTask(for fileURL: URL, cacheKey: String) -> Task<SimilarArtistCardPalette?, Never> {
        let task = Task<SimilarArtistCardPalette?, Never> {
            let extracted = await Task.detached(priority: .userInitiated) {
                SimilarArtistCardPalette.extract(fromFileURL: fileURL)
            }.value
            inFlight[cacheKey] = nil
            if let extracted {
                entries[cacheKey] = extracted
                schedulePersist()
            }
            return extracted
        }
        inFlight[cacheKey] = task
        return task
    }

    private static func schedulePersist() {
        guard let url = storeURL else { return }
        if entries.count > 64 {
            let excess = entries.count - 64
            for key in entries.keys.prefix(excess) {
                entries.removeValue(forKey: key)
            }
        }
        let snapshot = entries
        persistTask?.cancel()
        persistTask = Task.detached(priority: .utility) {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let data = try JSONEncoder().encode(snapshot)
                try data.write(to: url, options: .atomic)
            } catch {}
        }
    }
}

struct HomeSimilarArtistsHeroCard: View {
    let card: HomeSimilarArtistsCardItem
    let state: HomeQuickActionState
    let action: () -> Void
    @Environment(\.artworkLoadAction) private var loadArtwork
    @Environment(\.dynamicTypeSize) private var textSize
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
        Button(action: action) {
            VStack(alignment: .leading, spacing: 2) {
                Spacer(minLength: textSize.isAccessibilitySize ? HomeMetrics.heroHeight - DesignTokens.Spacing.heroCardInset : 0)
                Text(eyebrowText)
                    .font(.footnote)
                    .foregroundStyle(Color(.sRGB, white: 0.55, opacity: 1))
                    .blendMode(.plusLighter)
                    .lineLimit(textSize.isAccessibilitySize ? nil : 1)
                Text(card.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(textSize.isAccessibilitySize ? nil : 2)
            }
            .multilineTextAlignment(.leading)
            .padding(DesignTokens.Spacing.heroCardInset)
            .frame(width: HomeMetrics.heroWidth, alignment: .leading)
            .fixedSize(horizontal: false, vertical: textSize.isAccessibilitySize)
            .frame(minHeight: HomeMetrics.heroHeight, alignment: .bottomLeading)
            .background {
                ZStack(alignment: .topLeading) {
                    LinearGradient(
                        colors: [displayedPalette.topColor, displayedPalette.bottomColor],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    artistCluster
                }
            }
            .overlay(alignment: .topTrailing) {
                Text(verbatim: "NeoMusic")
                    .font(.system(size: 15, weight: .heavy)).tracking(-0.5)
                    .scaleEffect(x: 1.2, y: 1, anchor: .trailing)
                    .foregroundStyle(.white)
                    .padding(.top, 8).padding(.trailing, 11)
                    .accessibilityHidden(true)
            }
            .clipShape(.rect(cornerRadius: DesignTokens.Radius.heroCard))
            .background {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.heroCard)
                    .fill(Color(.systemBackground))
                    .shadow(color: .black.opacity(0.18), radius: 16, x: 0, y: 12)
            }
            .contentShape(.rect(cornerRadius: DesignTokens.Radius.heroCard))
        }
        .buttonStyle(HomePlaybackHeroButtonStyle())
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
        let portraits = Array(card.portraits.prefix(3))
        ZStack(alignment: .topLeading) {
            Color.clear
            if portraits.indices.contains(0) {
                portraitCircle(portraits[0], diameter: 142, index: 0)
                    .position(x: portraits.count == 1 ? HomeMetrics.heroWidth * 0.5 : 87, y: 86)
            }
            if portraits.indices.contains(1) {
                portraitCircle(portraits[1], diameter: 80, index: 1)
                    .position(x: 192, y: 140)
            }
            if portraits.indices.contains(2) {
                portraitCircle(portraits[2], diameter: 72, index: 2)
                    .position(x: 127, y: 191)
            }
        }
        .frame(width: HomeMetrics.heroWidth, height: HomeMetrics.heroHeight)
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
        if SimilarArtistCardPaletteCache.cached(for: url) != nil {
            return
        }
        guard let extracted = await SimilarArtistCardPaletteCache.resolve(fileURL: url),
              !Task.isCancelled else { return }
        resolvedPaletteURL = url
        resolvedPalette = extracted
    }
}

private struct HomePlaybackHeroButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.contentShape(.rect(cornerRadius: DesignTokens.Radius.heroCard))
    }
}

struct HomeSimilarSongsHeroCard: View {
    let card: HomeSimilarSongsCardItem
    let state: HomeQuickActionState
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var textSize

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
        Button(action: action) {
            VStack(alignment: .leading, spacing: 2) {
                Spacer(minLength: textSize.isAccessibilitySize ? HomeMetrics.heroHeight - DesignTokens.Spacing.heroCardInset : 0)
                Text(eyebrowText)
                    .font(.footnote)
                    .foregroundStyle(Color(.sRGB, white: 0.55, opacity: 1))
                    .blendMode(.plusLighter)
                    .lineLimit(textSize.isAccessibilitySize ? nil : 1)
                Text(card.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(textSize.isAccessibilitySize ? nil : 2)
            }
            .multilineTextAlignment(.leading)
            .padding(DesignTokens.Spacing.heroCardInset)
            .frame(width: HomeMetrics.heroWidth, alignment: .leading)
            .fixedSize(horizontal: false, vertical: textSize.isAccessibilitySize)
            .frame(minHeight: HomeMetrics.heroHeight, alignment: .bottomLeading)
            .background {
                HomeQuickActionArtwork(
                    item: HomeQuickActionItem(action: .similarSongs, artwork: card.artwork, subtitle: "")
                )
            }
            .overlay(alignment: .topTrailing) {
                Text(verbatim: "NeoMusic")
                    .font(.system(size: 15, weight: .heavy)).tracking(-0.5)
                    .scaleEffect(x: 1.2, y: 1, anchor: .trailing)
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.24), radius: 4, x: 0, y: 1)
                    .padding(.top, 8).padding(.trailing, 11)
                    .accessibilityHidden(true)
            }
            .clipShape(.rect(cornerRadius: DesignTokens.Radius.heroCard))
            .background {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.heroCard)
                    .fill(Color(.systemBackground))
                    .shadow(color: .black.opacity(0.18), radius: 16, x: 0, y: 12)
            }
            .contentShape(.rect(cornerRadius: DesignTokens.Radius.heroCard))
        }
        .buttonStyle(HomePlaybackHeroButtonStyle())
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
    @State private var coverVisible = false
    @ScaledMetric(relativeTo: .footnote) private var featuredCreditLineSpacing: CGFloat = 4

    private var fittedArtistCredits: String {
        let category = UIContentSizeCategory(textSize)
        let traits = UITraitCollection(preferredContentSizeCategory: category)
        let font = UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: traits)
        return HeroArtistCreditsFormatter.fit(
            card.artistNames,
            maxWidth: HeroArtistCreditsFormatter.defaultWidth,
            maxLines: textSize.isAccessibilitySize ? 2 : 3,
            font: font,
            lineSpacing: featuredCreditLineSpacing
        )
    }

    var body: some View {
        Button(action: openDetail) {
            Color.clear
                .frame(width: HomeMetrics.heroWidth, height: HomeMetrics.heroHeight)
                .overlay {
                    LibraryCardArtwork(
                        content: AnyView(cardSurface),
                        sources: sources,
                        sourceID: sourceID,
                        cornerRadius: DesignTokens.Radius.heroCard
                    )
                    .allowsHitTesting(false)
                }
                .contentShape(.rect(cornerRadius: DesignTokens.Radius.heroCard))
                .shadow(color: .black.opacity(0.18), radius: 16, x: 0, y: 12)
                .onScrollVisibilityChange(threshold: 0.01) { coverVisible = $0 }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(card.title)
        .accessibilityValue(fittedArtistCredits)
        .accessibilityHint("打开歌单详情")
        .accessibilityIdentifier("home.hero-radar.\(card.id)")
    }

    private var cardSurface: some View {
        let brand = card.theme.brandRGB.color
        let credits = fittedArtistCredits
        return VStack(alignment: .leading, spacing: 2) {
            Spacer(minLength: 0)
            Text(card.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(brand)
                .lineLimit(1)
            if !credits.isEmpty {
                Text(credits)
                    .font(.footnote)
                    .foregroundStyle(Color(.sRGB, white: 0.55, opacity: 1))
                    .blendMode(.plusLighter)
                    .lineSpacing(featuredCreditLineSpacing)
                    .lineLimit(textSize.isAccessibilitySize ? 2 : 3)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding([.leading, .bottom], DesignTokens.Spacing.heroCardInset)
        .padding(.trailing, 14)
        .frame(width: HomeMetrics.heroWidth, height: HomeMetrics.heroHeight, alignment: .bottomLeading)
        .background {
            RadarHeroWaveBackdrop(
                theme: card.theme,
                isActive: coverVisible && scenePhase == .active
            )
        }
        .overlay(alignment: .topTrailing) {
            Text(verbatim: "NeoMusic")
                .font(.system(size: 15, weight: .heavy)).tracking(-0.5)
                .scaleEffect(x: 1.2, y: 1, anchor: .trailing)
                .foregroundStyle(brand)
                .padding(.top, 8).padding(.trailing, 11)
                .accessibilityHidden(true)
        }
        .clipShape(.rect(cornerRadius: DesignTokens.Radius.heroCard))
        .contentShape(.rect(cornerRadius: DesignTokens.Radius.heroCard))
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
        .frame(width: HomeMetrics.heroWidth, alignment: .leading)
        .frame(minHeight: HomeMetrics.heroHeight, alignment: .bottomLeading)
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

private struct HomePlaceholderShelf: View {
    let section: HomePlaceholderSection
    @ScaledMetric(relativeTo: .title3) private var headingSize: CGFloat = 20

    var body: some View {
        VStack(alignment: .leading, spacing: HomeMetrics.headingSpacing) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(section.title)
                    .font(.system(size: headingSize, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("home.heading.\(section.id)")
                Text("占位样式")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color(.tertiarySystemFill), in: Capsule())
            }
            .padding(.horizontal, HomeMetrics.margin)

            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: HomeMetrics.cardSpacing) {
                    ForEach(section.items) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
                                .fill(Color(.secondarySystemBackground))
                                .frame(width: HomeMetrics.artworkSize, height: HomeMetrics.artworkSize)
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
                        .frame(width: HomeMetrics.artworkSize, alignment: .leading)
                        .accessibilityIdentifier("home.placeholder-item.\(item.id)")
                    }
                }
                .scrollTargetLayout()
            }
            .contentMargins(.horizontal, HomeMetrics.margin, for: .scrollContent)
            .scrollIndicators(.hidden)
            .accessibilityIdentifier("home.placeholder-shelf.\(section.id)")
        }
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
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var hasVisibleArtwork = false
    @ScaledMetric(relativeTo: .caption) private var eyebrowSize: CGFloat = 12
    @ScaledMetric(relativeTo: .footnote) private var subtitleSize: CGFloat = 13

    private var effectiveState: HomeQuickActionState {
        if case .playSimilar = card.action { return similarState }
        return .idle
    }

    private var isLoading: Bool { effectiveState == .loading }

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
        Button(action: activate) {
            captionContent
                .background {
                    LibraryCardArtwork(
                        content: AnyView(
                            HomeCoverFusionArtwork(artwork: card.artwork, onVisibleArtworkChange: { hasVisibleArtwork = $0 })
                                .id(sourceID)
                        ),
                        sources: sources,
                        sourceID: sourceID,
                        cornerRadius: DesignTokens.Radius.heroCard
                    )
                    .overlay {
                        if hasVisibleArtwork {
                            LinearGradient(
                                colors: [.clear, .black.opacity(0.54)],
                                startPoint: UnitPoint(x: 0.5, y: 0.52),
                                endPoint: .bottom
                            )
                        } else {
                            Color(.secondarySystemBackground)
                        }
                    }
                }
                .clipShape(.rect(cornerRadius: DesignTokens.Radius.heroCard))
                .overlay {
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.heroCard)
                        .strokeBorder(.white.opacity(hasVisibleArtwork ? 0.14 : 0.06), lineWidth: 0.75)
                }
                .background {
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.heroCard)
                        .fill(Color(.systemBackground))
                        .shadow(color: .black.opacity(0.18), radius: 16, x: 0, y: 12)
                }
                .contentShape(.rect(cornerRadius: DesignTokens.Radius.heroCard))
        }
        .buttonStyle(.plain)
        .disabled(isLoading)
        .accessibilityLabel("\(card.eyebrow)，\(card.title)")
        .accessibilityValue(card.subtitle)
        .accessibilityHint(accessibilityHintText)
        .accessibilityIdentifier("home.hero-cover.\(card.id)")
    }

    private var captionContent: some View {
        let textColor: Color = hasVisibleArtwork ? .white : .primary
        let eyebrowColor: Color = hasVisibleArtwork ? .white.opacity(0.78) : .secondary
        let secondaryColor: Color = hasVisibleArtwork ? .white.opacity(0.86) : .secondary

        return VStack(alignment: .leading, spacing: 4) {
            Spacer(minLength: textSize.isAccessibilitySize ? 90 : 0)
            if !card.eyebrow.isEmpty {
                Text(card.eyebrow)
                    .font(.system(size: eyebrowSize, weight: .medium))
                    .foregroundStyle(eyebrowColor)
                    .lineLimit(textSize.isAccessibilitySize ? nil : 1)
            }
            Text(card.title)
                .font(.title2.bold())
                .lineLimit(textSize.isAccessibilitySize ? nil : 2)
            switch effectiveState {
            case .idle:
                if !card.subtitle.isEmpty {
                    Text(card.subtitle)
                        .font(.system(size: subtitleSize))
                        .foregroundStyle(secondaryColor)
                        .lineLimit(textSize.isAccessibilitySize ? nil : 1)
                }
            case .loading:
                Text("正在准备播放")
                    .font(.system(size: subtitleSize))
                    .foregroundStyle(secondaryColor)
                    .lineLimit(textSize.isAccessibilitySize ? nil : 2)
            case .failed(let error):
                Text(error)
                    .font(.system(size: subtitleSize))
                    .lineLimit(textSize.isAccessibilitySize ? nil : 2)
                Text("轻点重试")
                    .font(.system(size: subtitleSize, weight: .semibold))
            }
        }
        .foregroundStyle(textColor)
        .multilineTextAlignment(.leading)
        .padding(DesignTokens.Spacing.heroCardInset)
        .frame(width: HomeMetrics.heroWidth, alignment: .leading)
        .frame(minHeight: HomeMetrics.heroHeight, alignment: .bottomLeading)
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

struct HomeCoverFusionArtwork: View {
    let artwork: Artwork
    var onVisibleArtworkChange: (Bool) -> Void = { _ in }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @Environment(\.artworkLoadAction) private var loadArtwork
    @State private var resolvedURL: URL?
    @State private var rendered: HomeHeroMirrorRenderer.Images?

    private var fileURL: URL? {
        if case .file(let url) = artwork { return url }
        if let resolvedURL { return resolvedURL }
        if let id = artwork.loadID { return loadArtwork.provider.resolvedURL(for: id) }
        return nil
    }

    private var hasVisibleArtwork: Bool {
        if rendered != nil { return true }
        if case .image = artwork { return true }
        if let url = fileURL, loadArtwork.provider.cached(url, pixels: 0) != nil { return true }
        return false
    }

    private static let fadeGradient = Gradient(stops: (0...48).map { index in
        let t = Double(index) / 48
        let v = pow(t, 2.8)
        let alpha = 1 - v * v * (3 - 2 * v)
        return .init(color: .white.opacity(alpha), location: 0.50 + 0.50 * t)
    })

    var body: some View {
        ZStack(alignment: .top) {
            if let rendered {
                ZStack(alignment: .top) {
                    Image(uiImage: rendered.extended)
                        .resizable()
                        .frame(width: HomeMetrics.heroWidth, height: HomeMetrics.heroHeight)
                        .blur(radius: 10, opaque: true)
                    Color.black.opacity(0.22)
                    Image(uiImage: rendered.cover)
                        .resizable()
                        .scaledToFill()
                        .frame(width: HomeMetrics.heroWidth, height: HomeMetrics.heroWidth)
                        .clipped()
                        .mask(LinearGradient(gradient: Self.fadeGradient, startPoint: .top, endPoint: .bottom))
                }
                .transition(.opacity)
            } else if case .image(let image) = artwork {
                ZStack(alignment: .top) {
                    image
                        .resizable()
                        .scaledToFill()
                        .frame(width: HomeMetrics.heroWidth, height: HomeMetrics.heroHeight)
                        .scaleEffect(1.12)
                        .blur(radius: 14, opaque: true)
                    Color.black.opacity(0.22)
                    image
                        .resizable()
                        .scaledToFill()
                        .frame(width: HomeMetrics.heroWidth, height: HomeMetrics.heroWidth)
                        .clipped()
                        .mask(LinearGradient(gradient: Self.fadeGradient, startPoint: .top, endPoint: .bottom))
                }
            } else if let url = fileURL, let instant = loadArtwork.provider.cached(url, pixels: 0) {
                ZStack(alignment: .top) {
                    Image(uiImage: instant)
                        .resizable()
                        .scaledToFill()
                        .frame(width: HomeMetrics.heroWidth, height: HomeMetrics.heroHeight)
                        .scaleEffect(1.12)
                        .blur(radius: 14, opaque: true)
                    Color.black.opacity(0.22)
                    Image(uiImage: instant)
                        .resizable()
                        .scaledToFill()
                        .frame(width: HomeMetrics.heroWidth, height: HomeMetrics.heroWidth)
                        .clipped()
                        .mask(LinearGradient(gradient: Self.fadeGradient, startPoint: .top, endPoint: .bottom))
                }
            } else {
                Color(.secondarySystemFill)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: rendered != nil)
        .frame(width: HomeMetrics.heroWidth, height: HomeMetrics.heroHeight)
        .clipped()
        .accessibilityHidden(true)
        .onChange(of: hasVisibleArtwork, initial: true) { _, visible in
            onVisibleArtworkChange(visible)
        }
        .task(id: artwork.loadID) {
            await loadArtwork.resolveDeferred(artwork.loadID) { url in
                if resolvedURL != url { resolvedURL = url }
            }
        }
        .task(id: fileURL) {
            guard let url = fileURL else { return }
            let pixels = FrontAMArtworkSize.pixelSize(HomeMetrics.heroWidth * displayScale)
            guard let image = await loadArtwork.provider.load(url, pixels: pixels), !Task.isCancelled else { return }
            guard let prepared = await HomeHeroMirrorRenderer.shared.prepare(image, key: url.absoluteString, scale: displayScale),
                  !Task.isCancelled else { return }
            rendered = prepared
        }
    }
}

private actor HomeHeroMirrorRenderer {
    struct Images: Sendable {
        let cover: UIImage
        let extended: UIImage
    }

    static let shared = HomeHeroMirrorRenderer()
    private let cache = NSCache<NSString, UIImage>()

    init() {
        cache.totalCostLimit = 18 * 1_024 * 1_024
    }

    func prepare(_ image: UIImage, key: String, scale: CGFloat) -> Images? {
        let cacheKey = "\(key):\(scale)" as NSString
        if let cached = cache.object(forKey: cacheKey) {
            return Images(cover: image, extended: cached)
        }
        guard !Task.isCancelled, let source = image.cgImage else { return nil }
        let bandHeight = max(1, CGFloat(source.height) * 0.09)
        let bandRect = CGRect(
            x: 0,
            y: max(0, CGFloat(source.height) - bandHeight),
            width: CGFloat(source.width),
            height: bandHeight
        )
        guard let band = source.cropping(to: bandRect) else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = max(1, min(scale, 2))
        format.opaque = true
        let extended = UIGraphicsImageRenderer(size: CGSize(width: 248, height: 330), format: format).image { renderer in
            image.draw(in: CGRect(x: 0, y: 0, width: 248, height: 248))
            let cg = renderer.cgContext
            cg.saveGState()
            cg.translateBy(x: 0, y: 330)
            cg.scaleBy(x: 1, y: -1)
            UIImage(cgImage: band).draw(in: CGRect(x: 0, y: 0, width: 248, height: 82))
            cg.restoreGState()
        }
        let cost = (extended.cgImage?.bytesPerRow ?? 992) * (extended.cgImage?.height ?? 330)
        cache.setObject(extended, forKey: cacheKey, cost: cost)
        return Images(cover: image, extended: extended)
    }
}

private struct NeoMusicHomeContentShelf: View {
    let section: HomeContentSection
    let issue: HomeFeedIssue?
    let ownerID: String?
    let sources: LibraryArtworkSources
    var feedSongsByID: [String: LibrarySongItem] = [:]
    let prepareNavigation: (LibraryNavigationPreview) -> Void
    let retry: () async -> Void
    let play: (HomeContentItem) -> Void
    @ScaledMetric(relativeTo: .title3) private var headingSize: CGFloat = 20

    private var songGroups: [[HomeContentItem]] {
        var groups: [[HomeContentItem]] = []
        for item in section.items {
            if let last = groups.last, last.count < 3, last.first?.groupID == item.groupID {
                groups[groups.count - 1].append(item)
            } else {
                groups.append([item])
            }
        }
        return groups
    }

    var body: some View {
        VStack(alignment: .leading, spacing: HomeMetrics.headingSpacing) {
            if !section.title.isEmpty {
                Text(section.title)
                    .font(.system(size: headingSize, weight: .bold))
                    .padding(.horizontal, HomeMetrics.margin)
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
                    .padding(.horizontal, HomeMetrics.margin)
            }
        }
    }

    private var scrollContent: some View {
        ScrollView(.horizontal) {
            LazyHStack(alignment: .top, spacing: HomeMetrics.cardSpacing) {
                if section.kind == .songs {
                    ForEach(songGroups, id: \.first!.id) { group in
                        VStack(spacing: 0) {
                            ForEach(group) { item in
                                let songKey = item.playbackSongID ?? item.id
                                NeoMusicHomeSongRow(
                                    item: item,
                                    resolvedSong: feedSongsByID[songKey],
                                    ownerID: ownerID,
                                    prepareNavigation: prepareNavigation
                                ) {
                                    play(item)
                                }
                                if item.id != group.last?.id {
                                    Divider().padding(.leading, DesignTokens.Spacing.rowDividerInset)
                                }
                            }
                        }
                        .containerRelativeFrame(.horizontal) { width, _ in
                            max(240, width - 28)
                        }
                    }
                } else {
                    ForEach(section.items) { item in
                        NeoMusicHomeCoverCard(
                            item: item,
                            large: section.kind == .hero,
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
        .contentMargins(.horizontal, HomeMetrics.margin, for: .scrollContent)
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
        if let resolvedSong { return resolvedSong }
        return LibrarySongItem(
            id: item.playbackSongID ?? item.id,
            title: item.title,
            artist: item.subtitle,
            album: "",
            albumArtist: item.subtitle,
            trackNumber: 0,
            artwork: item.artwork
        )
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
                        if !item.subtitle.isEmpty {
                            Text(song.unavailabilityReason ?? item.subtitle)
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
    let ownerID: String?
    let sources: LibraryArtworkSources
    let sourceID: String
    let prepareNavigation: (LibraryNavigationPreview) -> Void
    let play: () -> Void
    @Environment(\.openLibraryRoute) private var openRoute
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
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
                    LibraryCardArtwork(
                        content: AnyView(
                            ArtworkView(artwork: item.artwork, contentID: sourceID, cornerRadius: 0, showsBorder: false)
                                .environment(\.nativeArtworkSurfaceEnabled, false)
                        ),
                        sources: sources,
                        sourceID: sourceID,
                        cornerRadius: DesignTokens.Radius.card
                    )
                    .frame(width: HomeMetrics.artworkSize, height: HomeMetrics.artworkSize)
                    .clipShape(.rect(cornerRadius: DesignTokens.Radius.card))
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
                .frame(width: HomeMetrics.artworkSize, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(item.subtitle.isEmpty ? item.title : "\(item.title)，\(item.subtitle)")
            .accessibilityIdentifier("home.item.\(item.id)")
        }
    }
}

@MainActor struct HomeFeedPlaylistCovers {
    let session: UUID?
    private var cards: [Int64: [ArtworkResourceState<Artwork>]] = [:]
    private var remoteByPlaylist: [Int64: URL] = [:]
    private var playlistsByRemote: [URL: Set<Int64>] = [:]

    init(session: UUID?) { self.session = session }

    mutating func register(_ card: ArtworkResourceState<Artwork>, playlist: Int64, remote: URL?) {
        cards[playlist, default: []].append(card)
        setRemote(remote, for: playlist)
    }

    mutating func update(playlist: Int64, remote: URL?, session: UUID, cover: @autoclosure () -> Artwork) {
        guard self.session == session, let targets = cards[playlist] else { return }
        setRemote(remote, for: playlist)
        let replacement = cover()
        for card in targets { card.update(replacement) }
    }

    private mutating func setRemote(_ remote: URL?, for playlist: Int64) {
        guard remoteByPlaylist[playlist] != remote else { return }
        if let old = remoteByPlaylist[playlist] {
            playlistsByRemote[old]?.remove(playlist)
            if playlistsByRemote[old]?.isEmpty == true { playlistsByRemote[old] = nil }
        }
        remoteByPlaylist[playlist] = remote
        if let remote { playlistsByRemote[remote, default: []].insert(playlist) }
    }

    func publish(filesFor urls: Set<URL>, session: UUID, artwork: (URL) -> Artwork) {
        guard self.session == session else { return }
        for url in urls {
            guard let playlists = playlistsByRemote[url] else { continue }
            let cover = artwork(url)
            for playlist in playlists {
                for card in cards[playlist] ?? [] { card.update(cover) }
            }
        }
    }
}

@MainActor @Observable final class HomeMusicIntegration {
    static let featuredCards: [(action: HomeQuickAction, subtitle: String)] = [
        (.dailySongs, ""),
        (.heartMode, "播放心动推荐"),
        (.hotSongs, ""),
        (.privateRoaming, "开始漫游播放")
    ]

    let model = HomeContentModel()
    let heroDeckModel = HomeHeroDeckModel()
    let detailLibrary = PlaylistLibrary(playlists: [], folders: [])
    var showsLogin = false
    var openNowPlaying: () -> Void = {}
    private(set) var cachedSongs: [LibrarySongItem] = []
    private let account: NeteaseAccount
    private let container: AppContainer
    private let player: NowPlayingModel
    private var connected = false
    private var activeRoute: String?
    private var activePageID: UUID?
    private(set) var pending: Pending?
    private var playbackTask: Task<Void, Never>?
    private var playbackRevision = UUID()
    private var loaded: [String: (LibraryPlaylistItem, [NeteaseMusicSong])] = [:]
    @ObservationIgnored private var favoriteOwner: String?
    @ObservationIgnored private var publishedLikedIDs: Set<Int64> = []
    @ObservationIgnored private var publishedLikedAt: [Int64: Date] = [:]
    private var owner: String?
    private var effectiveOwnerID: Int64? { account.isLoggingOut ? nil : account.sessionOwnerID }
    private var authenticatedOwnerID: Int64? {
        guard !showsLogin, !account.isAuthenticating, account.validationState == .valid,
              let userID = effectiveOwnerID, owner == String(userID),
              account.home?.userID == userID, account.home?.isReady == true,
              account.music?.userID == userID else { return nil }
        return userID
    }
    private var pendingFeedPlayback: FeedPlaybackSelection?
    private(set) var pendingQuickAction: HomeQuickAction?
    private var pendingSimilarSeed: (songID: Int64, title: String)?
    @ObservationIgnored private var queueArtworkBindings: (revision: UInt64, songs: [String: [LibrarySongItem]])?
    private struct PlaybackArtworkDemand: Hashable {
        let entry: UUID
        let identity: String
        let isCurrent: Bool
    }
    @ObservationIgnored private var playbackArtworkDemands: Set<PlaybackArtworkDemand> = []
    @ObservationIgnored private var playbackArtworkTasks: [PlaybackArtworkDemand: Task<Void, Never>] = [:]
    @ObservationIgnored private var artworkSongs: [URL: [NeteaseMusicSong]] = [:]
    @ObservationIgnored private var feedPlaylistCovers = HomeFeedPlaylistCovers(session: nil)
    @ObservationIgnored private var feedArtwork: [URL: [ArtworkResourceState<Artwork>]] = [:]
    @ObservationIgnored private var heroPlaylistCovers = HomeFeedPlaylistCovers(session: nil)
    @ObservationIgnored private var heroArtwork: [URL: [ArtworkResourceState<Artwork>]] = [:]
    @ObservationIgnored private var retainedArtworkIDs: Set<String> = []
    @ObservationIgnored private var retainedArtworkSession: UUID?
    @ObservationIgnored private var cachedSongsPublishTask: Task<Void, Never>?
    @ObservationIgnored private var cachedSongsGeneration = 0
    private struct CatalogVersion: Equatable {
        let session: UUID?
        let revision: UInt64?
    }
    @ObservationIgnored private var projectedCatalog: CatalogVersion?
    @ObservationIgnored private var projectedLikedIDs: Set<Int64> = []
    @ObservationIgnored private var projectedLikedAt: [Int64: Date] = [:]
    @ObservationIgnored private var cachedSongIndices: [String: Int] = [:]
    @ObservationIgnored private var hasConnectedPublish = false
    @ObservationIgnored private let projectionCache = OnlineSongProjectionCache()
    private let artworkBatcher = ArtworkUpdateBatcher()
    @ObservationIgnored private var roamingFill: Task<Void, Never>?
    @ObservationIgnored private var roamingGeneration = UUID()
    @ObservationIgnored private var roamingAdvance = false
    @ObservationIgnored private var roamingPlaybackEnded = false
    private struct HeroStationSession {
        let key: String
        let sourceTitle: String
        let continuation: PlaybackQueueContinuation?
        var songs: [LibrarySongItem]
        var currentIndex: Int
    }
    @ObservationIgnored private var activeHeroStation: (key: String, queueGeneration: UInt64)?
    @ObservationIgnored private var heroStationSessions: [String: HeroStationSession] = [:]
    struct Pending {
        enum Selection {
            case collection(shuffled: Bool)
            case rows(songIDs: [Int64], selectedIndex: Int)
        }

        let route: String
        let pageID: UUID?
        let selection: Selection
    }
    struct FeedPlaybackSelection {
        let songs: [NeteaseMusicSong]
        let index: Int
        let title: String
        let givesFeedback: Bool
    }
    convenience init(account: NeteaseAccount, player: NowPlayingModel = AppContainer.shared.player) {
        self.init(account: account, container: .shared, player: player)
    }

    init(account: NeteaseAccount, container: AppContainer, player: NowPlayingModel? = nil) {
        self.account = account
        self.container = container
        self.player = player ?? container.player
    }
    func connect() {
        guard !connected else { return }
        connected = true
        model.login = { [weak self] in self?.showsLogin = true }
        model.refresh = { [weak self] in
            guard let self, let home = self.account.home, home.userID == self.effectiveOwnerID else { return }
            self.model.isLoading = true
            await home.refresh()
            self.model.isLoading = false
        }
        model.retryIssue = { [weak self] id in
            guard let self, let source = NeteaseHomeStore.RetrySource(rawValue: id),
                  let home = self.account.home, home.userID == self.effectiveOwnerID else { return }
            await home.retry(source)
        }
        model.play = { [weak self] section, item in self?.playFeed(section: section, item: item) }
        model.performQuickAction = { [weak self] action in self?.requestQuickAction(action) }
        model.prepareNavigation = { [weak self] in self?.prepareNavigation($0) }
        heroDeckModel.playSimilarSeed = { [weak self] seedID, seedTitle in
            self?.requestSimilarHeroPlayback(seedSongID: seedID, seedTitle: seedTitle)
        }
        heroDeckModel.playSimilarArtists = { [weak self] cardID, artistIDs, stationTitle in
            self?.requestSimilarArtistsPlayback(cardID: cardID, artistIDs: artistIDs, stationTitle: stationTitle)
        }
        heroDeckModel.playSimilarSongs = { [weak self] cardID, songIDs, stationTitle in
            self?.requestSimilarSongsPlayback(cardID: cardID, songIDs: songIDs, stationTitle: stationTitle)
        }
        player.recommendationOwner = { [weak self] song in
            guard let self, let home = account.home, let user = effectiveOwnerID,
                  self.owner == String(user), !account.isLoggingOut, home.userID == user, home.canRequestHeartRecommendations,
                  Self.currentOnlineSongID(song, owner: String(user)) != nil else { return nil }
            return String(user)
        }
        player.fetchRecommendations = { [weak self] song in
            guard let self, let home = account.home, let owner = player.recommendationOwner?(song),
                  let seed = Self.currentOnlineSongID(song, owner: owner) else { throw CancellationError() }
            let revision = home.sessionRevision
            let songs = try await home.heartRecommendations(seedID: seed)
            try Task.checkCancellation()
            guard account.home === home, revision == home.sessionRevision, player.recommendationOwner?(song) == owner else {
                throw CancellationError()
            }
            return songs.map(mapSong)
        }
        player.onRecommendationsQueued = { [weak self] in self?.publish() }
        player.onRecommendationUnavailable = { [weak container] in
            container?.toasts.show(.error("暂时无法获取心动推荐，请重试"))
        }
        player.replenishQueue = { [weak self] continuation, advance, ended in
            self?.replenishRoaming(continuation: continuation, shouldAdvance: advance, playbackEnded: ended)
        }
        player.onCollectionPlaybackStarted = { [playlistLibrary = container.playlistLibrary] reference in
            if reference.kind == .localPlaylist { playlistLibrary.markPlayed(reference.id) }
            if reference.kind == .onlinePlaylist, let owner = reference.ownerID {
                let id = reference.id.hasPrefix("netease-playlist:") ? reference.id : "netease-playlist:\(owner):\(reference.id)"
                playlistLibrary.markPlayed(id)
            }
        }
        account.home?.onChange = { [weak self] in self?.publish() }
        account.home?.onDetailChange = { [weak self] in self?.publishDetail($0) }
        account.home?.onArtworkChange = { [weak self] in self?.scheduleArtworkPublish($0) }
        detailLibrary.loadOnlinePlaylist = { [weak self] id in
            guard let self else { return }
            do {
                let retry = self.detailLibrary.onlineErrors[id] != nil
                try await self.load(id, loadMore: retry && self.detailLibrary.onlineHasMore.contains(id), force: retry)
            } catch {}
        }
        detailLibrary.loadMoreOnlinePlaylist = { [weak self] id in
            do { try await self?.load(id, loadMore: true) } catch {}
        }
        detailLibrary.completeOnlinePlaylist = { [weak self] id in
            guard let self else { return false }
            do { try await self.load(id, complete: true); return true } catch { return false }
        }
        detailLibrary.unsubscribeOnlinePlaylist = { [weak self] id in self?.changeCollection(id, subscribed: false) }
        heroDeckModel.songMenuActions = homeFeedSongActions()
        observe()
        observeCurrentSong()
        observePlaybackArtwork()
        observeRecent()
    }

    private func observePlaybackArtwork() {
        let demands: Set<PlaybackArtworkDemand> = withObservationTracking {
            guard !account.isLoggingOut, let userID = effectiveOwnerID,
                  let home = account.home, home.canRequestQueueArtwork,
                  home.userID == userID, player.hasCurrent else { return [] }
            let current = player.currentIndex
            let indices = [current] + [player.nextPlaybackIndex].compactMap { $0 }
            var seen = Set<String>()
            return Set(indices.compactMap { index in
                let entry = player.occurrences[index]
                let song = entry.song
                guard song.onlineOwnerID == String(userID), let identity = song.artwork.loadID,
                      seen.insert(identity).inserted else { return nil }
                return PlaybackArtworkDemand(entry: entry.id, identity: identity, isCurrent: index == current)
            })
        } onChange: { [weak self] in
            Task { @MainActor in self?.observePlaybackArtwork() }
        }
        for demand in demands.subtracting(playbackArtworkDemands) {
            let previous = PlaybackArtworkDemand(entry: demand.entry, identity: demand.identity, isCurrent: !demand.isCurrent)
            let pending = playbackArtworkTasks.removeValue(forKey: previous)
            playbackArtworkTasks[demand] = requestQueueArtwork(for: demand.identity, foreground: true, after: pending)
        }
        for demand in playbackArtworkDemands.subtracting(demands) {
            playbackArtworkTasks.removeValue(forKey: demand)?.cancel()
        }
        playbackArtworkDemands = demands
    }

    private func observe() {
        withObservationTracking {
            _ = account.home?.userID
            _ = account.isLoggingOut
            _ = account.isAuthenticating
            _ = account.validationState
            _ = account.music?.userID
            _ = account.music?.likedIDs
            _ = account.music?.likedAt
            _ = account.music?.playlists
            _ = account.music?.likedSongRevision
        } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
        publish()
        syncCollectedPlaylists()
        refreshOpenCollectionFavorites()
    }

    private func refreshOpenCollectionFavorites() {
        guard owner != nil, account.music?.userID.map(String.init) == owner else { return }
        let liked = account.music?.likedIDs ?? []
        let times = account.music?.likedAt ?? [:]
        let changed = publishedLikedIDs.symmetricDifference(liked).union(
            Set(publishedLikedAt.keys).union(times.keys).filter { publishedLikedAt[$0] != times[$0] })
        let ownerChanged = favoriteOwner != owner
        favoriteOwner = owner; publishedLikedIDs = liked; publishedLikedAt = times
        for (id, value) in loaded where ownerChanged || value.1.contains(where: { changed.contains($0.id) }) {
            updateDetail(id, item: value.0, songs: value.1)
        }
    }
    private func observeCurrentSong() {
        withObservationTracking {
            _ = player.current
            _ = player.currentIndex
            _ = player.queueRevision
            _ = player.queueGeneration
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeCurrentSong() }
        }
        syncActiveHeroStationProgress()
        if retainReferencedSongs() {
            publish()
        } else {
            publishQuickActions()
        }
    }

    @discardableResult
    private func retainReferencedSongs(adding songs: [NeteaseMusicSong] = []) -> Bool {
        guard let home = account.home, let owner, home.userID.map(String.init) == owner,
              effectiveOwnerID == home.userID else { return false }
        let references = ReferencedLibrarySongs.collect(player: player, playlists: container.playlistLibrary)
        let ids = Set(references.filter { $0.onlineOwnerID == owner }.compactMap(\.onlineSongID))
        return home.retainReferencedSongs(ids: ids.union(songs.map(\.id)), adding: songs)
    }
    private func observeRecent() {
        withObservationTracking {
            _ = container.playlistLibrary.playlists
            _ = container.songLibrary.songs
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeRecent() }
        }
        if retainReferencedSongs() { publish() }
        refreshRetainedArtwork()
        syncOpenCollectionStates()
    }
    static func playlistArtwork(id: Int64, home: NeteaseHomeStore?) -> Artwork {
        guard let home else { return .playlist }
        if let detail = home.cachedDetail(id: id),
           let remote = detail.displayArtworkURL(ownerID: home.userID),
           let file = home.cachedArtworkURL(remote: remote) { return .file(file) }
        return .deferred(id: DeferredArtworkKey(domain: .homePlaylist, session: home.sessionRevision, playlistID: id).rawValue, placeholder: .playlist)
    }

    private func artwork(_ remote: URL?, placeholder: ArtworkPlaceholder = .playlist,
                         cachedCovers: [URL: URL]? = nil) -> Artwork {
        guard let remote, let home = account.home else { return placeholder == .playlist ? .playlist : .missing }
        if let file = cachedCovers?[remote] ?? home.cachedArtworkURL(remote: remote) { return .file(file) }
        return .deferred(id: DeferredArtworkKey(domain: .home, session: home.sessionRevision, url: remote).rawValue, placeholder: placeholder)
    }
    func requestArtwork(for id: String) {
        guard let home = account.home, home.userID == effectiveOwnerID,
              let url = DeferredArtworkRoute.remote(id, session: home.sessionRevision, domain: .home) else { return }
        home.requestArtwork([url])
    }

    func requestQueueArtwork(for id: String, foreground: Bool,
                             after pending: Task<Void, Never>? = nil) -> Task<Void, Never>? {
        guard !account.isLoggingOut, let home = account.home,
              let userID = home.userID, userID == account.sessionOwnerID,
              let url = DeferredArtworkRoute.remote(id, session: home.sessionRevision, domain: .home) else { pending?.cancel(); return nil }
        return home.requestQueueArtwork(url, foreground: foreground, after: pending)
    }
    func resolveArtworkFile(for id: String, cachedOnly: Bool = false) async -> URL? {
        guard let home = account.home else { return nil }
        let revision = home.sessionRevision, owner = home.userID
        return await DeferredArtworkRoute.cachedFile(id, session: revision,
            isCurrent: { revision == home.sessionRevision && home.userID == owner && effectiveOwnerID == owner }) { key in
                switch key.domain {
                case .home:
                    guard let remote = key.remoteURL else { return nil }
                    return await home.cachedArtworkFile(remote)
                case .homePlaylist:
                    guard let number = key.playlistID else { return nil }
                    if cachedOnly {
                        let isChart = home.isChartPlaylist(id: number)
                        guard let detail = try? await home.restoreCachedDetail(id: number, publish: false),
                              let remote = detail.displayArtworkURL(ownerID: owner, isChart: isChart) else { return nil }
                        return await home.cachedArtworkFile(remote)
                    }
                    return try? await home.playlistArtworkFile(id: number)
                default:
                    return nil
                }
            }
    }
    private func publish() {
        let currentOwner = effectiveOwnerID.map(String.init)
        if owner != currentOwner {
            if player.continuation?.ownerID != currentOwner { player.stopAutomaticContinuation() }
            roamingGeneration = UUID()
            roamingFill?.cancel()
            roamingFill = nil
            roamingAdvance = false
            roamingPlaybackEnded = false
            activeHeroStation = nil
            heroStationSessions = [:]
            if owner != nil {
                cancelPendingNavigationActions()
            }
            model.quickActionRoute = nil
            model.quickActionPreview = nil
            model.isLoading = false
            queueArtworkBindings = nil
            owner = currentOwner
            for id in detailLibrary.playlists.map(\.id) where id.hasPrefix("home:") {
                var item = LibraryPlaylistItem(id: id, title: "播放列表", artwork: .playlist, sourceOwnerID: currentOwner)
                item.isReadOnlyContent = true
                detailLibrary.setExternalCollection(item: item, songs: [])
                detailLibrary.setPlaylistDetailReceived(false, for: id)
                detailLibrary.setOnlineHasMore(id, false)
            }
            loaded = [:]
            cachedSongs = []
            projectionCache.removeAll()
            projectedCatalog = nil
            cachedSongIndices.removeAll()
            artworkBatcher.cancel()
            cachedSongsPublishTask?.cancel()
            cachedSongsPublishTask = nil
            cachedSongsGeneration &+= 1
            if currentOwner == nil {
                cancelPendingPlayback()
                if account.validationState == .requiresLogin, let home = account.home, home.userID == nil {
                    let revision = home.sessionRevision
                    Task { [weak self] in
                        guard let self, self.effectiveOwnerID == nil, home.sessionRevision == revision else { return }
                        await home.refresh(force: false)
                    }
                }
            }
        }
        if model.navigationOwnerID != currentOwner { model.navigationOwnerID = currentOwner }
        updateLikedSongs()
        if player.isAutomaticContinuationEnabled {
            let lostPlaylist = account.home?.userID == account.music?.userID
                && account.home?.userID != nil && account.home?.canRequestHeartRecommendations == false
            if account.isLoggingOut || lostPlaylist { player.stopAutomaticContinuation() }
        }
        publishFeed()
        if container.playbackAccountID != currentOwner { container.playbackAccountID = currentOwner }
        resumePendingActions()
        if model.isGuest != (currentOwner == nil) { model.isGuest = currentOwner == nil }
        for (id, value) in loaded { updateDetail(id, item: value.0, songs: value.1) }
        retainReferencedSongs()
        let values = account.home?.userID == effectiveOwnerID ? account.home?.cachedSongs ?? [] : []
        let allowAsync = hasConnectedPublish && account.home?.userID != nil
        hasConnectedPublish = true
        syncCachedSongs(values, home: account.home?.userID == effectiveOwnerID ? account.home : nil, preferAsync: allowAsync)
        refreshRetainedArtwork(contentChanged: true)
    }

    private func resumePendingActions() {
        resumePendingPlayback()
        resumePendingQuickAction()
        if let pendingSimilar = pendingSimilarSeed, authenticatedOwnerID != nil {
            pendingSimilarSeed = nil
            if LibraryNetworkAccess.allowOnlineAction() {
                runSimilarHeroPlayback(seedSongID: pendingSimilar.songID, seedTitle: pendingSimilar.title)
            }
        }
        if let pendingFeedPlayback, let userID = authenticatedOwnerID {
            self.pendingFeedPlayback = nil
            player.requestPlay(pendingFeedPlayback.songs.map(mapSong), startingAt: pendingFeedPlayback.index,
                               from: pendingFeedPlayback.title, sourceOwnerID: String(userID), givesFeedback: pendingFeedPlayback.givesFeedback)
        }
    }

    private func radarTheme(for id: Int64, title: String? = nil, creator: String? = nil, category: NeteaseHomeCategory? = nil, home: NeteaseHomeStore? = nil) -> RadarPlaylistTheme? {
        let resolvedHome = home ?? account.home
        let resolvedCategory = category ?? resolvedHome?.officialPlaylistCategory(id: id)
        var genericFallback: RadarPlaylistTheme?

        if let detail = resolvedHome?.cachedDetail(id: id),
           let matched = RadarPlaylistTheme.match(title: detail.playlist.title, creator: detail.playlist.creator, category: resolvedCategory) {
            if matched != .genericRadar { return matched }
            genericFallback = matched
        }
        if let title, let matched = RadarPlaylistTheme.match(title: title, creator: creator ?? "", category: resolvedCategory) {
            if matched != .genericRadar { return matched }
            genericFallback = genericFallback ?? matched
        }
        if let blocks = resolvedHome?.displayFeedBlocks {
            for block in blocks {
                if let res = block.resources.first(where: { $0.numericID == id }) {
                    let sub = res.uiElement?.subTitle?.title ?? ""
                    if let matched = RadarPlaylistTheme.match(title: res.title, creator: sub, category: block.category ?? resolvedCategory) {
                        if matched != .genericRadar { return matched }
                        genericFallback = genericFallback ?? matched
                    }
                }
            }
        }
        if let heroCards = resolvedHome?.heroCards {
            for card in heroCards where card.kind == .playlist && Int64(card.resourceID) == id {
                if let matched = RadarPlaylistTheme.heroTheme(
                    playlistID: id,
                    cardTitle: card.title,
                    cardEyebrow: card.eyebrow,
                    detailTitle: resolvedHome?.cachedDetail(id: id)?.playlist.title,
                    detailCreator: resolvedHome?.cachedDetail(id: id)?.playlist.creator,
                    category: resolvedCategory
                ) {
                    if matched != .genericRadar { return matched }
                    genericFallback = genericFallback ?? matched
                }
            }
        }
        if id == RadarPlaylistTheme.primaryPrivateRadarID {
            return .privateRadar
        }
        return genericFallback
    }

    private func feedRadarDisplayTitle(for id: Int64, home: NeteaseHomeStore? = nil) -> String? {
        let resolvedHome = home ?? account.home
        guard let blocks = resolvedHome?.displayFeedBlocks else { return nil }
        for block in blocks where block.category == .radarPlaylists {
            if let res = block.resources.first(where: { $0.numericID == id }) {
                let clean = NeteasePlaylistTitle.display(res.title, creator: res.uiElement?.subTitle?.title ?? "", category: .radarPlaylists)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if clean.contains("雷达") { return clean }
            }
        }
        return nil
    }

    private func publishDetail(_ number: Int64) {
        guard let home = account.home, home.userID == effectiveOwnerID,
              owner == effectiveOwnerID.map(String.init),
              let detail = home.cachedDetail(id: number) else { return }
        if let radar = RadarPlaylistTheme.match(title: detail.playlist.title, creator: detail.playlist.creator, category: home.officialPlaylistCategory(id: number)) {
            feedPlaylistCovers.update(playlist: number, remote: nil,
                                      session: home.sessionRevision, cover: RadarPlaylistArtworkStore.cardArtwork(for: radar))
            heroPlaylistCovers.update(playlist: number, remote: nil,
                                      session: home.sessionRevision, cover: RadarPlaylistArtworkStore.cardArtwork(for: radar))
        } else {
            let resolvedRemote = home.resolvedPlaylistArtworkURL(id: number, detail: detail)
            feedPlaylistCovers.update(playlist: number, remote: resolvedRemote,
                                      session: home.sessionRevision, cover: artwork(resolvedRemote))
            heroPlaylistCovers.update(playlist: number, remote: resolvedRemote,
                                      session: home.sessionRevision, cover: artwork(resolvedRemote))
        }
        let route = "home:playlist:\(number)"
        if detailLibrary.playlist(route) != nil { applyDetail(detail, id: route, clearError: detail.hasInitialPage) }
        if number == home.hotChartID { publishQuickActions() }
        if home.memoryResource(id: number) != nil { publishFeed() }
        retainReferencedSongs()
        syncCachedSongs(home.cachedSongs, home: home, preferAsync: home.cachedSongs.count > 120)
        refreshRetainedArtwork(contentChanged: true)
    }

    private func syncCachedSongs(_ values: [NeteaseMusicSong], home: NeteaseHomeStore?, preferAsync: Bool) {
        let session = home?.sessionRevision
        let currentOwner = owner
        let likedIDs = account.music?.likedIDs ?? []
        let likedAt = account.music?.likedAt ?? [:]
        let version = CatalogVersion(session: session, revision: home?.songCatalogRevision)
        if projectedCatalog == version, preferAsync || cachedSongsPublishTask == nil {
            guard cachedSongsPublishTask == nil,
                  projectedLikedIDs != likedIDs || projectedLikedAt != likedAt else { return }
            commitCachedSongs(values, artworkByURL: artworkSongs, uniqueURLs: Array(artworkSongs.keys),
                              home: home, likedIDs: likedIDs, likedAt: likedAt)
            return
        }
        projectedCatalog = version
        if values.count > 120, preferAsync, let home, home.userID == effectiveOwnerID {
            cachedSongsPublishTask?.cancel()
            cachedSongsGeneration &+= 1
            let generation = cachedSongsGeneration
            cachedSongsPublishTask = Task { @MainActor [weak self] in
                guard let prepared = try? await OnlineSongProjector.groupArtworkInBackground(values) else { return }
                guard let self, !Task.isCancelled, self.cachedSongsGeneration == generation,
                      let currentHome = self.account.home, currentHome.sessionRevision == session,
                      currentHome.userID == self.effectiveOwnerID,
                      self.owner == currentOwner else { return }
                self.cachedSongsPublishTask = nil
                self.commitCachedSongs(values, artworkByURL: prepared.byURL,
                                       uniqueURLs: prepared.uniqueURLs, home: currentHome,
                                       likedIDs: self.account.music?.likedIDs ?? [],
                                       likedAt: self.account.music?.likedAt ?? [:])
            }
            return
        }
        cachedSongsPublishTask?.cancel()
        cachedSongsPublishTask = nil
        cachedSongsGeneration &+= 1
        let grouped = OnlineSongProjector.groupByArtworkURL(values)
        commitCachedSongs(values, artworkByURL: grouped.byURL, uniqueURLs: grouped.uniqueURLs,
                          home: home, likedIDs: likedIDs, likedAt: likedAt)
    }

    private func commitCachedSongs(_ values: [NeteaseMusicSong],
                                   artworkByURL: [URL: [NeteaseMusicSong]],
                                   uniqueURLs: [URL],
                                   home: NeteaseHomeStore?,
                                   likedIDs: Set<Int64>,
                                   likedAt: [Int64: Date]) {
        projectedLikedIDs = likedIDs
        projectedLikedAt = likedAt
        artworkSongs = artworkByURL
        let revision = home?.sessionRevision
        let cachedCovers: [URL: URL]
        if let home {
            var resolved: [URL: URL] = [:]
            resolved.reserveCapacity(uniqueURLs.count)
            for remote in uniqueURLs {
                if let file = home.cachedArtworkURL(remote: remote) { resolved[remote] = file }
            }
            cachedCovers = resolved
        } else {
            cachedCovers = [:]
        }
        var songs: [LibrarySongItem] = []
        songs.reserveCapacity(values.count)
        var liveIDs = Set<Int64>()
        liveIDs.reserveCapacity(values.count)
        for value in values {
            liveIDs.insert(value.id)
            let favorite = account.songFavorite(value.id, owner: owner.flatMap(Int64.init)) ?? .unliked
            let coverURL = value.artworkURL.flatMap { cachedCovers[$0] }
            let item = projectionCache.project(
                value,
                owner: owner,
                revision: revision,
                isFavorite: favorite.isFavorite,
                favoriteAddedAt: favorite.addedAt,
                cachedArtworkURL: coverURL
            ) {
                mapSong(value, cachedCovers: cachedCovers)
            }
            songs.append(item)
        }
        projectionCache.prune(keeping: liveIDs)
        if cachedSongs != songs {
            cachedSongs = songs
            cachedSongIndices = Dictionary(uniqueKeysWithValues: songs.indices.map { (songs[$0].id, $0) })
            container.songLibrary.replaceExternalSongs(songs)
        }
    }

    private func refreshRetainedArtwork(contentChanged: Bool = false) {
        guard let home = account.home, let owner, home.userID == effectiveOwnerID else {
            retainedArtworkIDs = []; retainedArtworkSession = nil
            return
        }
        let ids = Set(container.playlistLibrary.playlists.filter { $0.sourceOwnerID == owner }.map(\.id))
        guard contentChanged || retainedArtworkSession != home.sessionRevision || retainedArtworkIDs != ids else { return }
        retainedArtworkIDs = ids
        retainedArtworkSession = home.sessionRevision
        Self.updateRetainedArtwork(in: container.playlistLibrary, home: home, owner: owner)
    }

    private func scheduleArtworkPublish(_ urls: Set<URL>) {
        guard let home = account.home, home.userID == effectiveOwnerID else { return }
        let session = home.sessionRevision
        artworkBatcher.enqueue(urls, session: session,
            isCurrent: { [weak self] in self?.account.home === home && home.sessionRevision == session },
            publish: { [weak self] in self?.publishArtwork($0) })
    }

    private func publishArtwork(_ urls: Set<URL>) {
        guard let home = account.home, home.userID == effectiveOwnerID,
              owner == effectiveOwnerID.map(String.init) else { return }
        var songs: [String: LibrarySongItem] = [:]
        for remote in urls {
            for value in artworkSongs[remote] ?? [] {
                let item = makeSong(value)
                songs[item.id] = item
            }
        }
        var covers: [String: Artwork] = [:]
        for (id, value) in loaded {
            if id.hasPrefix("home:playlist:"), let number = Int64(id.split(separator: ":").last ?? ""),
               let detail = home.cachedDetail(id: number),
               RadarPlaylistTheme.match(title: detail.playlist.title, creator: detail.playlist.creator, category: home.officialPlaylistCategory(id: number)) == nil,
               let remote = detail.displayArtworkURL(ownerID: home.userID, isChart: home.isChartPlaylist(id: number, playlist: detail.playlist)), urls.contains(remote) {
                let cover = artwork(remote)
                if value.0.artwork != cover { loaded[id]?.0.artwork = cover; covers[id] = cover }
            }
            if id.hasPrefix("home:daily:") || id.hasPrefix("home:style-daily:"), let remote = value.1.first?.artworkURL, urls.contains(remote) {
                let cover = artwork(remote)
                if value.0.artwork != cover { loaded[id]?.0.artwork = cover; covers[id] = cover }
            }
            for value in value.1 where value.artworkURL.map(urls.contains) == true {
                let item = makeSong(value)
                songs[item.id] = item
            }
        }
        if queueArtworkBindings?.revision != player.queueRevision {
            var bindings: [String: [LibrarySongItem]] = [:]
            for entry in player.occurrences {
                if let id = entry.song.artwork.loadID { bindings[id, default: []].append(entry.song) }
            }
            queueArtworkBindings = (player.queueRevision, bindings)
        }
        for remote in urls {
            let id = DeferredArtworkKey(domain: .home, session: home.sessionRevision, url: remote).rawValue
            guard let matches = queueArtworkBindings?.songs[id],
                  let file = home.cachedArtworkURL(remote: remote) else { continue }
            for queued in matches where queued.onlineOwnerID == owner && queued.artwork.loadID == id {
                var replacement = queued
                replacement.artwork = .file(file)
                replacement.artworkURL = file
                songs[queued.id] = replacement
            }
        }
        player.updateArtwork(songs)
        feedPlaylistCovers.publish(filesFor: urls, session: home.sessionRevision) { self.artwork($0) }
        heroPlaylistCovers.publish(filesFor: urls, session: home.sessionRevision) { self.artwork($0) }
        for url in urls {
            for resource in feedArtwork[url] ?? [] { resource.update(artwork(url)) }
            for resource in heroArtwork[url] ?? [] { resource.update(artwork(url)) }
        }
        for item in model.quickActions {
            let action = NeteaseHomeQuickAction(rawValue: item.action.rawValue)!
            if let url = home.quickActionArtwork(action), urls.contains(url) {
                item.$artwork.update(artwork(url))
            }
        }
        for entry in heroDeckModel.items {
            switch entry {
            case .quickAction(let item):
                let action = NeteaseHomeQuickAction(rawValue: item.action.rawValue)!
                if let url = home.quickActionArtwork(action), urls.contains(url) {
                    item.$artwork.update(artwork(url))
                }
            case .similarArtists(let card):
                if case .file(let fileURL) = card.portraits.first?.artwork {
                    SimilarArtistCardPaletteCache.preheat(fileURL: fileURL)
                }
            case .coverCard, .similarSongs, .radarPlaylist, .placeholder:
                break
            }
        }
        detailLibrary.updateArtwork(songs: songs, playlists: covers)
        if let owner {
            Self.updateRetainedArtwork(in: container.playlistLibrary, home: home, owner: owner, urls: urls, songs: songs)
        }
        for (id, replacement) in songs {
            if let index = cachedSongIndices[id] { cachedSongs[index].publishArtwork(from: replacement) }
            if let feedSong = heroDeckModel.feedSongsByID[id] {
                feedSong.publishArtwork(from: replacement)
                heroDeckModel.feedSongsByID[id] = container.resolvingFavorite(feedSong)
            }
        }
        container.songLibrary.updateOnlineArtwork(songs, source: "home")
    }
    static func updateRetainedArtwork(in library: PlaylistLibrary, home: NeteaseHomeStore, owner: String,
                                      urls: Set<URL>? = nil, songs: [String: LibrarySongItem] = [:]) {
        guard home.userID.map(String.init) == owner else { return }
        let prefix = "netease-playlist:\(owner):"
        var covers: [String: Artwork] = [:]
        var songImages = songs
        for item in library.playlists where item.sourceOwnerID == owner && item.id.hasPrefix(prefix) {
            guard let number = Int64(item.id.dropFirst(prefix.count)), let detail = home.cachedDetail(id: number) else { continue }
            let isChart = home.isChartPlaylist(id: number, playlist: detail.playlist)
            let playlistMatches = detail.displayArtworkURL(ownerID: home.userID, isChart: isChart).map { urls?.contains($0) != false } == true
            let songMatches = detail.songs.contains { $0.artworkURL.map { urls?.contains($0) != false } == true }
            guard playlistMatches || songMatches else { continue }
            if let radar = RadarPlaylistTheme.match(title: detail.playlist.title, creator: detail.playlist.creator, category: home.officialPlaylistCategory(id: number)) {
                covers[item.id] = RadarPlaylistArtworkStore.cardArtwork(for: radar)
            } else if let remote = detail.displayArtworkURL(ownerID: home.userID, isChart: isChart), urls?.contains(remote) != false {
                if let file = home.cachedArtworkURL(remote: remote) { covers[item.id] = .file(file) }
                else if urls?.contains(remote) == true {
                    covers[item.id] = .deferred(id: "home:\(home.sessionRevision.uuidString):\(remote.absoluteString)", placeholder: .playlist)
                }
            }
            let current = Dictionary(library.songs(in: item.id).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for value in detail.songs {
                guard let remote = value.artworkURL, urls?.contains(remote) != false,
                      var song = current["netease:\(owner):\(value.id)"] else { continue }
                let file = home.cachedArtworkURL(remote: remote)
                guard file != nil || urls?.contains(remote) == true else { continue }
                song.artwork = file.map(Artwork.file) ?? .deferred(id: "home:\(home.sessionRevision.uuidString):\(remote.absoluteString)", placeholder: .missing)
                song.artworkURL = file
                song.artworkData = nil; song.artworkBackdrop = nil
                songImages[song.id] = song
            }
        }
        if !songImages.isEmpty || !covers.isEmpty {
            library.updateArtwork(songs: songImages, playlists: covers)
        }
    }

    private func feedPlaylistArtwork(id: Int64, fallback: URL?, home: NeteaseHomeStore?) -> Artwork {
        if let home {
            if let remote = home.resolvedPlaylistArtworkURL(id: id, fallback: fallback) {
                return artwork(remote)
            }
            if home.isChartPlaylist(id: id) {
                return .playlist
            }
        } else if let fallback {
            return artwork(fallback)
        }
        return Self.playlistArtwork(id: id, home: home)
    }

    private func publishFeed() {
        let home = account.home
        let matches = home?.userID == effectiveOwnerID
        let displayBlocks = home?.displayFeedBlocks ?? []
        let displayFeed = home != nil ? NeteaseHomeFeed(blocks: displayBlocks, hasMore: nil, cursor: nil) : nil
        let issues = matches ? Self.feedIssues(home) : []
        let sections = Self.feedSections(matches ? displayFeed : nil, issues: issues, ownerID: owner,
            playlistCreator: { home?.cachedDetail(id: $0)?.playlist.creator },
            playlistDetail: { home?.cachedDetail(id: $0) },
            artwork: { self.artwork($0) }, playlistArtwork: { self.feedPlaylistArtwork(id: $0, fallback: $1, home: home) })
        let session = matches ? home?.sessionRevision : nil
        if feedPlaylistCovers.session != session || model.sections != sections { model.sections = sections }
        feedPlaylistCovers = HomeFeedPlaylistCovers(session: session)
        feedArtwork = [:]
        var nextPlaceholders: [String: HomePlaceholderSection] = [:]
        var nextMemories: [String: HomeMemorySection] = [:]
        var nextFeedSongs: [String: LibrarySongItem] = [:]
        for block in displayBlocks {
            for resource in block.resources where resource.resourceType?.lowercased() == "song" {
                guard let song = resource.song, !song.title.isEmpty else { continue }
                let mapped = container.resolvingFavorite(makeSong(song))
                nextFeedSongs[mapped.id] = mapped
            }
        }
        if matches, let home {
            var usedSectionIDs = Set<String>()
            var blockIDMap: [(NeteaseHomeFeed.Block, String)] = []
            for block in displayBlocks {
                guard let shelfKind = block.shelfKind, !block.title.isEmpty else { continue }
                let uniqueID = Self.uniqueSectionID(base: block.id, used: &usedSectionIDs)
                blockIDMap.append((block, uniqueID))
                if block.blockCode == NeteaseMemoryPlaylist.blockCode {
                    var seenIDs = Set<Int64>()
                    let memoryItems: [HomeMemoryCardItem] = block.resources.compactMap { res in
                        guard ["list", "playlist"].contains(res.resourceType?.lowercased() ?? ""),
                              let id = res.numericID, id > 0, seenIDs.insert(id).inserted else { return nil }
                        let cached = home.cachedDetail(id: id)
                        let descriptor = NeteaseMemoryPlaylist.parseDescriptor(
                            rawTitle: cached?.playlist.title ?? res.title,
                            creator: cached?.playlist.creator ?? "",
                            blockCode: block.blockCode,
                            meta: res.memoryMeta,
                            description: cached?.playlist.description,
                            updateFrequency: cached?.playlist.updateFrequency,
                            artistsFallback: home.memoryArtistNames(playlistID: id)
                        ) ?? NeteaseMemoryPlaylist.Descriptor(
                            period: .footprint,
                            title: res.title,
                            eyebrow: NeteaseMemoryPlaylist.defaultEyebrow,
                            artistsText: res.uiElement?.subTitle?.title ?? "",
                            byline: NeteaseMemoryPlaylist.creatorName,
                            updateCaption: nil
                        )
                        let remote = cached?.playlist.artworkURL ?? res.artworkURL
                        let item = HomeMemoryCardItem(
                            id: res.id,
                            playlistID: id,
                            descriptor: descriptor,
                            artwork: feedPlaylistArtwork(id: id, fallback: remote, home: home),
                            route: .playlist("home:playlist:\(id)")
                        )
                        feedPlaylistCovers.register(item.$artwork, playlist: id, remote: remote)
                        return item
                    }
                    if !memoryItems.isEmpty {
                        nextMemories[uniqueID] = HomeMemorySection(
                            id: uniqueID,
                            title: block.title,
                            items: memoryItems
                        )
                    }
                } else if shelfKind == .placeholder {
                    let placeholderItems = block.resources.filter(\.isDisplayable).map { res in
                        HomePlaceholderItem(
                            id: res.id,
                            title: NeteaseBrandText.display(res.title),
                            subtitle: NeteaseBrandText.display(res.uiElement?.subTitle?.title ?? "")
                        )
                    }
                    if !placeholderItems.isEmpty {
                        nextPlaceholders[uniqueID] = HomePlaceholderSection(
                            id: uniqueID,
                            title: NeteaseBrandText.display(block.title),
                            items: placeholderItems
                        )
                    }
                }
            }
            let sectionsByID = Dictionary(model.sections.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for (block, sectionID) in blockIDMap {
                guard block.blockCode != NeteaseMemoryPlaylist.blockCode,
                      let section = sectionsByID[sectionID] else { continue }
                let itemsByID = Dictionary(section.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                for resource in block.resources {
                    guard let item = itemsByID[resource.id] else { continue }
                    if case .navigate(.playlist) = item.action, let id = resource.numericID {
                        let creator = home.cachedDetail(id: id)?.playlist.creator ?? resource.uiElement?.subTitle?.title ?? ""
                        if RadarPlaylistTheme.match(title: resource.title, creator: creator, category: block.category) == nil {
                            let remote = home.resolvedPlaylistArtworkURL(
                                id: id,
                                fallback: resource.artworkURL,
                                isRecommendRankFallback: block.blockCode == "PAGE_RECOMMEND_RANK"
                            )
                            feedPlaylistCovers.register(item.$artwork, playlist: id, remote: remote)
                        }
                    } else if let remote = resource.artworkURL {
                        feedArtwork[remote, default: []].append(item.$artwork)
                    }
                }
            }
        }
        if heroDeckModel.memorySections != nextMemories {
            heroDeckModel.memorySections = nextMemories
        }
        if heroDeckModel.placeholderSections != nextPlaceholders {
            heroDeckModel.placeholderSections = nextPlaceholders
        }
        if heroDeckModel.feedSongsByID != nextFeedSongs {
            heroDeckModel.feedSongsByID = nextFeedSongs
        }
        if model.feedIssues != issues { model.feedIssues = issues }
        publishQuickActions()
    }

    static func feedIssues(_ home: NeteaseHomeStore?) -> [HomeFeedIssue] {
        guard let home, let message = home.feedError else { return [] }
        return [
            HomeFeedIssue(
                id: NeteaseHomeStore.RetrySource.feed.rawValue,
                title: "推荐内容",
                message: message,
                sectionID: nil,
                isRetrying: home.refreshingSources.contains(.feed)
            )
        ]
    }

    private static func uniqueSectionID(base: String, used: inout Set<String>) -> String {
        if used.insert(base).inserted { return base }
        var suffix = 2
        while !used.insert("\(base)#\(suffix)").inserted { suffix += 1 }
        return "\(base)#\(suffix)"
    }

    static func feedSections(_ feed: NeteaseHomeFeed?, issues: [HomeFeedIssue] = [], ownerID: String? = nil,
                             playlistCreator: (Int64) -> String? = { _ in nil },
                             playlistDetail: (Int64) -> NeteasePlaylistDetail? = { _ in nil },
                             artwork: (URL?) -> Artwork, playlistArtwork: ((Int64, URL?) -> Artwork)? = nil) -> [HomeContentSection] {
        var usedSectionIDs = Set<String>()
        let expandedBlocks = (feed?.blocks ?? []).flatMap(\.expandedMusicBlocks)
        var radarPlaylistIDs: Set<Int64> = [RadarPlaylistTheme.primaryPrivateRadarID]
        for block in expandedBlocks where block.category == .radarPlaylists {
            for resource in block.resources {
                if let id = resource.numericID, id > 0 { radarPlaylistIDs.insert(id) }
            }
        }
        let sections: [HomeContentSection] = expandedBlocks.compactMap { block in
            guard let shelfKind = block.shelfKind, !block.title.isEmpty else { return nil }
            let sectionID = uniqueSectionID(base: block.id, used: &usedSectionIDs)
            let category = block.category
            var seen = Set<String>()

            if shelfKind == .placeholder {
                guard block.resources.contains(where: \.isDisplayable) else { return nil }
                return .init(id: sectionID, title: NeteaseBrandText.display(block.title), kind: .covers, items: [])
            }

            if shelfKind == .songs {
                let creatives = block.creatives ?? []
                let hasMultiSongCreatives = creatives.contains { creative in
                    (creative.resources ?? []).filter { $0.isSupportedMusicResource && $0.resourceType?.lowercased() == "song" && $0.song != nil }.count > 1
                }
                let items: [HomeContentItem] = creatives.flatMap { creative in
                    let resources = creative.resources ?? []
                    let group = hasMultiSongCreatives
                        ? (creative.creativeId ?? resources.first?.id)
                        : sectionID
                    return resources.compactMap { resource -> HomeContentItem? in
                        guard resource.isSupportedMusicResource, !seen.contains(resource.id),
                              resource.resourceType?.lowercased() == "song",
                              let song = resource.song, !song.title.isEmpty else { return nil }
                        seen.insert(resource.id)
                        return .init(
                            id: resource.id,
                            title: song.title,
                            subtitle: song.artist,
                            artwork: artwork(resource.artworkURL),
                            groupID: group,
                            playbackSongID: Self.playbackSongID(song.id, ownerID: ownerID),
                            action: .playSong
                        )
                    }
                }
                guard !items.isEmpty else { return nil }
                return .init(id: sectionID, title: NeteaseBrandText.display(block.title), kind: .songs, items: items)
            }

            let items: [HomeContentItem] = (block.creatives ?? []).flatMap { creative in
                let resources = creative.resources ?? []
                let group = creative.creativeId ?? resources.first?.id
                return resources.compactMap { resource -> HomeContentItem? in
                    guard resource.isSupportedMusicResource, !seen.contains(resource.id),
                          let id = resource.numericID, !resource.title.isEmpty else { return nil }
                    switch resource.resourceType?.lowercased() {
                    case "album":
                        seen.insert(resource.id)
                        return .init(
                            id: resource.id,
                            title: resource.title,
                            subtitle: NeteaseBrandText.display(resource.uiElement?.subTitle?.title ?? ""),
                            artwork: artwork(resource.artworkURL),
                            action: .navigate(.album("catalog:album:\(id)"))
                        )
                    case "artist":
                        seen.insert(resource.id)
                        return .init(
                            id: resource.id,
                            title: resource.title,
                            subtitle: NeteaseBrandText.display(resource.uiElement?.subTitle?.title ?? ""),
                            artwork: artwork(resource.artworkURL),
                            action: .navigate(.artist("catalog:artist:\(id)"))
                        )
                    case "list", "playlist":
                        let creator = playlistCreator(id) ?? resource.uiElement?.subTitle?.title ?? ""
                        if category != .radarPlaylists,
                           radarPlaylistIDs.contains(id) || RadarPlaylistTheme.match(title: resource.title, creator: creator, category: nil) != nil {
                            return nil
                        }
                        seen.insert(resource.id)
                        if block.blockCode == NeteaseMemoryPlaylist.blockCode {
                            let cached = playlistDetail(id)
                            let artistsFallback = cached.map { NeteaseHomeStore.uniqueArtistNames(from: $0.songs, maxSongs: 20, maxNames: 6) } ?? []
                            let descriptor = NeteaseMemoryPlaylist.parseDescriptor(
                                rawTitle: cached?.playlist.title ?? resource.title,
                                creator: cached?.playlist.creator ?? creator,
                                blockCode: block.blockCode,
                                meta: resource.memoryMeta,
                                description: cached?.playlist.description,
                                updateFrequency: cached?.playlist.updateFrequency,
                                artistsFallback: artistsFallback
                            )
                            let cover = playlistArtwork?(id, cached?.playlist.artworkURL ?? resource.artworkURL)
                                ?? artwork(cached?.playlist.artworkURL ?? resource.artworkURL)
                            return .init(
                                id: resource.id,
                                title: descriptor?.title ?? resource.title,
                                subtitle: descriptor?.artistsText ?? "",
                                artwork: cover,
                                action: .navigate(.playlist("home:playlist:\(id)"))
                            )
                        }
                        let title = NeteasePlaylistTitle.display(resource.title, creator: creator, category: category)
                        let cover = RadarPlaylistTheme.match(title: resource.title, creator: creator, category: category)
                            .map(RadarPlaylistArtworkStore.cardArtwork(for:))
                            ?? playlistArtwork?(id, resource.artworkURL)
                            ?? artwork(resource.artworkURL)
                        return .init(
                            id: resource.id,
                            title: title,
                            subtitle: "",
                            artwork: cover,
                            action: .navigate(.playlist("home:playlist:\(id)"))
                        )
                    case "song":
                        guard let song = resource.song else { return nil }
                        seen.insert(resource.id)
                        return .init(
                            id: resource.id,
                            title: song.title,
                            subtitle: song.artist,
                            artwork: artwork(resource.artworkURL),
                            groupID: group,
                            playbackSongID: Self.playbackSongID(song.id, ownerID: ownerID),
                            action: .playSong
                        )
                    default:
                        return nil
                    }
                }
            }
            guard !items.isEmpty else { return nil }
            return .init(id: sectionID, title: NeteaseBrandText.display(block.title), kind: .covers, items: items)
        }
        return sections
    }

    static func feedPlayback(_ feed: NeteaseHomeFeed?, section: String, item: String) -> FeedPlaybackSelection? {
        var usedSectionIDs = Set<String>()
        let expandedBlocks = (feed?.blocks ?? []).flatMap(\.expandedMusicBlocks)
        var matchedBlock: NeteaseHomeFeed.Block?
        for block in expandedBlocks where block.shelfKind != nil && !block.title.isEmpty {
            let uniqueID = uniqueSectionID(base: block.id, used: &usedSectionIDs)
            if uniqueID == section || block.id == section {
                matchedBlock = block
                break
            }
        }
        guard let block = matchedBlock,
              let group = block.creatives?.first(where: { ($0.resources ?? []).contains { $0.id == item } }),
              let target = group.resources?.first(where: { $0.id == item })?.song else { return nil }

        let creatives = block.creatives ?? []
        let hasMultiSongCreatives = creatives.contains { creative in
            (creative.resources ?? []).filter { $0.isSupportedMusicResource && $0.resourceType?.lowercased() == "song" && $0.song != nil }.count > 1
        }
        let candidateResources = hasMultiSongCreatives
            ? (group.resources ?? [])
            : creatives.flatMap { $0.resources ?? [] }

        var seen = Set<Int64>()
        let songs = candidateResources
            .filter(\.isSupportedMusicResource)
            .compactMap(\.song)
            .filter { seen.insert($0.id).inserted }
        guard let index = songs.firstIndex(where: { $0.id == target.id }) else { return nil }
        return FeedPlaybackSelection(
            songs: songs,
            index: index,
            title: block.title,
            givesFeedback: block.category == .newSongs
        )
    }

    private func playFeed(section: String, item: String) {
        guard let home = account.home, home.userID == effectiveOwnerID else { return }
        let feed = NeteaseHomeFeed(blocks: home.displayFeedBlocks, hasMore: nil, cursor: nil)
        guard let selection = Self.feedPlayback(feed, section: section, item: item) else { return }
        cancelPendingPlayback()
        pendingQuickAction = nil
        pendingSimilarSeed = nil
        if LibraryNetworkAccess.isOffline, owner == nil {
            let localSongs = selection.songs.compactMap { value in
                container.downloadedSong(for: mapSong(value)).map { (value.id, $0) }
            }
            let target = selection.songs[selection.index].id
            guard let index = localSongs.firstIndex(where: { $0.0 == target }) else {
                _ = LibraryNetworkAccess.allowOnlineAction()
                return
            }
            player.requestPlay(localSongs.map(\.1), startingAt: index, from: selection.title,
                               sourceOwnerID: NowPlayingModel.guestSourceOwnerID, givesFeedback: selection.givesFeedback)
            return
        }
        if LibraryNetworkAccess.isOffline {
            player.requestPlay(selection.songs.map(mapSong), startingAt: selection.index, from: selection.title, sourceOwnerID: owner, givesFeedback: selection.givesFeedback)
            return
        }
        guard authenticatedOwnerID != nil else {
            pendingFeedPlayback = selection
            if effectiveOwnerID == nil { showsLogin = true }
            return
        }
        player.requestPlay(selection.songs.map(mapSong), startingAt: selection.index, from: selection.title, sourceOwnerID: owner, givesFeedback: selection.givesFeedback)
    }

    private func updateLikedSongs() {
        guard let userID = effectiveOwnerID, let home = account.home, let music = account.music,
              home.userID == userID, music.userID == userID else { return }
        let playlist = music.playlists.first { $0.isFavorites && $0.creatorID == userID }
        home.updateLikedSongs(playlistID: playlist?.id, songs: music.likedIDs.compactMap { music.songs[$0] },
                              likedAt: music.likedAt, likedIDs: music.likedIDs,
                              orderedLikedIDs: playlist.flatMap { music.playlistTracks[$0.id] } ?? [])
    }

    static func currentOnlineSongID(_ song: LibrarySongItem, owner: String?) -> Int64? {
        guard let owner, song.onlineOwnerID == owner, song.unavailabilityReason == nil,
              let id = song.onlineSongID, id > 0 else { return nil }
        return id
    }

    private struct ResolvedSimilarSeed {
        let id: Int64
        let title: String
        let artist: String
        let artwork: Artwork
        let remoteURL: URL?
    }

    private func resolveSimilarHeroSeed(home: NeteaseHomeStore?) -> ResolvedSimilarSeed? {
        guard let home, let owner, home.userID == effectiveOwnerID, effectiveOwnerID != nil else { return nil }
        if player.hasCurrent,
           let currentID = Self.currentOnlineSongID(player.current, owner: owner),
           !player.current.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let remote = player.current.artwork.loadID.flatMap {
                DeferredArtworkRoute.remote($0, session: home.sessionRevision, domain: .home)
            } ?? home.cachedSongs.first(where: { $0.id == currentID })?.artworkURL
            let resolvedCover = remote.map { artwork($0) } ?? player.current.artwork
            return ResolvedSimilarSeed(
                id: currentID,
                title: player.current.title,
                artist: player.current.artist,
                artwork: resolvedCover,
                remoteURL: remote
            )
        }
        if let fallback = home.fallbackSimilarSeedSong,
           !fallback.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ResolvedSimilarSeed(
                id: fallback.id,
                title: fallback.title,
                artist: fallback.artist,
                artwork: artwork(fallback.artworkURL),
                remoteURL: fallback.artworkURL
            )
        }
        return nil
    }

    private func makeReleaseHeroCard(_ candidate: NeteaseHomeStore.HeroReleaseCandidate) -> (card: HomeFeaturedCoverCardItem, remote: URL?)? {
        guard let albumID = candidate.resource.numericID, albumID > 0,
              !candidate.resource.title.isEmpty else { return nil }
        let artist = candidate.resource.uiElement?.subTitle?.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let remote = candidate.resource.artworkURL
        let card = HomeFeaturedCoverCardItem(
            id: "album:\(albumID)",
            eyebrow: candidate.isFollowedArtist ? "最新发行" : "新碟上架",
            title: candidate.resource.title,
            subtitle: artist,
            artwork: artwork(remote),
            action: .navigate(.album("catalog:album:\(albumID)"))
        )
        return (card, remote)
    }

    private func makePlaylistHeroCard(_ resource: NeteaseHomeFeed.Resource, home: NeteaseHomeStore) -> (card: HomeFeaturedCoverCardItem, playlistID: Int64, remote: URL?, isRadar: Bool)? {
        guard let playlistID = resource.numericID, playlistID > 0, !resource.title.isEmpty else { return nil }
        let category = home.officialPlaylistCategory(id: playlistID)
        let creator = home.cachedDetail(id: playlistID)?.playlist.creator
            ?? resource.uiElement?.subTitle?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? ""
        let cleanTitle = NeteasePlaylistTitle.display(resource.title, creator: creator, category: category)
        let radar = RadarPlaylistTheme.match(title: resource.title, creator: creator, category: category)
        let remote = home.cachedDetail(id: playlistID)?.playlist.artworkURL ?? resource.artworkURL
        let cover = radar.map(RadarPlaylistArtworkStore.cardArtwork(for:))
            ?? feedPlaylistArtwork(id: playlistID, fallback: resource.artworkURL, home: home)
        let cleanCreator = NeteaseBrandText.display(creator)
        let subtitle: String
        if radar != nil {
            subtitle = "每日更新 · 发现与你合拍的旋律"
        } else if !cleanCreator.isEmpty && cleanCreator != "NeoMusic 官方歌单" {
            subtitle = cleanCreator
        } else {
            subtitle = "为你精选的歌单"
        }
        let card = HomeFeaturedCoverCardItem(
            id: "playlist:\(playlistID)",
            eyebrow: radar != nil ? "你的音乐雷达" : "精选歌单",
            title: cleanTitle,
            subtitle: subtitle,
            artwork: cover,
            albumBackdrop: radar?.detailBackdrop,
            action: .navigate(.playlist("home:playlist:\(playlistID)"))
        )
        return (card, playlistID, remote, radar != nil)
    }

    private func publishQuickActions() {
        let home = account.home
        let matches = home?.userID == effectiveOwnerID
        var quickItemsByAction: [HomeQuickAction: HomeQuickActionItem] = Dictionary(uniqueKeysWithValues:
            Self.featuredCards.map { card -> (HomeQuickAction, HomeQuickActionItem) in
                let action = NeteaseHomeQuickAction(rawValue: card.action.rawValue)!
                let cover = matches ? home?.quickActionArtwork(action).map { artwork($0) } : nil
                let expiration = cover != nil && action == .dailySongs ? home?.dailyArtworkExpiresAt : nil
                let subtitle: String
                switch card.action {
                case .dailySongs:
                    subtitle = matches ? HeroArtistCreditsFormatter.fitForCurrentTrait(home?.dailyArtistNames ?? []) : ""
                case .hotSongs:
                    subtitle = matches ? HeroArtistCreditsFormatter.fitForCurrentTrait(
                        home?.hotChartArtistNames ?? [],
                        maxLines: 2,
                        maxWidth: HomeMetrics.heroWidth - DesignTokens.Spacing.heroCardInset * 2 - 6
                    ) : ""
                default:
                    subtitle = card.subtitle
                }
                return (card.action, .init(action: card.action, artwork: cover, subtitle: subtitle, artworkExpiresAt: expiration))
            }
        )
        if matches, let home {
            let styleCover = home.quickActionArtwork(.styleDailySongs).map { artwork($0) }
            let tag = home.styleDailyTagLabel
            let artists = home.styleDailyArtistNames
            let styleSubtitle: String
            if !tag.isEmpty && !artists.isEmpty {
                let credits = HeroArtistCreditsFormatter.fitForCurrentTrait(artists)
                styleSubtitle = credits.isEmpty ? "当前曲风 · \(tag)" : "\(tag) · \(credits)"
            } else if !tag.isEmpty {
                styleSubtitle = "当前曲风 · \(tag)"
            } else if !artists.isEmpty {
                styleSubtitle = HeroArtistCreditsFormatter.fitForCurrentTrait(artists)
            } else {
                styleSubtitle = ""
            }
            quickItemsByAction[.styleDailySongs] = .init(
                action: .styleDailySongs,
                artwork: styleCover,
                subtitle: styleSubtitle,
                artworkExpiresAt: styleCover != nil ? home.dailyArtworkExpiresAt : nil
            )
        }
        let items = Self.featuredCards.compactMap { quickItemsByAction[$0.action] }
        if model.quickActions != items { model.quickActions = items }

        let session = matches ? home?.sessionRevision : nil
        var nextHeroPlaylistCovers = HomeFeedPlaylistCovers(session: session)
        var nextHeroArtwork: [URL: [ArtworkResourceState<Artwork>]] = [:]
        var mixedDeck: [HomeHeroDeckItem] = []
        var usedPlaylistIDs = Set<Int64>()

        if matches, let home, !home.heroCards.isEmpty {
            for card in home.heroCards {
                switch card.kind {
                case .dailySongs:
                    if let dailyCard = quickItemsByAction[.dailySongs] {
                        mixedDeck.append(.quickAction(dailyCard))
                    }
                case .styleDailySongs:
                    if let styleCard = quickItemsByAction[.styleDailySongs] {
                        mixedDeck.append(.quickAction(styleCard))
                    }
                case .heartMode:
                    if let heartCard = quickItemsByAction[.heartMode] {
                        mixedDeck.append(.quickAction(heartCard))
                    }
                case .privateRoaming:
                    if let roamingCard = quickItemsByAction[.privateRoaming] {
                        mixedDeck.append(.quickAction(roamingCard))
                    }
                case .playlist:
                    if let playlistID = Int64(card.resourceID), playlistID > 0 {
                        let category = home.officialPlaylistCategory(id: playlistID)
                        let cachedDetail = home.cachedDetail(id: playlistID)
                        if let radar = RadarPlaylistTheme.heroTheme(
                            playlistID: playlistID,
                            cardTitle: card.title,
                            cardEyebrow: card.eyebrow,
                            detailTitle: cachedDetail?.playlist.title,
                            detailCreator: cachedDetail?.playlist.creator,
                            category: category
                        ) {
                            let resolvedTitle: String
                            if let detailTitle = cachedDetail?.playlist.title {
                                let clean = NeteasePlaylistTitle.display(
                                    detailTitle,
                                    creator: cachedDetail?.playlist.creator ?? "云音乐私人雷达",
                                    category: category ?? .radarPlaylists
                                ).trimmingCharacters(in: .whitespacesAndNewlines)
                                resolvedTitle = clean.isEmpty ? radar.defaultHeroTitle : clean
                            } else {
                                resolvedTitle = radar.defaultHeroTitle
                            }
                            mixedDeck.append(.radarPlaylist(HomeRadarPlaylistCardItem(
                                id: "playlist:\(playlistID)",
                                playlistID: playlistID,
                                theme: radar,
                                title: resolvedTitle,
                                artistNames: home.radarArtistNames(playlistID: playlistID),
                                route: .playlist("home:playlist:\(playlistID)")
                            )))
                        } else {
                            let remote = cachedDetail?.playlist.artworkURL ?? card.artworkURL
                            let cover = feedPlaylistArtwork(id: playlistID, fallback: card.artworkURL, home: home)
                            let cleanCardTitle = NeteasePlaylistTitle.display(
                                card.title,
                                creator: cachedDetail?.playlist.creator ?? "",
                                category: category ?? .scenePlaylists
                            ).trimmingCharacters(in: .whitespacesAndNewlines)
                            let coverCard = HomeFeaturedCoverCardItem(
                                id: "playlist:\(playlistID)",
                                eyebrow: NeteaseBrandText.display(card.eyebrow),
                                title: cleanCardTitle.isEmpty ? NeteaseBrandText.display(card.title) : cleanCardTitle,
                                subtitle: NeteaseBrandText.display(card.subtitle),
                                artwork: cover,
                                albumBackdrop: nil,
                                action: .navigate(.playlist("home:playlist:\(playlistID)"))
                            )
                            nextHeroPlaylistCovers.register(coverCard.$artwork, playlist: playlistID, remote: remote)
                            mixedDeck.append(.coverCard(coverCard))
                        }
                    } else {
                        mixedDeck.append(.placeholder(.init(
                            id: card.id,
                            eyebrow: NeteaseBrandText.display(card.eyebrow),
                            title: NeteaseBrandText.display(NeteasePlaylistTitle.stripListeningDotPrefix(card.title)),
                            subtitle: NeteaseBrandText.display(card.subtitle)
                        )))
                    }
                case .similarArtist:
                    let artists = card.artists ?? []
                    let artistIDs = artists.map(\.id)
                    let primaryName = artists.first?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let stationTitle = primaryName.isEmpty ? card.title : "\(primaryName) 与类似艺人"
                    var portraits: [HomeSimilarArtistPortrait] = []
                    for badge in artists.prefix(3) {
                        let portrait = HomeSimilarArtistPortrait(
                            id: badge.id,
                            name: badge.name,
                            artwork: artwork(badge.artworkURL)
                        )
                        if let remote = badge.artworkURL {
                            nextHeroArtwork[remote, default: []].append(portrait.$artwork)
                        }
                        portraits.append(portrait)
                    }
                    if portraits.isEmpty, let fallbackCover = card.artworkURL {
                        let portrait = HomeSimilarArtistPortrait(id: 0, name: primaryName, artwork: artwork(fallbackCover))
                        nextHeroArtwork[fallbackCover, default: []].append(portrait.$artwork)
                        portraits.append(portrait)
                    }
                    if !artistIDs.isEmpty {
                        if case .file(let primaryFile) = portraits.first?.artwork {
                            SimilarArtistCardPaletteCache.preheat(fileURL: primaryFile)
                        }
                        mixedDeck.append(.similarArtists(.init(
                            id: card.id,
                            eyebrow: "相似艺人",
                            title: stationTitle,
                            artistIDs: artistIDs,
                            portraits: portraits
                        )))
                    } else {
                        mixedDeck.append(.placeholder(.init(
                            id: card.id,
                            eyebrow: card.eyebrow,
                            title: card.title,
                            subtitle: card.subtitle
                        )))
                    }
                case .similarSong:
                    let songIDs = card.parsedResourceIDs
                    let rawEyebrow = card.subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    let rawTitle = card.eyebrow.trimmingCharacters(in: .whitespacesAndNewlines)
                    let similarCard = HomeSimilarSongsCardItem(
                        id: card.id,
                        eyebrow: rawEyebrow.isEmpty ? "从你喜欢的歌听起" : rawEyebrow,
                        title: rawTitle.isEmpty ? "相似歌曲" : rawTitle,
                        songIDs: songIDs,
                        artwork: artwork(card.artworkURL)
                    )
                    if let remote = card.artworkURL {
                        nextHeroArtwork[remote, default: []].append(similarCard.$artwork)
                    }
                    mixedDeck.append(.similarSongs(similarCard))
                case .placeholder:
                    mixedDeck.append(.placeholder(.init(
                        id: card.id,
                        eyebrow: NeteaseBrandText.display(card.eyebrow),
                        title: NeteaseBrandText.display(NeteasePlaylistTitle.stripListeningDotPrefix(card.title)),
                        subtitle: NeteaseBrandText.display(card.subtitle)
                    )))
                }
            }
        } else {
            if let dailyCard = quickItemsByAction[.dailySongs] {
                mixedDeck.append(.quickAction(dailyCard))
            }

            if matches, let home {
                let releases = home.heroReleaseCandidates
                let playlists = home.heroFeaturedPlaylists

                if let firstRelease = releases.first, let built = makeReleaseHeroCard(firstRelease) {
                    if let remote = built.remote { nextHeroArtwork[remote, default: []].append(built.card.$artwork) }
                    mixedDeck.append(.coverCard(built.card))
                } else if let firstPlaylist = playlists.first, let built = makePlaylistHeroCard(firstPlaylist, home: home) {
                    usedPlaylistIDs.insert(built.playlistID)
                    if !built.isRadar {
                        nextHeroPlaylistCovers.register(built.card.$artwork, playlist: built.playlistID, remote: built.remote)
                    }
                    mixedDeck.append(.coverCard(built.card))
                }

                if let heartCard = quickItemsByAction[.heartMode] {
                    mixedDeck.append(.quickAction(heartCard))
                }

                if let seed = resolveSimilarHeroSeed(home: home) {
                    let trimmedArtist = seed.artist.trimmingCharacters(in: .whitespacesAndNewlines)
                    let similarCard = HomeFeaturedCoverCardItem(
                        id: "similar:\(seed.id)",
                        eyebrow: "从「\(seed.title)」听起",
                        title: "相似歌曲推荐",
                        subtitle: trimmedArtist.isEmpty ? "为你连续播放相似曲风" : "\(trimmedArtist) 与相似曲风",
                        artwork: seed.artwork,
                        action: .playSimilar(seedSongID: seed.id, seedTitle: seed.title)
                    )
                    if let remote = seed.remoteURL {
                        nextHeroArtwork[remote, default: []].append(similarCard.$artwork)
                    }
                    mixedDeck.append(.coverCard(similarCard))
                }

                if let roamingCard = quickItemsByAction[.privateRoaming] {
                    mixedDeck.append(.quickAction(roamingCard))
                }

                if releases.count >= 2, let built = makeReleaseHeroCard(releases[1]) {
                    if let remote = built.remote { nextHeroArtwork[remote, default: []].append(built.card.$artwork) }
                    mixedDeck.append(.coverCard(built.card))
                } else if let candidatePlaylist = playlists.first(where: { ($0.numericID ?? 0) > 0 && !usedPlaylistIDs.contains($0.numericID!) }),
                          let built = makePlaylistHeroCard(candidatePlaylist, home: home) {
                    usedPlaylistIDs.insert(built.playlistID)
                    if !built.isRadar {
                        nextHeroPlaylistCovers.register(built.card.$artwork, playlist: built.playlistID, remote: built.remote)
                    }
                    mixedDeck.append(.coverCard(built.card))
                }

                if let hotCard = quickItemsByAction[.hotSongs] {
                    mixedDeck.append(.quickAction(hotCard))
                }
            } else {
                if let heartCard = quickItemsByAction[.heartMode] { mixedDeck.append(.quickAction(heartCard)) }
                if let roamingCard = quickItemsByAction[.privateRoaming] { mixedDeck.append(.quickAction(roamingCard)) }
                if let hotCard = quickItemsByAction[.hotSongs] { mixedDeck.append(.quickAction(hotCard)) }
            }
        }

        heroPlaylistCovers = nextHeroPlaylistCovers
        heroArtwork = nextHeroArtwork
        if heroDeckModel.items != mixedDeck {
            heroDeckModel.items = mixedDeck
        }
        pruneHeroStationSessions(for: mixedDeck, home: matches ? home : nil)

        let states: [HomeQuickAction: HomeQuickActionState] = Dictionary(uniqueKeysWithValues:
            (matches ? home?.quickActionStates ?? [:] : [:]).compactMap { key, value in
                guard let action = HomeQuickAction(rawValue: key.rawValue) else { return nil }
                let state: HomeQuickActionState
                switch value {
                case .loading: state = .loading
                case .failed(let message): state = .failed(message)
                }
                return (action, state)
            })
        if model.quickActionStates != states { model.quickActionStates = states }

        let similarArtistStates: [String: HomeQuickActionState] = Dictionary(uniqueKeysWithValues:
            (matches ? home?.similarArtistStates ?? [:] : [:]).map { key, value in
                let state: HomeQuickActionState
                switch value {
                case .loading: state = .loading
                case .failed(let message): state = .failed(message)
                }
                return (key, state)
            })
        if heroDeckModel.similarArtistStates != similarArtistStates {
            heroDeckModel.similarArtistStates = similarArtistStates
        }
    }

    private func heroStationKey(for action: HomeQuickAction, home: NeteaseHomeStore?) -> String? {
        switch action {
        case .heartMode:
            let playlistID = home?.heroHeartPlaylistID ?? 0
            let seedID = home?.heroHeartSeedSongID ?? 0
            return "heartMode:\(playlistID):\(seedID)"
        case .privateRoaming:
            let seedID = home?.heroRoamingSeedSongID ?? 0
            return "roaming:\(seedID)"
        default:
            return nil
        }
    }

    private func similarArtistStationKey(cardID: String) -> String {
        "similarArtist:\(cardID)"
    }

    private func similarSongStationKey(cardID: String) -> String {
        "similarSong:\(cardID)"
    }

    private func isRoamingContinuation(_ continuation: PlaybackQueueContinuation?) -> Bool {
        guard let continuation else { return false }
        switch continuation.kind {
        case nil, .similarArtistRoaming, .similarSongRoaming:
            return true
        case .recommendations:
            return false
        }
    }

    private func syncActiveHeroStationProgress() {
        guard let active = activeHeroStation else { return }
        guard active.queueGeneration == player.queueGeneration else { return }
        let songs = player.occurrences.map(\.song)
        guard !songs.isEmpty else { return }
        let index = min(max(player.currentIndex, 0), songs.count - 1)
        if var existing = heroStationSessions[active.key] {
            existing.songs = songs
            existing.currentIndex = index
            heroStationSessions[active.key] = existing
        }
    }

    private func recordHeroStationStarted(
        key: String,
        sourceTitle: String,
        continuation: PlaybackQueueContinuation?
    ) {
        let songs = player.occurrences.map(\.song)
        guard !songs.isEmpty else { return }
        let index = min(max(player.currentIndex, 0), songs.count - 1)
        activeHeroStation = (key: key, queueGeneration: player.queueGeneration)
        heroStationSessions[key] = HeroStationSession(
            key: key,
            sourceTitle: sourceTitle,
            continuation: continuation,
            songs: songs,
            currentIndex: index
        )
    }

    private func pruneHeroStationSessions(for deck: [HomeHeroDeckItem], home: NeteaseHomeStore?) {
        var validKeys = Set<String>()
        for entry in deck {
            switch entry {
            case .similarArtists(let card):
                validKeys.insert(similarArtistStationKey(cardID: card.id))
            case .similarSongs(let card):
                validKeys.insert(similarSongStationKey(cardID: card.id))
            case .quickAction(let item):
                if let key = heroStationKey(for: item.action, home: home) {
                    validKeys.insert(key)
                }
            case .coverCard, .radarPlaylist, .placeholder:
                break
            }
        }
        if let active = activeHeroStation, active.queueGeneration == player.queueGeneration {
            validKeys.insert(active.key)
        }
        heroStationSessions = heroStationSessions.filter { validKeys.contains($0.key) }
    }

    /// Handles tapping a playback hero card when that card is already playing or has a saved
    /// session in the current home feed lifecycle.
    /// - Returns: `true` if handled without fetching a brand new station queue.
    private func tryHandleExistingHeroStation(key: String) -> Bool {
        if let active = activeHeroStation,
           active.key == key,
           active.queueGeneration == player.queueGeneration,
           player.hasCurrent {
            syncActiveHeroStationProgress()
            if !player.isPlaying {
                player.togglePlayback()
            }
            openNowPlaying()
            return true
        }
        guard let saved = heroStationSessions[key], !saved.songs.isEmpty else {
            return false
        }
        let resumeIndex = min(max(saved.currentIndex, 0), saved.songs.count - 1)
        let continuation = saved.continuation
        let shouldStartRoaming = isRoamingContinuation(continuation)
        cancelPendingPlayback()
        pendingFeedPlayback = nil
        pendingQuickAction = nil
        pendingSimilarSeed = nil
        model.quickActionRoute = nil
        model.quickActionPreview = nil
        player.requestPlay(
            saved.songs,
            startingAt: resumeIndex,
            from: saved.sourceTitle,
            continuation: continuation,
            givesFeedback: false,
            onStarted: { [weak self] in
                guard let self else { return }
                self.recordHeroStationStarted(
                    key: key,
                    sourceTitle: saved.sourceTitle,
                    continuation: continuation
                )
                if shouldStartRoaming, let continuation {
                    self.beginRoamingContinuation(continuation)
                }
            }
        )
        return true
    }

    func requestSimilarArtistsPlayback(cardID: String, artistIDs: [Int64], stationTitle: String) {
        guard !artistIDs.isEmpty else { return }
        LibraryHaptics.lightImpact()
        let stationKey = similarArtistStationKey(cardID: cardID)
        if tryHandleExistingHeroStation(key: stationKey) { return }
        guard LibraryNetworkAccess.allowOnlineAction() else { return }
        cancelPendingPlayback()
        pendingFeedPlayback = nil
        pendingQuickAction = nil
        pendingSimilarSeed = nil
        model.quickActionRoute = nil
        model.quickActionPreview = nil
        guard let home = account.home, home.userID == effectiveOwnerID else { return }
        let revision = home.sessionRevision, userID = effectiveOwnerID
        let playbackID = playbackRevision
        playbackTask = Task { [weak self] in
            defer {
                if let self, self.playbackRevision == playbackID { self.playbackTask = nil }
            }
            do {
                try Task.checkCancellation()
                let songs = try await home.performSimilarArtistStation(cardID: cardID, artistIDs: artistIDs)
                guard let self, !Task.isCancelled, self.playbackRevision == playbackID,
                      home.sessionRevision == revision, self.effectiveOwnerID == userID,
                      home.userID == userID else { return }
                if !songs.isEmpty {
                    let sourceTitle = stationTitle.isEmpty ? "相似艺人" : stationTitle
                    let continuation = userID.map {
                        PlaybackQueueContinuation(ownerID: String($0), kind: .similarArtistRoaming, sourceIDs: artistIDs)
                    }
                    self.player.requestPlay(
                        songs.map(self.mapSong),
                        from: sourceTitle,
                        shuffled: false,
                        continuation: continuation,
                        givesFeedback: false,
                        onStarted: { [weak self, weak selectedHome = home] in
                            guard let self, let selectedHome, selectedHome.sessionRevision == revision else { return }
                            self.recordHeroStationStarted(
                                key: stationKey,
                                sourceTitle: sourceTitle,
                                continuation: continuation
                            )
                            if let continuation {
                                self.beginRoamingContinuation(continuation)
                            }
                        }
                    )
                }
            } catch is CancellationError {
            } catch {
                guard let self, !Task.isCancelled, self.playbackRevision == playbackID,
                      home.sessionRevision == revision, self.effectiveOwnerID == userID else { return }
                self.container.toasts.show(.error(error.localizedDescription))
            }
        }
    }

    func requestSimilarSongsPlayback(cardID: String, songIDs: [Int64], stationTitle: String) {
        guard !songIDs.isEmpty else {
            requestQuickAction(.similarSongs)
            return
        }
        LibraryHaptics.lightImpact()
        let stationKey = similarSongStationKey(cardID: cardID)
        if tryHandleExistingHeroStation(key: stationKey) { return }
        guard LibraryNetworkAccess.allowOnlineAction() else { return }
        cancelPendingPlayback()
        pendingFeedPlayback = nil
        pendingQuickAction = nil
        pendingSimilarSeed = nil
        model.quickActionRoute = nil
        model.quickActionPreview = nil
        guard let home = account.home, home.userID == effectiveOwnerID else { return }
        let revision = home.sessionRevision, userID = effectiveOwnerID
        let playbackID = playbackRevision
        playbackTask = Task { [weak self] in
            defer {
                if let self, self.playbackRevision == playbackID { self.playbackTask = nil }
            }
            do {
                try Task.checkCancellation()
                let songs = try await home.performSimilarSongStation(cardID: cardID, songIDs: songIDs)
                guard let self, !Task.isCancelled, self.playbackRevision == playbackID,
                      home.sessionRevision == revision, self.effectiveOwnerID == userID,
                      home.userID == userID else { return }
                if !songs.isEmpty {
                    let sourceTitle = stationTitle.isEmpty ? "相似歌曲" : stationTitle
                    let continuation = userID.map {
                        PlaybackQueueContinuation(ownerID: String($0), kind: .similarSongRoaming, sourceIDs: songIDs)
                    }
                    self.player.requestPlay(
                        songs.map(self.mapSong),
                        from: sourceTitle,
                        shuffled: false,
                        continuation: continuation,
                        givesFeedback: false,
                        onStarted: { [weak self, weak selectedHome = home] in
                            guard let self, let selectedHome, selectedHome.sessionRevision == revision else { return }
                            self.recordHeroStationStarted(
                                key: stationKey,
                                sourceTitle: sourceTitle,
                                continuation: continuation
                            )
                            if let continuation {
                                self.beginRoamingContinuation(continuation)
                            }
                        }
                    )
                }
            } catch is CancellationError {
            } catch {
                guard let self, !Task.isCancelled, self.playbackRevision == playbackID,
                      home.sessionRevision == revision, self.effectiveOwnerID == userID else { return }
                self.container.toasts.show(.error(error.localizedDescription))
            }
        }
    }

    func requestSimilarHeroPlayback(seedSongID: Int64, seedTitle: String) {
        guard seedSongID > 0 else {
            requestQuickAction(.similarSongs)
            return
        }
        guard LibraryNetworkAccess.allowOnlineAction() else { return }
        cancelPendingPlayback()
        pendingFeedPlayback = nil
        pendingQuickAction = nil
        pendingSimilarSeed = nil
        model.quickActionRoute = nil
        model.quickActionPreview = nil
        if authenticatedOwnerID == nil {
            pendingSimilarSeed = (seedSongID, seedTitle)
            if effectiveOwnerID == nil { showsLogin = true }
            return
        }
        LibraryHaptics.impact()
        runSimilarHeroPlayback(seedSongID: seedSongID, seedTitle: seedTitle)
    }

    private func runSimilarHeroPlayback(seedSongID: Int64, seedTitle: String) {
        guard let home = account.home, home.userID == effectiveOwnerID else { return }
        let revision = home.sessionRevision, userID = effectiveOwnerID
        let playbackID = playbackRevision
        let currentlyPlayingID = Self.currentOnlineSongID(player.current, owner: userID.map(String.init))
        let prependSeed = currentlyPlayingID != seedSongID
        playbackTask = Task { [weak self] in
            defer {
                if let self, self.playbackRevision == playbackID { self.playbackTask = nil }
            }
            do {
                try Task.checkCancellation()
                let result = try await home.performQuickAction(
                    .similarSongs,
                    currentSongID: seedSongID,
                    prependSeedIfNotPlaying: prependSeed
                )
                guard let self, !Task.isCancelled, self.playbackRevision == playbackID,
                      home.sessionRevision == revision, self.effectiveOwnerID == userID,
                      home.userID == userID else { return }
                if case .songs(let songs) = result, !songs.isEmpty, userID != nil {
                    let sourceTitle = seedTitle.isEmpty ? "相似歌曲推荐" : "从「\(seedTitle)」听起"
                    self.player.requestPlay(
                        songs.map(self.mapSong),
                        from: sourceTitle,
                        shuffled: false,
                        continuation: nil,
                        givesFeedback: false
                    )
                }
            } catch is CancellationError {
            } catch {
                guard let self, !Task.isCancelled, self.playbackRevision == playbackID,
                      home.sessionRevision == revision, self.effectiveOwnerID == userID else { return }
                self.container.toasts.show(.error(error.localizedDescription))
            }
        }
    }

    private func allowsQuickAction(_ action: HomeQuickAction) -> Bool {
        let businessAction = NeteaseHomeQuickAction(rawValue: action.rawValue)!
        if account.home?.canOpenCachedQuickAction(businessAction) == true { return true }
        return LibraryNetworkAccess.allowOnlineAction()
    }

    func requestQuickAction(_ action: HomeQuickAction) {
        let givesLightFeedback = action == .heartMode || action == .privateRoaming
        if givesLightFeedback { LibraryHaptics.lightImpact() }
        if let home = account.home, home.userID == effectiveOwnerID,
           let stationKey = heroStationKey(for: action, home: home),
           tryHandleExistingHeroStation(key: stationKey) {
            return
        }
        guard allowsQuickAction(action) else { return }
        cancelPendingPlayback()
        pendingFeedPlayback = nil
        pendingQuickAction = nil
        pendingSimilarSeed = nil
        model.quickActionRoute = nil
        model.quickActionPreview = nil
        if action != .hotSongs && authenticatedOwnerID == nil {
            pendingQuickAction = action
            if effectiveOwnerID == nil { showsLogin = true }
            return
        }
        if !action.opensDetail && !givesLightFeedback { LibraryHaptics.impact() }
        runQuickAction(action)
    }

    private func resumePendingQuickAction() {
        guard let action = pendingQuickAction, authenticatedOwnerID != nil else { return }
        pendingQuickAction = nil
        guard allowsQuickAction(action) else { return }
        runQuickAction(action)
    }

    private func runQuickAction(_ action: HomeQuickAction) {
        guard let home = account.home, home.userID == effectiveOwnerID else { return }
        let revision = home.sessionRevision, userID = effectiveOwnerID
        let playbackID = playbackRevision
        let currentSongID = Self.currentOnlineSongID(player.current, owner: userID.map(String.init))
        let businessAction = NeteaseHomeQuickAction(rawValue: action.rawValue)!
        let displayedDailyID = action == .dailySongs ? home.currentDailySnapshotID : nil
        let displayedDailyArtwork = displayedDailyID.flatMap { _ in
            model.quickActions.first(where: { $0.action == .dailySongs })?.artwork
        }
        playbackTask = Task { [weak self] in
            defer {
                if let self, self.playbackRevision == playbackID { self.playbackTask = nil }
            }
            do {
                try Task.checkCancellation()
                let result = try await home.performQuickAction(businessAction, currentSongID: currentSongID)
                guard let self, !Task.isCancelled, self.playbackRevision == playbackID, home.sessionRevision == revision,
                      self.effectiveOwnerID == userID, home.userID == userID else { return }
                switch result {
                case .daily(let snapshot):
                    guard let userID else { return }
                    let route = LibraryRoute.playlist("home:daily:\(userID):\(snapshot.id)")
                    let sameSnapshotArtwork = snapshot.id == displayedDailyID ? displayedDailyArtwork : nil
                    let cover = sameSnapshotArtwork ?? self.artwork(snapshot.songs.first?.artworkURL)
                    self.publishNavigation(.init(route: route, ownerID: String(userID), title: "每日推荐", subtitle: snapshot.date, artwork: cover, albumBackdrop: HomeMetrics.dailyDetailBackdrop))
                case .styleDaily(let snapshot):
                    guard let userID else { return }
                    let route = LibraryRoute.playlist("home:style-daily:\(userID)")
                    let cover = self.artwork(snapshot.songs.first?.artworkURL)
                    let subtitle = snapshot.activeTagLabel.isEmpty ? snapshot.date : snapshot.activeTagLabel
                    self.publishNavigation(.init(route: route, ownerID: String(userID), title: "风格推荐", subtitle: subtitle, artwork: cover, albumBackdrop: HomeMetrics.styleDailyBackdrop))
                case .playlist(let playlist):
                    let radarTheme: RadarPlaylistTheme? = action == .privateRadar
                        ? (RadarPlaylistTheme.match(title: playlist.title, creator: playlist.creator, category: .radarPlaylists) ?? .privateRadar)
                        : RadarPlaylistTheme.match(title: playlist.title, creator: playlist.creator, category: home.officialPlaylistCategory(id: playlist.id))
                    let previewArtwork = radarTheme.map(RadarPlaylistArtworkStore.cardArtwork(for:))
                        ?? (self.model.quickActions.first(where: { $0.action == action })?.artwork ?? self.artwork(playlist.artworkURL))
                    let previewBackdrop: AlbumArtworkBackdrop? = radarTheme?.detailBackdrop
                    let preview = LibraryNavigationPreview(route: .playlist("home:playlist:\(playlist.id)"), ownerID: userID.map(String.init),
                        title: NeteasePlaylistTitle.display(playlist.title, creator: playlist.creator, category: action == .privateRadar ? .radarPlaylists : home.officialPlaylistCategory(id: playlist.id)),
                        subtitle: NeteaseBrandText.display(playlist.creator),
                        artwork: previewArtwork,
                        albumBackdrop: previewBackdrop)
                    self.publishNavigation(preview)
                case .songs(let songs):
                    guard !songs.isEmpty, let userID else { return }
                    let continuation = action == .heartMode ? PlaybackQueueContinuation(ownerID: String(userID), kind: .recommendations) : nil
                    let stationKey = self.heroStationKey(for: action, home: home)
                    self.player.requestPlay(songs.map(self.mapSong), from: action.title, shuffled: false,
                                            continuation: continuation, givesFeedback: false, onStarted: { [weak self, weak selectedHome = home] in
                        guard let self, let selectedHome, selectedHome.sessionRevision == revision else { return }
                        if let stationKey {
                            self.recordHeroStationStarted(key: stationKey, sourceTitle: action.title, continuation: continuation)
                        }
                    })
                case .roaming(let id, let songs):
                    guard !songs.isEmpty, let userID else { return }
                    let continuation = PlaybackQueueContinuation(ownerID: String(userID))
                    let stationKey = self.heroStationKey(for: action, home: home)
                    self.player.requestPlay(songs.map(self.mapSong), from: action.title, shuffled: false, continuation: continuation, givesFeedback: false, onStarted: { [weak self, weak selectedHome = home] in
                        guard let self, let selectedHome, selectedHome.sessionRevision == revision else { return }
                        selectedHome.consumeRoamingBatch(id: id)
                        if let stationKey {
                            self.recordHeroStationStarted(key: stationKey, sourceTitle: action.title, continuation: continuation)
                        }
                        self.beginRoamingContinuation(continuation)
                    })
                }
            } catch is CancellationError {
            } catch {
                guard let self, !Task.isCancelled, self.playbackRevision == playbackID,
                      home.sessionRevision == revision, self.effectiveOwnerID == userID else { return }
                self.container.toasts.show(.error(error.localizedDescription))
            }
        }
    }

    private func publishNavigation(_ preview: LibraryNavigationPreview) {
        prepareNavigation(preview)
        model.quickActionPreview = preview
        model.quickActionRoute = preview.route
    }

    func prepareNavigation(_ preview: LibraryNavigationPreview) {
        guard preview.ownerID == owner, owner == effectiveOwnerID.map(String.init),
              case .playlist(let id) = preview.route, id.hasPrefix("home:") else { return }
        var item = detailLibrary.playlist(id) ?? LibraryPlaylistItem(id: id, title: preview.title, artwork: preview.artwork)
        item.title = preview.title
        if let subtitle = preview.subtitle, !subtitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { item.subtitle = NeteaseBrandText.display(subtitle) }
        item.artwork = preview.artwork
        item.sourceOwnerID = owner
        item.isReadOnlyContent = true
        detailLibrary.setExternalCollection(item: item, songs: detailLibrary.songs(in: id), error: detailLibrary.onlineErrors[id])
        if loaded[id] != nil { loaded[id]?.0 = item }
    }

    private func beginRoamingContinuation(_ continuation: PlaybackQueueContinuation) {
        guard player.continuation == continuation else { return }
        roamingGeneration = UUID()
        roamingFill?.cancel()
        roamingFill = nil
        roamingAdvance = false
        roamingPlaybackEnded = false
        replenishRoaming(continuation: continuation, shouldAdvance: false, playbackEnded: false)
    }

    private func replenishRoaming(continuation: PlaybackQueueContinuation, shouldAdvance: Bool, playbackEnded: Bool) {
        guard player.continuation == continuation, continuation.ownerID == owner,
              let home = account.home, home.userID.map(String.init) == continuation.ownerID else { return }
        let remaining = max(0, player.occurrences.count - player.currentIndex - 1)
        guard remaining <= 1 else { return }
        if shouldAdvance && remaining == 0 {
            roamingAdvance = true
            roamingPlaybackEnded = roamingPlaybackEnded || playbackEnded
        }
        guard roamingFill == nil else { return }
        let generation = roamingGeneration
        roamingFill = Task { [weak self] in await self?.fillRoaming(continuation: continuation, generation: generation) }
    }

    private func fillRoaming(continuation: PlaybackQueueContinuation, generation: UUID) async {
        var scheduleNext = false
        defer {
            if roamingGeneration == generation { roamingFill = nil }
            if scheduleNext, roamingGeneration == generation {
                roamingFill = Task { [weak self] in await self?.fillRoaming(continuation: continuation, generation: generation) }
            }
        }
        guard let home = account.home, player.continuation == continuation,
              continuation.ownerID == owner else { roamingAdvance = false; return }
        let known = Set(player.occurrences.map(\.song.id))
        let revision = home.sessionRevision
        do {
            let songs: [NeteaseMusicSong]
            switch continuation.kind {
            case .similarArtistRoaming:
                if let ids = continuation.sourceIDs, !ids.isEmpty {
                    songs = try await home.nextSimilarRoamingSongs(sourceType: .artist, sourceIDs: ids)
                } else {
                    songs = try await home.nextRoamingSongs()
                }
            case .similarSongRoaming:
                if let ids = continuation.sourceIDs, !ids.isEmpty {
                    songs = try await home.nextSimilarRoamingSongs(sourceType: .song, sourceIDs: ids)
                } else {
                    songs = try await home.nextRoamingSongs()
                }
            case .recommendations, nil:
                songs = try await home.nextRoamingSongs()
            }
            try Task.checkCancellation()
            guard roamingGeneration == generation else { return }
            guard player.continuation == continuation, account.home === home, home.sessionRevision == revision,
                  effectiveOwnerID == home.userID else {
                roamingAdvance = false
                roamingPlaybackEnded = false
                return
            }
            let mapped = songs.map(mapSong).filter { !known.contains($0.id) }
            let advance = roamingAdvance && player.next == nil
            let ended = roamingPlaybackEnded
            roamingAdvance = false
            roamingPlaybackEnded = false
            guard !mapped.isEmpty else {
                if advance && ended { player.isPlaying = false }
                return
            }
            let index = player.currentIndex
            player.appendContinuing(mapped)
            syncActiveHeroStationProgress()
            retainReferencedSongs(adding: songs)
            publish()
            if advance, player.currentIndex == index, player.occurrences.indices.contains(index + 1) {
                player.select(index + 1)
            }
            let remaining = player.occurrences.count - player.currentIndex - 1
            scheduleNext = remaining <= 1 && player.continuation == continuation
        } catch {
            let advance = roamingAdvance && player.next == nil && roamingGeneration == generation
                && player.continuation == continuation
            let ended = roamingPlaybackEnded
            if roamingGeneration == generation {
                roamingAdvance = false
                roamingPlaybackEnded = false
            }
            if advance && ended { player.isPlaying = false }
        }
    }

    private func mapSong(_ song: NeteaseMusicSong) -> LibrarySongItem {
        mapSong(song, cachedCovers: nil)
    }

    private func mapSong(_ song: NeteaseMusicSong, cachedCovers: [URL: URL]?) -> LibrarySongItem {
        let item = makeSong(song, cachedCovers: cachedCovers)
        return item.retainingArtwork(from: container.songLibrary.song(id: item.id))
    }

    private func makeSong(_ song: NeteaseMusicSong, cachedCovers: [URL: URL]? = nil) -> LibrarySongItem {
        let id = Self.playbackSongID(song.id, ownerID: owner)
        let url = song.artworkURL.flatMap { cachedCovers?[$0] ?? account.home?.cachedArtworkURL(remote: $0) }
        return OnlineSongProjector.makeSong(
            song,
            id: id,
            artwork: artwork(song.artworkURL, placeholder: .missing, cachedCovers: cachedCovers),
            artworkURL: url,
            favorite: account.songFavorite(song.id, owner: owner.flatMap(Int64.init)) ?? .unliked
        )
    }

    private static func playbackSongID(_ id: Int64, ownerID: String?) -> String {
        OnlineSongIdentity.format(ownerID: ownerID, guestPrefix: "home-guest", song: id)
    }
    private func syncedPlaylistMetadata(for id: String, item: LibraryPlaylistItem) -> LibraryPlaylistItem {
        guard case .homePlaylist(let number) = PlaylistRouteIdentity(id) else { return item }
        var item = item
        if let owner {
            let retained = container.playlistLibrary.playlist(PlaylistRouteIdentity.accountID(owner: owner, playlistID: number))
            item.isFavorite = retained?.isFavorite ?? false
            item.isPinned = retained?.isPinned ?? false
        }
        item.isSubscribed = isPlaylistSubscribed(number)
        return item
    }
    private func syncOpenCollectionStates() {
        for (id, value) in loaded {
            let updated = syncedPlaylistMetadata(for: id, item: value.0)
            guard updated != value.0 else { continue }
            loaded[id]?.0 = updated
            detailLibrary.setExternalCollection(item: updated, songs: detailLibrary.songs(in: id), error: detailLibrary.onlineErrors[id])
        }
    }
    private func updateDetail(_ id: String, item: LibraryPlaylistItem, songs: [NeteaseMusicSong], clearError: Bool = false) {
        let item = syncedPlaylistMetadata(for: id, item: item)
        detailLibrary.setExternalCollection(item: item, songs: songs.map(mapSong), error: clearError ? nil : detailLibrary.onlineErrors[id])
    }
    private func applyDetail(_ detail: NeteasePlaylistDetail, id: String, clearError: Bool) {
        let category = account.home?.officialPlaylistCategory(id: detail.playlist.id)
        let isChart = account.home?.isChartPlaylist(id: detail.playlist.id, playlist: detail.playlist) == true
            || detail.playlist.isOfficialChart
        let resolvedCoverURL = detail.displayArtworkURL(ownerID: account.home?.userID, isChart: isChart)
            ?? (isChart ? account.home?.chartFirstSongArtworkURL(id: detail.playlist.id, detail: detail) : nil)
        let matchedRadar = radarTheme(for: detail.playlist.id, title: detail.playlist.title, creator: detail.playlist.creator, category: category)
        let cover = matchedRadar.map(RadarPlaylistArtworkStore.cardArtwork(for:))
            ?? artwork(resolvedCoverURL)
        let rawDisplayTitle = NeteasePlaylistTitle.display(detail.playlist.title, creator: detail.playlist.creator, category: category)
        let title: String
        if let matchedRadar, !rawDisplayTitle.contains("雷达") {
            if let feedTitle = feedRadarDisplayTitle(for: detail.playlist.id) {
                title = feedTitle
            } else if [.nostalgiaRadar, .privateRadar, .newSongRadar, .timeRadar, .treasureRadar,
                       .fanRadar, .mysteryRadar, .hotRadar, .vipRadar, .mandopopRadar,
                       .westernRadar, .jpopRadar, .kpopRadar].contains(matchedRadar) {
                title = matchedRadar.defaultHeroTitle
            } else {
                title = rawDisplayTitle
            }
        } else {
            title = rawDisplayTitle
        }
        var item = LibraryPlaylistItem(id: id, title: title, artwork: cover, sourceOwnerID: owner, subtitle: NeteaseBrandText.display(detail.playlist.creator))
        item.description = NeteaseBrandText.display(detail.playlist.description ?? "")
        item.updatedAt = detail.playlist.updateTime
        item.isReadOnlyContent = true
        loaded[id] = (item, detail.songs)
        detailLibrary.setPlaylistDetailReceived(detail.hasInitialPage, for: id)
        detailLibrary.setOnlineHasMore(id, !detail.isComplete, totalCount: detail.orderedTrackIDs.count)
        updateDetail(id, item: item, songs: detail.songs, clearError: clearError)
    }
    private func applyStyleDailySnapshot(_ snapshot: NeteaseStyleDailySnapshot, id: String) {
        let cover = snapshot.songs.first?.artworkURL.map { artwork($0) }
            ?? detailLibrary.playlist(id)?.artwork ?? .playlist
        let subtitle = snapshot.activeTagLabel.isEmpty ? snapshot.date : snapshot.activeTagLabel
        var item = LibraryPlaylistItem(id: id, title: "风格推荐", artwork: cover, sourceOwnerID: owner, subtitle: subtitle)
        item.isReadOnlyContent = true
        detailLibrary.setPlaylistDetailReceived(true, for: id)
        loaded[id] = (item, snapshot.songs)
        updateDetail(id, item: item, songs: snapshot.songs, clearError: true)
    }

    func switchStyleDailyTag(_ tag: NeteaseStyleTag, routeID: String) {
        guard let home = account.home, home.userID == effectiveOwnerID else { return }
        guard LibraryNetworkAccess.allowOnlineAction() else { return }
        LibraryHaptics.lightImpact()
        let revision = home.sessionRevision
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let snapshot = try await home.selectStyleDailyTag(tag)
                guard home.sessionRevision == revision, self.owner == self.effectiveOwnerID.map(String.init) else { return }
                self.applyStyleDailySnapshot(snapshot, id: routeID)
                self.publishQuickActions()
                self.syncCachedSongs(home.cachedSongs, home: home, preferAsync: false)
            } catch is CancellationError {
            } catch {
                guard home.sessionRevision == revision else { return }
                self.container.toasts.show(.error(error.localizedDescription))
            }
        }
    }

    private func restoreCachedDetail(_ id: String) {
        guard let home = account.home, home.userID == effectiveOwnerID,
              owner == effectiveOwnerID.map(String.init) else { return }
        switch PlaylistRouteIdentity(id) {
        case .homePlaylist(let number):
            guard let detail = home.cachedDetail(id: number) else { return }
            applyDetail(detail, id: id, clearError: false)
        case .styleDaily(let styleOwner) where styleOwner == owner:
            guard let snapshot = home.currentStyleDailySnapshot, !snapshot.songs.isEmpty else { return }
            applyStyleDailySnapshot(snapshot, id: id)
        default:
            return
        }
    }
    private func load(_ id: String, complete: Bool = false, loadMore: Bool = false, force: Bool = false) async throws {
        guard let home = account.home, let session = detailLoadSession else { throw CancellationError() }
        restoreCachedDetail(id)
        do {
            switch PlaylistRouteIdentity(id) {
            case .homePlaylist(let number):
                let detail: NeteasePlaylistDetail
                if complete { detail = try await home.completeDetail(id: number) }
                else if loadMore { detail = try await home.loadMoreDetail(id: number) }
                else { detail = try await home.detail(id: number, force: force) }
                guard !Task.isCancelled, detailLoadSession == session else { throw CancellationError() }
                applyDetail(detail, id: id, clearError: true)
            case .daily(let dailyOwner, let date) where dailyOwner == owner:
                guard let snapshot = try await home.loadDailySnapshot(id: date) else {
                    throw NeteaseAccountError.invalidResponse
                }
                guard !Task.isCancelled, detailLoadSession == session else { throw CancellationError() }
                let cover = snapshot.songs.first?.artworkURL.map { artwork($0) }
                    ?? detailLibrary.playlist(id)?.artwork ?? .playlist
                var item = LibraryPlaylistItem(id: id, title: "每日推荐", artwork: cover, sourceOwnerID: owner, subtitle: snapshot.date)
                item.isReadOnlyContent = true
                detailLibrary.setPlaylistDetailReceived(true, for: id)
                loaded[id] = (item, snapshot.songs)
                updateDetail(id, item: item, songs: snapshot.songs, clearError: true)
            case .styleDaily(let styleOwner) where styleOwner == owner:
                let snapshot = try await home.loadStyleDailySnapshot(force: force)
                guard !Task.isCancelled, detailLoadSession == session else { throw CancellationError() }
                applyStyleDailySnapshot(snapshot, id: id)
            default:
                throw NeteaseAccountError.invalidResponse
            }
            syncCachedSongs(home.cachedSongs, home: home, preferAsync: false)
        } catch {
            guard !Task.isCancelled, detailLoadSession == session else { throw CancellationError() }
            if !(error is CancellationError), let item = detailLibrary.playlist(id) {
                detailLibrary.setExternalCollection(item: item, songs: detailLibrary.songs(in: id), error: error.localizedDescription)
            }
            throw error
        }
    }

    fileprivate var detailLoadSession: UUID? {
        guard !account.isLoggingOut, let home = account.home, home.isReady,
              home.userID == effectiveOwnerID, owner == effectiveOwnerID.map(String.init) else { return nil }
        return home.sessionRevision
    }

    fileprivate func canOpenDetail(_ id: String) -> Bool {
        switch PlaylistRouteIdentity(id) {
        case .daily(let snapshotOwner, _), .styleDaily(let snapshotOwner):
            return snapshotOwner == effectiveOwnerID.map(String.init)
        default:
            return true
        }
    }

    private var profileByline: String {
        guard let name = account.profile?.nickname.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else { return "NeoMusic" }
        return "\(name) 的 NeoMusic"
    }

    func destination(for route: LibraryRoute) -> AnyView? {
        guard case .playlist(let id) = route else { return nil }
        let routeIdentity = PlaylistRouteIdentity(id)
        guard routeIdentity.isHomeRoute else { return nil }
        var placeholder = LibraryPlaylistItem(id: id, title: {
            if case .daily = routeIdentity { return "每日推荐" }
            if case .styleDaily = routeIdentity { return "风格推荐" }
            return "播放列表"
        }(), artwork: .playlist)
        placeholder.isReadOnlyContent = true
        if case .homePlaylist(let number) = routeIdentity {
            placeholder.isSubscribed = isPlaylistSubscribed(number)
        }
        if detailLibrary.playlist(id) == nil { detailLibrary.setExternalCollection(item: placeholder, songs: []) }
        restoreCachedDetail(id)
        detailLibrary.unsubscribeOnlinePlaylist = { [weak self] targetID in
            self?.changeCollection(targetID, subscribed: false)
        }
        let container = container
        var actions = ExternalPlaylistActions(addSongs: { [weak self] in
            guard let self else { return }
            self.withCollectionSongs(id) { songs in
                container.playlistLibrary.pendingAddition = .init(songs: songs)
            }
        })
        if case .homePlaylist = routeIdentity {
            actions.toggleFavorite = { [weak self] in self?.retain(id, action: .favorite) }
            actions.togglePin = { [weak self] in self?.retain(id, action: .pin) }
            actions.moveToFolder = { [weak self] in self?.retain(id, action: .folder) }
            actions.collect = { [weak self] in self?.changeCollection(id, subscribed: true) }
        }
        var collection = container.menuActions
        collection.defersQueueNotice = true
        collection.play = { [weak self] _, shuffled in self?.requestPlayback(id, selection: .collection(shuffled: shuffled)) }
        collection.playNext = { [weak self] _ in self?.withCollectionSongs(id) { [weak self] in self?.player.insertNext($0); container.toasts.show(.playingNext) } }
        collection.playLater = { [weak self] _ in self?.withCollectionSongs(id) { [weak self] in self?.player.appendLater($0); container.toasts.show(.addedToQueue) } }
        let featuredByline: String?
        if case .daily = routeIdentity {
            featuredByline = profileByline
        } else {
            featuredByline = nil
        }
        let fallbackRadarTheme: RadarPlaylistTheme?
        let fallbackMemoryDescriptor: NeteaseMemoryPlaylist.Descriptor?
        if case .homePlaylist(let number) = routeIdentity {
            fallbackRadarTheme = radarTheme(for: number)
            if fallbackRadarTheme == nil, let home = account.home {
                let cached = home.cachedDetail(id: number)
                let memoryResource = home.memoryResource(id: number)
                fallbackMemoryDescriptor = NeteaseMemoryPlaylist.parseDescriptor(
                    rawTitle: cached?.playlist.title ?? memoryResource?.title ?? "",
                    creator: cached?.playlist.creator ?? "",
                    blockCode: memoryResource != nil ? NeteaseMemoryPlaylist.blockCode : nil,
                    meta: memoryResource?.memoryMeta,
                    description: cached?.playlist.description,
                    updateFrequency: cached?.playlist.updateFrequency,
                    artistsFallback: home.memoryArtistNames(playlistID: number)
                )
            } else {
                fallbackMemoryDescriptor = nil
            }
        } else {
            fallbackRadarTheme = nil
            fallbackMemoryDescriptor = nil
        }
        let isDaily: Bool
        if case .daily = routeIdentity { isDaily = true } else { isDaily = false }
        let isStyleDaily: Bool
        if case .styleDaily = routeIdentity { isStyleDaily = true } else { isStyleDaily = false }
        let resolvedSongActions = songActions(forPlaylist: id)
        if isStyleDaily {
            return AnyView(StyleDailyDetailScope(
                routeID: id,
                byline: profileByline,
                account: account,
                onSelectTag: { [weak self] tag in self?.switchStyleDailyTag(tag, routeID: id) }
            ) {
                HomeCollectionDetailView(playlistID: id, library: self.detailLibrary, actions: actions, loadsOnlineDetailOnAppearance: false)
                    .modifier(HomeCollectionLifecycle(id: id, integration: self))
                    .environment(\.collectionMenuActions, collection)
                    .environment(\.songMenuActions, resolvedSongActions)
            })
        }
        return AnyView(RadarPlaylistDetailScope(
            playlistID: id,
            library: detailLibrary,
            fallbackTheme: fallbackRadarTheme,
            fallbackMemory: fallbackMemoryDescriptor,
            nickname: account.profile?.nickname,
            disabled: isDaily
        ) {
            HomeCollectionDetailView(playlistID: id, library: self.detailLibrary, actions: actions, loadsOnlineDetailOnAppearance: false)
                .environment(\.isHotChartDetail, false)
                .environment(\.dailyRecommendationByline, featuredByline)
                .modifier(HomeCollectionLifecycle(id: id, integration: self))
                .environment(\.collectionMenuActions, collection).environment(\.songMenuActions, resolvedSongActions)
        })
    }

    func homeFeedSongActions() -> SongMenuActions {
        let container = container
        var songs = container.onlineSongActions(for: .category(.songs), account: account, player: player) { [weak self] in
            self?.showsLogin = true
        }
        songs.addToPlaylist = { [weak self] song in
            guard self?.owner != nil else { self?.showsLogin = true; return }
            container.playlistLibrary.pendingAddition = .init(songs: [song])
        }
        songs.isAsynchronousFavorite = { _ in true }
        songs.toggleFavorite = { [weak self] song in
            guard let self else { return }
            setOnlineLiked(song, liked: !container.resolvingFavorite(song).isFavorite)
        }
        songs.removeFromFavorites = { [weak self] song in
            self?.setOnlineLiked(song, liked: false)
        }
        return songs
    }

    func songActions(forPlaylist id: String) -> SongMenuActions {
        let container = container
        var songs = container.onlineSongActions(for: .playlist(id), account: account, player: player) { [weak self] in
            self?.showsLogin = true
        }
        songs.play = { [weak self] list, index, title in self?.requestRowPlayback(id, list: list, index: index, title: title) }
        songs.playAfterPreparation = songs.play
        songs.addToPlaylist = { [weak self] song in guard self?.owner != nil else { self?.showsLogin = true; return }; container.playlistLibrary.pendingAddition = .init(songs: [song]) }
        songs.isAsynchronousFavorite = { _ in true }
        songs.toggleFavorite = { [weak self] song in
            guard let self else { return }
            setOnlineLiked(song, liked: !container.resolvingFavorite(song).isFavorite)
        }
        songs.removeFromFavorites = { [weak self] song in self?.setOnlineLiked(song, liked: false) }
        return songs
    }

    private func setOnlineLiked(_ song: LibrarySongItem, liked: Bool) {
        guard let owner,
              let number = song.onlineSongID ?? container.catalog.downloadedOnlineSongID?(song.id) else {
            if LibraryNetworkAccess.allowOnlineAction() { showsLogin = true }
            return
        }
        guard song.onlineOwnerID == nil || song.onlineOwnerID == owner else {
            if LibraryNetworkAccess.allowOnlineAction() { container.toasts.show(.error("请登录原网易云账号后重试")) }
            return
        }
        guard let music = account.music, account.restoredPlaybackIdentity == .signedIn(owner) else {
            if LibraryNetworkAccess.allowOnlineAction() { container.toasts.show(.error("账户资料正在恢复，请稍后重试。")) }
            return
        }
        OnlineFavoriteAction.perform(music: music, revision: music.sessionRevision, songID: number,
            liked: liked, toasts: container.toasts, isCurrent: { [self] in
                self.owner == owner && account.restoredPlaybackIdentity == .signedIn(owner)
            })
    }

    func withCollectionSongs(_ id: String, action: @escaping @MainActor ([LibrarySongItem]) -> Void) {
        guard let home = account.home, home.userID == effectiveOwnerID,
              owner == home.userID.map(String.init), !account.isLoggingOut else {
            if LibraryNetworkAccess.allowOnlineAction() { showsLogin = true }
            return
        }
        let songs = detailLibrary.songs(in: id)
        if owner != nil, detailLibrary.hasReceivedPlaylistDetail(for: id), !detailLibrary.onlineHasMore.contains(id) {
            if !songs.isEmpty { action(songs) }
            return
        }
        if LibraryNetworkAccess.isOffline {
            let available = songs.compactMap { song -> LibrarySongItem? in
                if let local = container.downloadedSong(for: song) { return local }
                return owner != nil && player.canPlayOffline(song) ? song : nil
            }
            if available.isEmpty { _ = LibraryNetworkAccess.allowOnlineAction() }
            else { action(available) }
            return
        }
        guard let owner else { showsLogin = true; return }
        let revision = home.sessionRevision
        Task { [weak self] in
            guard let self, home.sessionRevision == revision, self.owner == owner else { return }
            do {
                try await self.load(id, complete: true)
                guard !Task.isCancelled, home.sessionRevision == revision, self.owner == owner,
                      self.effectiveOwnerID.map(String.init) == owner else { return }
                let songs = self.detailLibrary.songs(in: id)
                if !songs.isEmpty { action(songs) }
            } catch is CancellationError {} catch {
                guard !Task.isCancelled, home.sessionRevision == revision, self.owner == owner else { return }
                container.toasts.show(.error(error.localizedDescription))
            }
        }
    }

    private func isPlaylistSubscribed(_ id: Int64) -> Bool {
        guard let owner, account.music?.userID.map(String.init) == owner else { return false }
        return account.music?.playlists.contains { $0.id == id && $0.isSubscribed == true } == true
    }

    private func syncCollectedPlaylists() {
        syncOpenCollectionStates()
    }

    private func changeCollection(_ id: String, subscribed: Bool) {
        guard owner != nil,
              OnlineLibraryIntegration.changePlaylistSubscription(
                  id,
                  subscribed: subscribed,
                  account: account,
                  container: container,
                  onSubscribedChanged: { [weak self] in self?.syncCollectedPlaylists() }
              ) else {
            if LibraryNetworkAccess.allowOnlineAction() { showsLogin = true }
            return
        }
    }

    private enum RetainAction { case favorite, pin, folder }
    private func retain(_ id: String, action: RetainAction) {
        guard let owner, case .homePlaylist(let number) = PlaylistRouteIdentity(id) else {
            if action == .folder || LibraryNetworkAccess.allowOnlineAction() { showsLogin = true }
            return
        }
        guard let home = account.home, home.userID.map(String.init) == owner,
              effectiveOwnerID.map(String.init) == owner, account.music?.userID.map(String.init) == owner else {
            if LibraryNetworkAccess.allowOnlineAction() { container.toasts.show(.error("账户资料正在恢复，请稍后重试。")) }
            return
        }
        let cached = home.cachedDetail(id: number)
        let checkDisk = action != .folder && cached == nil && LibraryNetworkAccess.isOffline
        if action != .folder, !checkDisk {
            guard cached?.isComplete == true || LibraryNetworkAccess.allowOnlineAction() else { return }
            LibraryHaptics.success()
        }
        Task { [weak self] in
            guard let self, self.owner == owner, self.effectiveOwnerID.map(String.init) == owner,
                  home.userID.map(String.init) == owner, self.account.music?.userID.map(String.init) == owner else { return }
            do {
                if checkDisk {
                    let detail = try await home.restoreCachedDetail(id: number)
                    guard self.owner == owner, home.userID.map(String.init) == owner else { return }
                    guard detail?.isComplete == true || LibraryNetworkAccess.allowOnlineAction() else { return }
                    LibraryHaptics.success()
                }
                try await self.load(id, complete: true)
                guard self.owner == owner, self.effectiveOwnerID.map(String.init) == owner, let detail = self.detailLibrary.playlist(id) else { return }
                let stableID = PlaylistRouteIdentity.accountID(owner: owner, playlistID: number)
                var item = container.playlistLibrary.playlist(stableID) ?? LibraryPlaylistItem(id: stableID, title: detail.title, artwork: detail.artwork, sourceOwnerID: owner, subtitle: detail.subtitle)
                item.sourceOwnerID = owner
                container.playlistLibrary.retainOnlinePlaylist(item, songs: self.detailLibrary.songs(in: id))
                withAnimation {
                    switch action {
                    case .favorite: container.playlistLibrary.toggleFavorite(stableID)
                    case .pin: container.playlistLibrary.togglePin(stableID)
                    case .folder: container.playlistLibrary.pendingMove = container.playlistLibrary.playlist(stableID)
                    }
                }
                if let retained = container.playlistLibrary.playlist(stableID) {
                    if var value = self.loaded[id] {
                        value.0.isFavorite = retained.isFavorite; value.0.isPinned = retained.isPinned
                        self.loaded[id] = value; self.updateDetail(id, item: value.0, songs: value.1)
                    }
                    switch action {
                    case .favorite:
                        container.toasts.show(retained.isFavorite ? .favorited : .unfavorited)
                    case .pin:
                        container.toasts.show(retained.isPinned ? .pinned : .unpinned)
                    case .folder: break
                    }
                }
            } catch is CancellationError {} catch { container.toasts.show(.error(error.localizedDescription)) }
        }
    }

    func detailAppeared(_ id: String, pageID: UUID? = nil) {
        if activeRoute != nil, activeRoute != id || activePageID != pageID { cancelPendingPlayback() }
        activeRoute = id
        activePageID = pageID
    }
    func detailDisappeared(_ id: String, pageID: UUID? = nil) {
        guard activeRoute == id, activePageID == pageID, !showsLogin else { return }
        activeRoute = nil
        activePageID = nil
        cancelPendingPlayback()
    }
    func loginSucceeded() {
        showsLogin = false
        resumePendingActions()
    }
    func loginDismissed() {
        showsLogin = false
        cancelPendingNavigationActions()
    }
    func cancelPendingNavigationActions() {
        cancelPendingPlayback()
        pendingFeedPlayback = nil
        pendingQuickAction = nil
        pendingSimilarSeed = nil
        model.quickActionRoute = nil
        model.quickActionPreview = nil
    }

    private func rowSongID(_ song: LibrarySongItem) -> Int64? {
        song.onlineSongID ?? DownloadMusicIntegration.guestDownloadSongID(song.id)
            ?? container.catalog.downloadedOnlineSongID?(song.id)
    }

    private func downloadedTrackForGuest(_ song: LibrarySongItem) -> LibrarySongItem? {
        guard let resolved = container.prepareSongForLibraryAction?(song), resolved.id != song.id else { return nil }
        return resolved
    }

    private func requestRowPlayback(_ id: String, list: [LibrarySongItem], index: Int, title: String) {
        guard list.indices.contains(index) else { return }
        if LibraryNetworkAccess.isOffline, owner == nil {
            cancelPendingNavigationActions()
            let available = list.enumerated().compactMap { entry in
                downloadedTrackForGuest(entry.element).map { (entry.offset, $0) }
            }
            guard let selected = available.firstIndex(where: { $0.0 == index }) else {
                _ = LibraryNetworkAccess.allowOnlineAction()
                return
            }
            player.requestPlay(available.map(\.1), startingAt: selected, from: title, givesFeedback: false)
            return
        }
        let identified = list.enumerated().compactMap { entry in
            rowSongID(entry.element).map { (entry.offset, $0) }
        }
        guard let selected = identified.firstIndex(where: { $0.0 == index }) else {
            container.toasts.show(.error("歌曲已不在当前播放列表，请重试"))
            return
        }
        requestPlayback(id, selection: .rows(songIDs: identified.map(\.1), selectedIndex: selected), givesFeedback: false)
    }

    private func requestPlayback(_ id: String, selection: Pending.Selection, givesFeedback: Bool = true) {
        cancelPendingPlayback()
        pendingQuickAction = nil
        pendingSimilarSeed = nil
        pendingFeedPlayback = nil
        let request = Pending(route: id, pageID: activePageID, selection: selection)
        if LibraryNetworkAccess.isOffline {
            if owner == nil, case .collection(let shuffled) = selection {
                let songs = detailLibrary.songs(in: id).compactMap { downloadedTrackForGuest($0) }
                if !songs.isEmpty {
                    player.requestPlay(songs, from: detailLibrary.playlist(id)?.title ?? "播放列表", shuffled: shuffled, givesFeedback: givesFeedback)
                    return
                }
            }
            guard let owner, loaded[id] != nil else {
                _ = LibraryNetworkAccess.allowOnlineAction()
                return
            }
            playLoadedCollection(request, owner: owner, givesFeedback: givesFeedback)
            return
        }
        if givesFeedback { LibraryHaptics.impact() }
        pending = request
        if owner == nil { showsLogin = true } else { resumePendingPlayback() }
    }
    func cancelPendingPlayback() {
        playbackRevision = UUID(); playbackTask?.cancel(); playbackTask = nil; pending = nil
    }
    private func resumePendingPlayback() {
        guard let request = pending, let userID = authenticatedOwnerID, let session = detailLoadSession,
              activeRoute == request.route, activePageID == request.pageID else { return }
        let owner = String(userID)
        pending = nil
        let revision = playbackRevision
        playbackTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.playbackRevision == revision { self.playbackTask = nil } }
            do {
                if LibraryNetworkAccess.isOffline {
                    guard self.loaded[request.route] != nil else { _ = LibraryNetworkAccess.allowOnlineAction(); return }
                } else if self.loaded[request.route] == nil || self.detailLibrary.onlineHasMore.contains(request.route) {
                    try await self.load(request.route, complete: true)
                }
                guard !Task.isCancelled, revision == self.playbackRevision, self.detailLoadSession == session,
                      self.authenticatedOwnerID == userID, self.activeRoute == request.route,
                      self.activePageID == request.pageID else { return }
                self.playLoadedCollection(request, owner: owner, givesFeedback: false)
            } catch is CancellationError {} catch {
                guard !Task.isCancelled, revision == self.playbackRevision, self.detailLoadSession == session else { return }
                container.toasts.show(.error(error.localizedDescription))
            }
        }
    }

    private func playLoadedCollection(_ request: Pending, owner: String, givesFeedback: Bool) {
        let list = detailLibrary.songs(in: request.route)
        let routeIdentity = PlaylistRouteIdentity(request.route)
        let daily: Bool
        let referenceID: String
        switch routeIdentity {
        case .daily(_, let date):
            daily = true
            referenceID = date
        case .styleDaily:
            daily = true
            referenceID = "style-\(account.home?.currentStyleDailySnapshot?.date ?? "today")"
        case .homePlaylist(let id):
            daily = false
            referenceID = String(id)
        default:
            daily = false
            referenceID = request.route.split(separator: ":").last.map(String.init) ?? request.route
        }
        let reference = PlaybackCollectionReference(kind: daily ? .daily : .onlinePlaylist, id: referenceID, ownerID: owner, title: detailLibrary.playlist(request.route)?.title ?? "播放列表")
        switch request.selection {
        case .rows(let songIDs, let selectedIndex):
            let tracksByID = Dictionary(list.compactMap { song in rowSongID(song).map { ($0, song) } },
                                        uniquingKeysWith: { first, _ in first })
            let resolved = songIDs.enumerated().compactMap { entry in
                tracksByID[entry.element].map { (entry.offset, $0) }
            }
            guard let index = resolved.firstIndex(where: { $0.0 == selectedIndex }) else {
                container.toasts.show(.error("歌曲已不在当前播放列表，请重试"))
                return
            }
            player.requestPlay(resolved.map(\.1), startingAt: index, from: reference.title, collection: reference, givesFeedback: givesFeedback)
        case .collection(let shuffled):
            player.requestPlay(list, from: reference.title, shuffled: shuffled, collection: reference, givesFeedback: givesFeedback)
        }
    }
}

private struct HomeCollectionLifecycle: ViewModifier {
    private struct LoadKey: Equatable {
        let route: String
        let session: UUID?
    }

    let id: String
    let integration: HomeMusicIntegration
    @State private var pageID = UUID()

    func body(content: Content) -> some View {
        if integration.canOpenDetail(id) {
            let session = integration.detailLoadSession
            content
                .task(id: LoadKey(route: id, session: session)) {
                    guard let session, integration.detailLoadSession == session else { return }
                    await integration.detailLibrary.loadOnlinePlaylist?(id)
                }
                .onAppear { integration.detailAppeared(id, pageID: pageID) }
                .onDisappear { integration.detailDisappeared(id, pageID: pageID) }
        } else {
            ContentUnavailableView("每日推荐已不可用", systemImage: "music.note.list",
                                   description: Text("请登录生成这份推荐的网易云账号后再试。"))
        }
    }
}

private struct StyleDailyDetailScope<Content: View>: View {
    let routeID: String
    let byline: String
    let account: NeteaseAccount
    let onSelectTag: (NeteaseStyleTag) -> Void
    @ViewBuilder let content: () -> Content

    private var artistsBackground: Color { Color(.sRGB, red: 107 / 255, green: 67 / 255, blue: 218 / 255) }

    var body: some View {
        let home = account.home
        let tagLabel = home?.styleDailyTagLabel ?? ""
        let caption = tagLabel.isEmpty ? "今天更新" : "当前曲风：\(tagLabel) · 今天更新"
        let style = FeaturedPlaylistDetailStyle(
            byline: byline,
            updateCaption: caption,
            backdrop: HomeMetrics.styleDailyBackdrop,
            artistsBackground: artistsBackground,
            headerArtwork: AnyView(EmptyView()),
            usesRelativeUpdateDate: false,
            allowsCollectAndDownload: false,
            featuredRibbonAction: .styleDailySongs,
            headerAccessory: AnyView(
                StyleDailyTagSwitcherMenu(
                    account: account,
                    onSelectTag: onSelectTag
                )
            )
        )
        content()
            .environment(\.featuredPlaylistDetailStyle, style)
    }
}

private struct StyleDailyTagSwitcherMenu: View {
    let account: NeteaseAccount
    let onSelectTag: (NeteaseStyleTag) -> Void

    private var activeTagIDs: Set<Int64> {
        Set((account.home?.currentStyleDailySnapshot?.activeTags ?? []).map(\.tagID))
    }

    var body: some View {
        let home = account.home
        let categories = home?.styleCategories ?? []
        let activeLabel = home?.styleDailyTagLabel ?? ""
        let isSwitching = home?.isSwitchingStyleTag == true
        let totalTags = categories.reduce(0) { $0 + $1.tags.count }
        let selectedIDs = activeTagIDs

        Group {
            if isSwitching {
                HStack(spacing: 7) {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                    Text(activeLabel.isEmpty ? "正在切换曲风…" : "正在切换…")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.white.opacity(0.18), in: Capsule())
                .overlay {
                    Capsule().strokeBorder(.white.opacity(0.24), lineWidth: 0.75)
                }
            } else {
                Menu {
                    if categories.isEmpty {
                        let fallbackTags = home?.currentStyleDailySnapshot?.activeTags ?? []
                        if fallbackTags.isEmpty {
                            Text("正在载入可选曲风…")
                        } else {
                            ForEach(fallbackTags) { tag in
                                Button {
                                    onSelectTag(tag)
                                } label: {
                                    Label(tag.tagName, systemImage: "checkmark")
                                }
                            }
                        }
                    } else if categories.count == 1 || totalTags <= 16 {
                        ForEach(categories) { category in
                            Section(category.categoryName) {
                                ForEach(category.tags) { tag in
                                    Button {
                                        guard !selectedIDs.contains(tag.tagID) else { return }
                                        onSelectTag(tag)
                                    } label: {
                                        if selectedIDs.contains(tag.tagID) {
                                            Label(tag.tagName, systemImage: "checkmark")
                                        } else {
                                            Text(tag.tagName)
                                        }
                                    }
                                }
                            }
                        }
                    } else {
                        ForEach(categories) { category in
                            let containsActive = category.tags.contains { selectedIDs.contains($0.tagID) }
                            Menu {
                                ForEach(category.tags) { tag in
                                    Button {
                                        guard !selectedIDs.contains(tag.tagID) else { return }
                                        onSelectTag(tag)
                                    } label: {
                                        if selectedIDs.contains(tag.tagID) {
                                            Label(tag.tagName, systemImage: "checkmark")
                                        } else {
                                            Text(tag.tagName)
                                        }
                                    }
                                }
                            } label: {
                                if containsActive {
                                    Label(category.categoryName, systemImage: "checkmark")
                                } else {
                                    Text(category.categoryName)
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.caption.weight(.semibold))
                        Text(activeLabel.isEmpty ? "切换曲风" : "切换曲风 · \(activeLabel)")
                            .font(.subheadline.weight(.semibold))
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2.weight(.bold))
                            .opacity(0.85)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.white.opacity(0.18), in: Capsule())
                    .overlay {
                        Capsule().strokeBorder(.white.opacity(0.24), lineWidth: 0.75)
                    }
                }
                .accessibilityLabel(activeLabel.isEmpty ? "切换风格推荐曲风" : "当前曲风 \(activeLabel)，轻点切换")
            }
        }
        .task {
            await account.home?.ensureStyleCategoriesLoaded()
        }
    }
}
