import FrontAMCore
import FrontAMPages
import SwiftUI
import Synchronization
import UIKit

enum RadarPlaylistTheme: String, CaseIterable, Sendable {
    // 核心雷达（9）
    case privateRadar = "private_radar"
    case newSongRadar = "new_song_radar"
    case timeRadar = "time_radar"
    case treasureRadar = "treasure_radar"
    case fanRadar = "fan_radar"
    case mysteryRadar = "mystery_radar"
    case hotRadar = "hot_radar"
    case nostalgiaRadar = "nostalgia_radar"
    case vipRadar = "vip_radar"
    // 语种私人雷达（4）
    case mandopopRadar = "mandopop_radar"
    case westernRadar = "western_radar"
    case jpopRadar = "jpop_radar"
    case kpopRadar = "kpop_radar"
    // 同源衍生个性歌单（5）
    case youthEcho = "youth_echo"
    case hotComments = "hot_comments"
    case hotFavorites = "hot_favorites"
    case pastFavorites = "past_favorites"
    case weeklyPicks = "weekly_picks"
    // 通用雷达兜底（1）
    case genericRadar = "generic_radar"

    /// 网易云官方雷达/同源衍生个性歌单在不带“雷达”字样且尚未拿到创建者信息时的独立标题别名。
    /// 仅用于非雷达首页栏目拦截，按完整标题或竖线分段精确匹配，避免误伤普通歌单。
    private static let standaloneOfficialRadarTitles: Set<String> = [
        "怀旧精选",
        "青春回声",
        "热评好歌",
        "热门红心",
        "红心好歌",
        "你曾经听过",
        "曾经听过的好歌",
        "本周为你精选",
        "每周精选",
        "反复爱听",
        "反复聆听你爱的歌",
        "重温许久未听",
        "许久未听的好歌"
    ]

    static func matchesOfficialRadarAlias(title: String) -> Bool {
        let stripped = NeteasePlaylistTitle.stripListeningDotPrefix(title)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { return false }
        if stripped.contains("雷达") || standaloneOfficialRadarTitles.contains(stripped) {
            return true
        }
        let segments = stripped.split { $0 == "|" || $0 == "｜" }
            .map { NeteasePlaylistTitle.stripListeningDotPrefix(String($0)).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return segments.contains { standaloneOfficialRadarTitles.contains($0) }
    }

    static func match(title: String, creator: String = "", category: NeteaseHomeCategory? = nil) -> Self? {
        let display = NeteasePlaylistTitle.display(title, creator: creator, category: category)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let isRadarCategory = category == .radarPlaylists
        guard isRadarCategory || display.contains("雷达") else { return nil }

        // 1. 语种私人雷达（优先于“私人雷达”通用词）
        if display.contains("雷达") {
            if display.contains("华语") || display.contains("粤语") { return .mandopopRadar }
            if display.contains("欧美") { return .westernRadar }
            if display.contains("日系") || display.contains("日语") { return .jpopRadar }
            if display.contains("韩系") || display.contains("韩语") { return .kpopRadar }
        }

        // 2. 核心雷达
        if display.contains("新歌雷达") { return .newSongRadar }
        if display.contains("时光雷达") { return .timeRadar }
        if display.contains("宝藏雷达") { return .treasureRadar }
        if display.contains("乐迷雷达") { return .fanRadar }
        if display.contains("神秘雷达") { return .mysteryRadar }
        if display.contains("热点雷达") { return .hotRadar }
        if display.contains("怀旧雷达") { return .nostalgiaRadar }
        if display.contains("会员雷达") || display.contains("VIP雷达") || display.contains("黑胶雷达") {
            return .vipRadar
        }
        if display == "私人雷达" || display == "云音乐私人雷达" || display == "NeoMusic 私人雷达" || display == "你的私人雷达" {
            return .privateRadar
        }

        // 3. 雷达栏目内的同源衍生/宣传语标题（仅限明确来自雷达栏目，避免误伤非雷达栏目的官方歌单）
        if isRadarCategory {
            if display.contains("怀旧") || display.contains("许久未听") || display.contains("重温") {
                return .nostalgiaRadar
            }
            if display.contains("反复爱听") { return .privateRadar }
            if display.contains("青春回声") { return .youthEcho }
            if display.contains("热评好歌") || (display.contains("热评") && display.contains("推荐")) {
                return .hotComments
            }
            if display.contains("热门红心") || display.contains("红心好歌") { return .hotFavorites }
            if display.contains("你曾经听过") || display.contains("曾经听过的好歌") { return .pastFavorites }
            if display.contains("本周为你精选") || display.contains("每周精选") { return .weeklyPicks }
        }

        // 4. 通用雷达兜底（仅限明确来自雷达栏目）
        if isRadarCategory {
            return .genericRadar
        }
        return nil
    }

    var isDerivativePlaylist: Bool {
        switch self {
        case .youthEcho, .hotComments, .hotFavorites, .pastFavorites, .weeklyPicks:
            true
        default:
            false
        }
    }

    var needsDarkTextScrim: Bool {
        paperRGB.perceivedLuminance > 0.55
    }

    struct RGB: Sendable {
        let r: Double
        let g: Double
        let b: Double

        init(hex: UInt32) {
            r = Double((hex >> 16) & 0xFF) / 255.0
            g = Double((hex >> 8) & 0xFF) / 255.0
            b = Double(hex & 0xFF) / 255.0
        }

        init(r: Double, g: Double, b: Double) {
            self.r = r
            self.g = g
            self.b = b
        }

        var uiColor: UIColor { UIColor(red: r, green: g, blue: b, alpha: 1) }
        var color: Color { Color(.sRGB, red: r, green: g, blue: b) }
        var backdrop: AlbumArtworkBackdrop { AlbumArtworkBackdrop(red: r, green: g, blue: b) }
        var perceivedLuminance: Double { 0.2126 * r + 0.7152 * g + 0.0722 * b }
    }

    /// 参照 Apple Music 电台封面的明亮纯色，按色环排布以拉开相邻主题；黑胶雷达保留深灰会员色。
    var paperRGB: RGB {
        switch self {
        case .privateRadar:   RGB(hex: 0xF7532D)
        case .mandopopRadar:  RGB(hex: 0xFF7A45)
        case .timeRadar:      RGB(hex: 0xFF9D00)
        case .nostalgiaRadar: RGB(hex: 0xFFBD00)
        case .hotComments:    RGB(hex: 0x8CCB2E)
        case .newSongRadar:   RGB(hex: 0x2DC75C)
        case .weeklyPicks:    RGB(hex: 0x2FD19B)
        case .treasureRadar:  RGB(hex: 0x1BC6B4)
        case .youthEcho:      RGB(hex: 0x40C5FC)
        case .genericRadar:   RGB(hex: 0x2E9BF2)
        case .fanRadar:       RGB(hex: 0x3456C4)
        case .westernRadar:   RGB(hex: 0x5A5FE6)
        case .pastFavorites:  RGB(hex: 0x6C8EF5)
        case .mysteryRadar:   RGB(hex: 0x8A5CF5)
        case .kpopRadar:      RGB(hex: 0xB160F0)
        case .hotFavorites:   RGB(hex: 0xE055D2)
        case .jpopRadar:      RGB(hex: 0xFF6EB6)
        case .hotRadar:       RGB(hex: 0xFF4F7B)
        case .vipRadar:       RGB(hex: 0x2E3240)
        }
    }

    /// 线条与图形：底色向白色混合一半，色相不变（橙底配奶油色线）；黑胶雷达保留金色。
    var strokeRGB: RGB {
        if self == .vipRadar { return RGB(hex: 0xEDE0BC) }
        let paper = paperRGB
        return RGB(r: (paper.r + 1) / 2, g: (paper.g + 1) / 2, b: (paper.b + 1) / 2)
    }

    var brandRGB: RGB {
        self == .vipRadar ? RGB(hex: 0xF5E9C8) : RGB(hex: 0xFFFFFF)
    }

    /// 详情页正文与其他歌单、专辑同一规则：从封面取色（深浅文字也随之自动决定）。
    var detailBackdrop: AlbumArtworkBackdrop {
        RadarPlaylistBackdrops.backdrop(for: self)
    }

    static let primaryPrivateRadarID: Int64 = 3_136_952_023

    var defaultHeroTitle: String {
        switch self {
        case .privateRadar, .genericRadar: "私人雷达"
        case .newSongRadar: "新歌雷达"
        case .timeRadar: "时光雷达"
        case .treasureRadar: "宝藏雷达"
        case .fanRadar: "乐迷雷达"
        case .mysteryRadar: "神秘雷达"
        case .hotRadar: "热点雷达"
        case .nostalgiaRadar: "怀旧雷达"
        case .vipRadar: "黑胶雷达"
        case .mandopopRadar: "华语私人雷达"
        case .westernRadar: "欧美私人雷达"
        case .jpopRadar: "日系私人雷达"
        case .kpopRadar: "韩系私人雷达"
        case .youthEcho: "青春回声"
        case .hotComments: "热评好歌"
        case .hotFavorites: "热门红心"
        case .pastFavorites: "曾经听过"
        case .weeklyPicks: "本周精选"
        }
    }

    static func heroTheme(
        playlistID: Int64,
        cardTitle: String,
        cardEyebrow: String,
        detailTitle: String?,
        detailCreator: String?,
        category: NeteaseHomeCategory?
    ) -> Self? {
        let isRadarHero = playlistID == primaryPrivateRadarID || cardEyebrow.contains("雷达")
        let effectiveCategory = isRadarHero ? .radarPlaylists : category
        let creator = detailCreator ?? (isRadarHero ? "云音乐私人雷达" : "")
        if let detailTitle,
           let matched = match(title: detailTitle, creator: creator, category: effectiveCategory) {
            if matched == .genericRadar && isRadarHero {
                return .privateRadar
            }
            return matched
        }
        if let matched = match(title: cardTitle, creator: creator, category: effectiveCategory), matched != .genericRadar {
            return matched
        }
        if isRadarHero {
            return .privateRadar
        }
        return match(title: cardEyebrow, creator: creator, category: effectiveCategory)
    }
}

/// 封面是本地绘制的，取色结果按主题缓存一次即可。
enum RadarPlaylistBackdrops {
    private static let cache = Mutex<[RadarPlaylistTheme: AlbumArtworkBackdrop]>([:])

    static func backdrop(for theme: RadarPlaylistTheme) -> AlbumArtworkBackdrop {
        if let cached = cache.withLock({ $0[theme] }) { return cached }
        let cover = RadarPlaylistArtworkRenderer.render(theme: theme, size: 256, includeBadge: true)
        let resolved = cover.cgImage.flatMap(AlbumArtworkBackdrop.extract(from:)) ?? theme.paperRGB.backdrop
        cache.withLock { $0[theme] = resolved }
        return resolved
    }
}

enum RadarPlaylistArtworkStore {
    private static let cacheVersion = "v4"
    static let deferredIDPrefix = "radar-card:"
    private static let verifiedThemes = Mutex<Set<RadarPlaylistTheme>>([])
    @MainActor private static var inFlightCardTasks: [RadarPlaylistTheme: Task<URL, Never>] = [:]
    private static let cacheDirectory: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("NeoMusic/RadarCovers/\(cacheVersion)", isDirectory: true)
    }()

    static func deferredArtworkID(for theme: RadarPlaylistTheme) -> String {
        "\(deferredIDPrefix)\(theme.rawValue)"
    }

    static func theme(forDeferredArtworkID id: String) -> RadarPlaylistTheme? {
        guard id.hasPrefix(deferredIDPrefix) else { return nil }
        let raw = String(id.dropFirst(deferredIDPrefix.count))
        return RadarPlaylistTheme(rawValue: raw)
    }

    static func isRadarArtwork(_ artwork: Artwork) -> Bool {
        switch artwork {
        case .deferred(let id, _):
            return theme(forDeferredArtworkID: id) != nil
        case .file(let url):
            return url.standardizedFileURL.deletingLastPathComponent() == cacheDirectory.standardizedFileURL
        default:
            return false
        }
    }

    static func isRadarArtwork(_ preview: LibraryNavigationPreview) -> Bool {
        if isRadarArtwork(preview.artwork) { return true }
        if let backdropFile = preview.backdropFile, isRadarArtwork(.file(backdropFile)) {
            return true
        }
        return false
    }

    static func targetCardFileURL(for theme: RadarPlaylistTheme) -> URL {
        cacheDirectory.appendingPathComponent("\(theme.rawValue)-card.png")
    }

    static func existingCardFileURL(for theme: RadarPlaylistTheme) -> URL? {
        let fileURL = targetCardFileURL(for: theme)
        if verifiedThemes.withLock({ $0.contains(theme) }) {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                return fileURL
            }
            _ = verifiedThemes.withLock { $0.remove(theme) }
            return nil
        }
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        _ = verifiedThemes.withLock { $0.insert(theme) }
        return fileURL
    }

    @MainActor
    static func cardArtwork(for theme: RadarPlaylistTheme) -> Artwork {
        if let existing = existingCardFileURL(for: theme) {
            return .file(existing)
        }
        prewarmCardFile(for: theme)
        return .deferred(id: deferredArtworkID(for: theme), placeholder: .playlist)
    }

    @MainActor
    static func prewarmCardFile(for theme: RadarPlaylistTheme) {
        guard existingCardFileURL(for: theme) == nil, inFlightCardTasks[theme] == nil else { return }
        _ = startCardRenderTask(for: theme)
    }

    @MainActor
    static func ensureCardFile(for theme: RadarPlaylistTheme) async -> URL {
        if let existing = existingCardFileURL(for: theme) { return existing }
        let task = inFlightCardTasks[theme] ?? startCardRenderTask(for: theme)
        return await task.value
    }

    @MainActor
    private static func startCardRenderTask(for theme: RadarPlaylistTheme) -> Task<URL, Never> {
        let fileURL = targetCardFileURL(for: theme)
        let directory = cacheDirectory
        let deferredID = deferredArtworkID(for: theme)
        let task = Task<URL, Never> { @MainActor in
            let renderedURL = await Self.renderCardFileOffMain(theme: theme, directory: directory, fileURL: fileURL)
            inFlightCardTasks[theme] = nil
            if FileManager.default.fileExists(atPath: renderedURL.path) {
                _ = verifiedThemes.withLock { $0.insert(theme) }
                LocalArtworkImages.registerResolvedArtwork(deferredID, url: renderedURL)
            }
            return renderedURL
        }
        inFlightCardTasks[theme] = task
        return task
    }

    @concurrent
    private static func renderCardFileOffMain(theme: RadarPlaylistTheme, directory: URL, fileURL: URL) async -> URL {
        if FileManager.default.fileExists(atPath: fileURL.path) { return fileURL }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = autoreleasepool {
            RadarPlaylistArtworkRenderer.render(theme: theme, size: 1024, includeBadge: true).pngData()
        }
        if let data {
            try? data.write(to: fileURL, options: .atomic)
        }
        return fileURL
    }

    static func cardFileURL(for theme: RadarPlaylistTheme) -> URL {
        if let existing = existingCardFileURL(for: theme) { return existing }
        let fileURL = targetCardFileURL(for: theme)
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        let data = autoreleasepool {
            RadarPlaylistArtworkRenderer.render(theme: theme, size: 1024, includeBadge: true).pngData()
        }
        if let data {
            try? data.write(to: fileURL, options: .atomic)
            _ = verifiedThemes.withLock { $0.insert(theme) }
        }
        return fileURL
    }

    static func updateCaption(for theme: RadarPlaylistTheme, frequency: String?) -> String {
        let server = frequency?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return server.isEmpty ? (theme == .weeklyPicks ? "每周更新" : "每日更新") : server
    }

    @MainActor
    static func detailStyle(
        for theme: RadarPlaylistTheme,
        nickname: String?,
        creator: String? = nil,
        updateFrequency: String? = nil
    ) -> FeaturedPlaylistDetailStyle {
        let byline: String
        if theme.isDerivativePlaylist {
            let cleanCreator = NeteaseBrandText.display(creator ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            byline = cleanCreator.isEmpty ? "NeoMusic 个性歌单" : cleanCreator
        } else {
            let trimmed = nickname?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            byline = trimmed.isEmpty ? "你的私人雷达" : "\(trimmed) 的私人雷达"
        }
        let updateCaption = Self.updateCaption(for: theme, frequency: updateFrequency)
        return FeaturedPlaylistDetailStyle(
            byline: byline,
            updateCaption: updateCaption,
            backdrop: theme.detailBackdrop,
            artistsBackground: MemoryPlaylistDetailStyleBuilder.artistsBackground(from: theme.detailBackdrop),
            headerArtwork: AnyView(RadarDetailHeroArtwork(theme: theme)),
            heroSquareSize: 312,
            usesRelativeUpdateDate: false,
            allowsCollectAndDownload: true
        )
    }
}

private struct RadarDetailHeroArtwork: View {
    let theme: RadarPlaylistTheme
    @Environment(\.scenePhase) private var scenePhase
    @State private var isAppeared = true
    @State private var loadedHero: (theme: RadarPlaylistTheme, image: UIImage)?

    var body: some View {
        if theme == .privateRadar {
            RadarHeroWaveBackdrop(
                theme: theme,
                isActive: isAppeared && scenePhase != .background,
                centerYFraction: 0.50
            )
            .onAppear { isAppeared = true }
            .onDisappear { isAppeared = false }
        } else {
            let resolved = RadarPlaylistArtworkRenderer.cachedHeroImage(for: theme)
                ?? (loadedHero?.theme == theme ? loadedHero?.image : nil)
            Group {
                if let resolved {
                    Image(uiImage: resolved)
                        .resizable()
                        .scaledToFill()
                } else {
                    theme.paperRGB.color
                }
            }
            .background(theme.paperRGB.color)
            .task(id: theme) {
                guard RadarPlaylistArtworkRenderer.cachedHeroImage(for: theme) == nil else { return }
                let image = await RadarPlaylistArtworkRenderer.loadHeroImage(for: theme)
                guard !Task.isCancelled else { return }
                loadedHero = (theme, image)
            }
        }
    }
}

struct RadarPlaylistDetailScope<Content: View>: View {
    let playlistID: String
    let library: PlaylistLibrary
    let fallbackTheme: RadarPlaylistTheme?
    var fallbackMemory: NeteaseMemoryPlaylist.Descriptor? = nil
    var nickname: String? = nil
    var fallbackCreator: String? = nil
    var fallbackUpdateFrequency: String? = nil
    let disabled: Bool
    var preservesOriginalArtwork: Bool = false
    @ViewBuilder let content: () -> Content
    @Environment(NeteaseAccount.self) private var account: NeteaseAccount?
    @Environment(\.libraryNavigationPreview) private var navigationPreview

    private var previewPreservesOriginalArtwork: Bool {
        guard let preview = navigationPreview else { return false }
        let matchesRoute: Bool
        switch preview.route {
        case .playlist(let id), .downloadedPlaylist(let id):
            matchesRoute = id == playlistID
        default:
            matchesRoute = false
        }
        guard matchesRoute else { return false }
        return !RadarPlaylistArtworkStore.isRadarArtwork(preview)
    }

    var body: some View {
        let routeIdentity = PlaylistRouteIdentity(playlistID)
        let playlistNumber = routeIdentity.onlinePlaylistNumber
        let cachedHomePlaylist = playlistNumber.flatMap { account?.home?.cachedDetail(id: $0)?.playlist }
        let musicPlaylist = playlistNumber.flatMap { number in
            account?.music?.playlists.first { $0.id == number }
        }
        let item = library.playlist(playlistID)
        let suppressesRadarStyle = disabled || preservesOriginalArtwork || previewPreservesOriginalArtwork
        let resolvedTheme: RadarPlaylistTheme? = {
            guard !suppressesRadarStyle else { return nil }
            let resolvedCategory = playlistNumber.flatMap {
                account?.home?.officialPlaylistCategory(id: $0)
            }
            if let item,
               let matched = RadarPlaylistTheme.match(title: item.title, creator: item.subtitle ?? "", category: resolvedCategory) {
                if matched == .genericRadar, let fallbackTheme, fallbackTheme != .genericRadar {
                    return fallbackTheme
                }
                return matched
            }
            return fallbackTheme
        }()
        let itemSubtitle: String? = (!routeIdentity.isHomeRoute || library.hasReceivedPlaylistDetail(for: playlistID))
            ? item?.subtitle
            : nil
        let resolvedCreator: String? = [
            cachedHomePlaylist?.creator,
            musicPlaylist?.creator,
            itemSubtitle,
            fallbackCreator
        ].compactMap { value in
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }.first
        let resolvedUpdateFrequency: String? = [
            cachedHomePlaylist?.updateFrequency,
            musicPlaylist?.updateFrequency,
            fallbackUpdateFrequency
        ].compactMap { value in
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }.first
        let resolvedNickname = nickname ?? account?.profile?.nickname
        let radarStyle = resolvedTheme.map {
            RadarPlaylistArtworkStore.detailStyle(
                for: $0,
                nickname: resolvedNickname,
                creator: resolvedCreator,
                updateFrequency: resolvedUpdateFrequency
            )
        }
        MemoryPlaylistDetailScope(
            playlistID: playlistID,
            library: library,
            fallbackDescriptor: fallbackMemory,
            disabled: disabled,
            overrideStyle: radarStyle,
            content: content
        )
    }
}
