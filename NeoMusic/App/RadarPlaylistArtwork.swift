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

    private static let dedicatedRadarCreators: Set<String> = [
        "云音乐私人雷达", "NeoMusic 私人雷达"
    ]

    private static let radarCreators: Set<String> = [
        "云音乐私人雷达", "云音乐官方歌单", "云音乐VIP",
        "NeoMusic 私人雷达", "NeoMusic 官方歌单", "NeoMusic VIP"
    ]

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
        let cleanCreator = creator.trimmingCharacters(in: .whitespacesAndNewlines)
        let isRadarSource = category == .radarPlaylists || radarCreators.contains(cleanCreator)
        guard isRadarSource || display.contains("雷达") else { return nil }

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

        // 3. 同源衍生个性歌单及官方雷达宣传语标题（限定官方/雷达来源，避免误伤自建歌单）
        if isRadarSource {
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

        // 4. 通用雷达兜底
        if category == .radarPlaylists || dedicatedRadarCreators.contains(cleanCreator) || (isRadarSource && display.contains("雷达")) {
            return .genericRadar
        }
        return nil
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
        let creator = detailCreator ?? (cardEyebrow.contains("雷达") ? "云音乐私人雷达" : "")
        if let detailTitle,
           let matched = match(title: detailTitle, creator: creator, category: category) {
            if matched == .genericRadar && (playlistID == primaryPrivateRadarID || cardEyebrow.contains("雷达")) {
                return .privateRadar
            }
            return matched
        }
        if let matched = match(title: cardTitle, creator: creator, category: category), matched != .genericRadar {
            return matched
        }
        if playlistID == primaryPrivateRadarID || cardEyebrow.contains("雷达") {
            return .privateRadar
        }
        return match(title: cardEyebrow, creator: creator, category: category)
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
    private static let cacheVersion = "v3"
    private static let cacheDirectory: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("NeoMusic/RadarCovers/\(cacheVersion)", isDirectory: true)
    }()

    static func cardArtwork(for theme: RadarPlaylistTheme) -> Artwork {
        .file(cardFileURL(for: theme))
    }

    static func cardFileURL(for theme: RadarPlaylistTheme) -> URL {
        let fileURL = cacheDirectory.appendingPathComponent("\(theme.rawValue)-card.png")
        if FileManager.default.fileExists(atPath: fileURL.path) {
            return fileURL
        }
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        let image = RadarPlaylistArtworkRenderer.render(theme: theme, size: 1024, includeBadge: true)
        if let data = image.pngData() {
            try? data.write(to: fileURL, options: .atomic)
        }
        return fileURL
    }

    @MainActor
    static func detailStyle(for theme: RadarPlaylistTheme, nickname: String?) -> FeaturedPlaylistDetailStyle {
        let trimmed = nickname?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let byline = trimmed.isEmpty ? "你的私人雷达" : "\(trimmed) 的私人雷达"
        return FeaturedPlaylistDetailStyle(
            byline: byline,
            updateCaption: theme == .weeklyPicks ? "每周更新" : "每日更新",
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
            Image(uiImage: RadarPlaylistArtworkRenderer.heroImage(for: theme))
                .resizable()
                .scaledToFill()
                .background(theme.paperRGB.color)
        }
    }
}

struct RadarPlaylistDetailScope<Content: View>: View {
    let playlistID: String
    let library: PlaylistLibrary
    let fallbackTheme: RadarPlaylistTheme?
    var fallbackMemory: NeteaseMemoryPlaylist.Descriptor? = nil
    var nickname: String? = nil
    let disabled: Bool
    @ViewBuilder let content: () -> Content
    @Environment(NeteaseAccount.self) private var account: NeteaseAccount?

    var body: some View {
        let resolvedTheme: RadarPlaylistTheme? = {
            guard !disabled else { return nil }
            let resolvedCategory = PlaylistRouteIdentity(playlistID).onlinePlaylistNumber.flatMap {
                account?.home?.officialPlaylistCategory(id: $0)
            }
            if let item = library.playlist(playlistID),
               let matched = RadarPlaylistTheme.match(title: item.title, creator: item.subtitle ?? "", category: resolvedCategory) {
                if matched == .genericRadar, let fallbackTheme, fallbackTheme != .genericRadar {
                    return fallbackTheme
                }
                return matched
            }
            return fallbackTheme
        }()
        let resolvedNickname = nickname ?? account?.profile?.nickname
        if let resolvedTheme {
            content()
                .environment(\.featuredPlaylistDetailStyle,
                             RadarPlaylistArtworkStore.detailStyle(for: resolvedTheme, nickname: resolvedNickname))
        } else {
            MemoryPlaylistDetailScope(
                playlistID: playlistID,
                library: library,
                fallbackDescriptor: fallbackMemory,
                disabled: disabled,
                content: content
            )
        }
    }
}

enum RadarPlaylistArtworkRenderer {
    private static let lineWidth: CGFloat = 14
    private static let tau: CGFloat = .pi * 2
    @MainActor private static var heroCache: [RadarPlaylistTheme: UIImage] = [:]

    @MainActor static func heroImage(for theme: RadarPlaylistTheme) -> UIImage {
        if let cached = heroCache[theme] {
            return cached
        }
        // 与卡片封面保持完全一致的 1:1 图案比例与线宽（仅去掉右上角标），保证 Zoom 转场逐像素连贯
        let rendered = render(theme: theme, size: 1024, includeBadge: false)
        heroCache[theme] = rendered
        return rendered
    }

    static func render(theme: RadarPlaylistTheme, size: CGFloat, includeBadge: Bool) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format)
        return renderer.image { context in
            let cg = context.cgContext
            cg.saveGState()
            cg.scaleBy(x: size / 1000, y: size / 1000)

            setupPaper(cg, paper: theme.paperRGB.uiColor, stroke: theme.strokeRGB.uiColor, lineWidth: lineWidth)
            drawMotif(theme, in: cg, lineWidth: lineWidth)

            if includeBadge {
                drawBadge(in: cg, color: theme.brandRGB.uiColor)
            }
            cg.restoreGState()
        }
    }

    private static func setupPaper(_ cg: CGContext, paper: UIColor, stroke: UIColor, lineWidth: CGFloat) {
        cg.setFillColor(paper.cgColor)
        cg.fill(CGRect(x: 0, y: 0, width: 1000, height: 1000))
        setupStroke(cg, stroke: stroke, lineWidth: lineWidth)
    }

    private static func setupStroke(_ cg: CGContext, stroke: UIColor, lineWidth: CGFloat) {
        cg.setStrokeColor(stroke.cgColor)
        cg.setLineWidth(lineWidth)
        cg.setLineCap(.round)
        cg.setLineJoin(.round)
        cg.setLineDash(phase: 0, lengths: [])
    }

    private static func drawBadge(in cg: CGContext, color: UIColor) {
        cg.saveGState()
        cg.translateBy(x: 944, y: 46)
        cg.scaleBy(x: 1.08, y: 1.0)
        let font = UIFont.systemFont(ofSize: 40, weight: .bold)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color
        ]
        let text = "NeoMusic" as NSString
        let textSize = text.size(withAttributes: attrs)
        text.draw(at: CGPoint(x: -textSize.width, y: 0), withAttributes: attrs)
        cg.restoreGState()
    }

    private static func strokeRoundRect(_ cg: CGContext, x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, r: CGFloat) {
        let rr = min(r, w / 2, h / 2)
        let path = UIBezierPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: rr)
        cg.addPath(path.cgPath)
        cg.strokePath()
    }

    private static func makeConcaveStar4Path(cx: CGFloat, cy: CGFloat, R: CGFloat, pinch: CGFloat = 0.24) -> CGPath {
        let path = CGMutablePath()
        for i in 0..<4 {
            let a0 = -CGFloat.pi / 2 + CGFloat(i) * (CGFloat.pi / 2)
            let a1 = a0 + CGFloat.pi / 2
            let am = a0 + CGFloat.pi / 4
            let x0 = cx + R * cos(a0), y0 = cy + R * sin(a0)
            let x1 = cx + R * cos(a1), y1 = cy + R * sin(a1)
            let rc = R * pinch * sqrt(2)
            let xm = cx + rc * cos(am), ym = cy + rc * sin(am)
            if i == 0 { path.move(to: CGPoint(x: x0, y: y0)) }
            path.addQuadCurve(to: CGPoint(x: x1, y: y1), control: CGPoint(x: xm, y: ym))
        }
        path.closeSubpath()
        return path
    }

    private static func drawMotif(_ theme: RadarPlaylistTheme, in cg: CGContext, lineWidth lw: CGFloat) {
        let paper = theme.paperRGB.uiColor
        let stroke = theme.strokeRGB.uiColor

        switch theme {
        case .privateRadar:
            for r in [CGFloat(144), 272, 400] {
                cg.addArc(center: CGPoint(x: 500, y: 508), radius: r, startAngle: 0, endAngle: tau, clockwise: false)
                cg.strokePath()
            }

        case .newSongRadar:
            cg.saveGState()
            cg.setLineJoin(.miter)
            cg.setMiterLimit(6)
            cg.addPath(makeConcaveStar4Path(cx: 500, cy: 508, R: 408, pinch: 0.24))
            cg.strokePath()
            cg.restoreGState()

        case .timeRadar:
            let path = CGMutablePath()
            path.move(to: CGPoint(x: 500, y: 508))
            path.addCurve(to: CGPoint(x: 500, y: 114), control1: CGPoint(x: 792, y: 312), control2: CGPoint(x: 775, y: 114))
            path.addCurve(to: CGPoint(x: 500, y: 508), control1: CGPoint(x: 225, y: 114), control2: CGPoint(x: 208, y: 312))
            path.addCurve(to: CGPoint(x: 500, y: 902), control1: CGPoint(x: 792, y: 704), control2: CGPoint(x: 775, y: 902))
            path.addCurve(to: CGPoint(x: 500, y: 508), control1: CGPoint(x: 225, y: 902), control2: CGPoint(x: 208, y: 704))
            path.closeSubpath()
            cg.addPath(path)
            cg.strokePath()

        case .treasureRadar:
            let topY: CGFloat = 195, midY: CGFloat = 395, botY: CGFloat = 885
            let topL: CGFloat = 290, topR: CGFloat = 710, midL: CGFloat = 112, midR: CGFloat = 888
            cg.beginPath()
            cg.move(to: CGPoint(x: topL, y: topY))
            cg.addLine(to: CGPoint(x: topR, y: topY))
            cg.addLine(to: CGPoint(x: midR, y: midY))
            cg.addLine(to: CGPoint(x: 500, y: botY))
            cg.addLine(to: CGPoint(x: midL, y: midY))
            cg.closePath()
            cg.strokePath()

            cg.beginPath()
            cg.move(to: CGPoint(x: midL, y: midY)); cg.addLine(to: CGPoint(x: midR, y: midY))
            cg.move(to: CGPoint(x: topL, y: topY)); cg.addLine(to: CGPoint(x: 355, y: midY)); cg.addLine(to: CGPoint(x: 500, y: botY))
            cg.move(to: CGPoint(x: topR, y: topY)); cg.addLine(to: CGPoint(x: 645, y: midY)); cg.addLine(to: CGPoint(x: 500, y: botY))
            cg.move(to: CGPoint(x: 355, y: midY)); cg.addLine(to: CGPoint(x: 500, y: topY)); cg.addLine(to: CGPoint(x: 645, y: midY))
            cg.strokePath()

        case .fanRadar:
            cg.addArc(center: CGPoint(x: 358, y: 508), radius: 256, startAngle: 0, endAngle: tau, clockwise: false)
            cg.strokePath()
            cg.addArc(center: CGPoint(x: 642, y: 508), radius: 256, startAngle: 0, endAngle: tau, clockwise: false)
            cg.strokePath()

        case .mysteryRadar:
            // B 不可能三角（彭罗斯三角）
            let u: CGFloat = 110, cx: CGFloat = 500, cy: CGFloat = 588
            cg.saveGState()
            cg.setLineJoin(.miter)
            cg.setMiterLimit(6)
            let basePts: [(CGFloat, CGFloat)] = [
                (-1.0, 0.57735),
                (0.5, -2.02073),
                (3.0, 2.30940),
                (-3.0, 2.30940),
                (-3.5, 1.44338)
            ]
            for k in 0..<3 {
                let ang = CGFloat(k) * tau / 3
                let c = cos(ang), s = sin(ang)
                cg.beginPath()
                for (idx, pt) in basePts.enumerated() {
                    let rx = (pt.0 * c - pt.1 * s) * u + cx
                    let ry = (pt.0 * s + pt.1 * c) * u + cy
                    if idx == 0 { cg.move(to: CGPoint(x: rx, y: ry)) }
                    else { cg.addLine(to: CGPoint(x: rx, y: ry)) }
                }
                cg.strokePath()
            }
            cg.restoreGState()

        case .hotRadar:
            cg.saveGState()
            cg.setLineJoin(.miter)
            cg.setMiterLimit(6)
            cg.beginPath()
            cg.move(to: CGPoint(x: 495, y: 175))
            cg.addLine(to: CGPoint(x: 805, y: 175))
            cg.addLine(to: CGPoint(x: 560, y: 482))
            cg.addLine(to: CGPoint(x: 795, y: 482))
            cg.addLine(to: CGPoint(x: 235, y: 880))
            cg.addLine(to: CGPoint(x: 445, y: 552))
            cg.addLine(to: CGPoint(x: 205, y: 552))
            cg.closePath()
            cg.strokePath()
            cg.restoreGState()

        case .nostalgiaRadar:
            // A 极简复古磁带
            strokeRoundRect(cg, x: 104, y: 244, w: 792, h: 528, r: 68)
            cg.beginPath()
            cg.move(to: CGPoint(x: 256, y: 772))
            cg.addLine(to: CGPoint(x: 304, y: 672))
            cg.addLine(to: CGPoint(x: 696, y: 672))
            cg.addLine(to: CGPoint(x: 744, y: 772))
            cg.strokePath()
            strokeRoundRect(cg, x: 212, y: 366, w: 576, h: 204, r: 102)
            cg.addArc(center: CGPoint(x: 320, y: 468), radius: 56, startAngle: 0, endAngle: tau, clockwise: false)
            cg.strokePath()
            cg.addArc(center: CGPoint(x: 680, y: 468), radius: 56, startAngle: 0, endAngle: tau, clockwise: false)
            cg.strokePath()

        case .vipRadar:
            // B 极简皇冠
            cg.saveGState()
            cg.setLineJoin(.miter)
            cg.setMiterLimit(6)
            cg.beginPath()
            cg.move(to: CGPoint(x: 212, y: 705))
            cg.addLine(to: CGPoint(x: 132, y: 295))
            cg.addLine(to: CGPoint(x: 344, y: 505))
            cg.addLine(to: CGPoint(x: 500, y: 198))
            cg.addLine(to: CGPoint(x: 656, y: 505))
            cg.addLine(to: CGPoint(x: 868, y: 295))
            cg.addLine(to: CGPoint(x: 788, y: 705))
            cg.closePath()
            cg.strokePath()
            cg.beginPath()
            cg.move(to: CGPoint(x: 224, y: 804))
            cg.addLine(to: CGPoint(x: 776, y: 804))
            cg.strokePath()
            cg.restoreGState()

        case .mandopopRadar:
            // C 如意盘长结
            let a: CGFloat = 104
            cg.saveGState()
            cg.translateBy(x: 500, y: 508)
            cg.rotate(by: .pi / 4)
            cg.beginPath()
            cg.addArc(center: CGPoint(x: 2 * a, y: -2 * a), radius: a, startAngle: .pi / 2, endAngle: -.pi, clockwise: true)
            cg.addArc(center: CGPoint(x: 2 * a, y: 2 * a), radius: a, startAngle: .pi, endAngle: -.pi / 2, clockwise: true)
            cg.addArc(center: CGPoint(x: -2 * a, y: 2 * a), radius: a, startAngle: -.pi / 2, endAngle: 0, clockwise: true)
            cg.addArc(center: CGPoint(x: -2 * a, y: -2 * a), radius: a, startAngle: 0, endAngle: .pi / 2, clockwise: true)
            cg.closePath()
            cg.strokePath()
            cg.restoreGState()

        case .westernRadar:
            // B 大西洋罗盘星
            let cx: CGFloat = 500, cy: CGFloat = 508, R: CGFloat = 416, w: CGFloat = 62, rc: CGFloat = 272
            let gap: CGFloat = 0.145
            for k in 0..<4 {
                let a0 = CGFloat(k) * (.pi / 2) + gap
                let a1 = CGFloat(k + 1) * (.pi / 2) - gap
                cg.addArc(center: CGPoint(x: cx, y: cy), radius: rc, startAngle: a0, endAngle: a1, clockwise: false)
                cg.strokePath()
            }
            cg.saveGState()
            cg.setLineJoin(.miter)
            cg.setMiterLimit(8)
            cg.beginPath()
            cg.move(to: CGPoint(x: cx, y: cy - R))
            cg.addLine(to: CGPoint(x: cx + w, y: cy - w))
            cg.addLine(to: CGPoint(x: cx + R, y: cy))
            cg.addLine(to: CGPoint(x: cx + w, y: cy + w))
            cg.addLine(to: CGPoint(x: cx, y: cy + R))
            cg.addLine(to: CGPoint(x: cx - w, y: cy + w))
            cg.addLine(to: CGPoint(x: cx - R, y: cy))
            cg.addLine(to: CGPoint(x: cx - w, y: cy - w))
            cg.closePath()
            cg.strokePath()
            cg.restoreGState()

        case .jpopRadar:
            // B 纯圆弧五瓣花
            let cx: CGFloat = 500, cy: CGFloat = 514, d: CGFloat = 224, rp: CGFloat = 168, beta: CGFloat = 1.5290
            cg.beginPath()
            for k in 0..<5 {
                let a = -.pi / 2 + CGFloat(k) * tau / 5
                cg.addArc(center: CGPoint(x: cx + d * cos(a), y: cy + d * sin(a)),
                          radius: rp, startAngle: a - beta, endAngle: a + beta, clockwise: false)
            }
            cg.closePath()
            cg.strokePath()
            cg.addArc(center: CGPoint(x: cx, y: cy), radius: 74, startAngle: 0, endAngle: tau, clockwise: false)
            cg.strokePath()

        case .kpopRadar:
            // C Y2K 立体双星轨（无缝穿插）
            let cx: CGFloat = 500, cy: CGFloat = 508, rx: CGFloat = 422, ry: CGFloat = 166, tilt: CGFloat = 0.56
            let paramT: (CGFloat) -> CGFloat = { phi in atan2(sin(phi) / ry, cos(phi) / rx) }

            func makeEllipseSegment(angle: CGFloat, t0: CGFloat, t1: CGFloat) -> CGPath {
                let raw = CGMutablePath()
                raw.addArc(center: .zero, radius: rx, startAngle: t0, endAngle: t1, clockwise: false)
                var xform = CGAffineTransform(translationX: cx, y: cy)
                    .rotated(by: angle)
                    .scaledBy(x: 1, y: ry / rx)
                return raw.copy(using: &xform) ?? raw
            }

            func drawSeg(angle: CGFloat, t0: CGFloat, t1: CGFloat, mask: Bool) {
                let path = makeEllipseSegment(angle: angle, t0: t0, t1: t1)
                if mask {
                    cg.saveGState()
                    cg.setLineCap(.butt)
                    cg.setStrokeColor(paper.cgColor)
                    cg.setLineWidth(lw * 2.8)
                    cg.addPath(path)
                    cg.strokePath()
                    cg.restoreGState()
                }
                cg.saveGState()
                cg.setLineCap(.round)
                cg.setStrokeColor(stroke.cgColor)
                cg.setLineWidth(lw)
                cg.addPath(path)
                cg.strokePath()
                cg.restoreGState()
            }

            drawSeg(angle: -tilt, t0: 0, t1: tau, mask: false)
            drawSeg(angle: tilt, t0: 0, t1: tau, mask: false)

            let dt: CGFloat = 0.16
            for worldA in [-CGFloat.pi / 2, CGFloat.pi / 2] {
                let t = paramT(worldA - tilt)
                drawSeg(angle: tilt, t0: t - dt, t1: t + dt, mask: true)
            }
            for worldA in [CGFloat(0), CGFloat.pi] {
                let t = paramT(worldA + tilt)
                drawSeg(angle: -tilt, t0: t - dt, t1: t + dt, mask: true)
            }

            cg.saveGState()
            cg.setFillColor(paper.cgColor)
            cg.addArc(center: CGPoint(x: cx, y: cy), radius: 74, startAngle: 0, endAngle: tau, clockwise: false)
            cg.drawPath(using: .fillStroke)
            cg.restoreGState()

        case .youthEcho:
            // C 圆润折角立体纸飞机
            let ox: CGFloat = 496, oy: CGFloat = 496
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + (x - 500), y: oy + (y - 500)) }
            let N = pt(864, 196), WL = pt(116, 434), C1 = pt(346, 574)
            let K = pt(372, 772), C2 = pt(426, 642), WR = pt(646, 882)
            let dx1 = N.x - K.x, dy1 = N.y - K.y
            let dx2 = WR.x - C2.x, dy2 = WR.y - C2.y
            let denom = dx1 * dy2 - dy1 * dx2
            let t = ((C2.x - K.x) * dy2 - (C2.y - K.y) * dx2) / denom
            let U = CGPoint(x: K.x + t * dx1, y: K.y + t * dy1)

            cg.saveGState()
            cg.setLineJoin(.round)
            cg.setLineCap(.round)
            // Left wing
            cg.beginPath(); cg.move(to: N); cg.addLine(to: WL); cg.addLine(to: C1); cg.closePath(); cg.strokePath()
            // Right wing
            cg.beginPath(); cg.move(to: N); cg.addLine(to: C2); cg.addLine(to: WR); cg.closePath(); cg.strokePath()
            // Center 3D occluded keel
            cg.beginPath(); cg.move(to: C1); cg.addLine(to: K); cg.addLine(to: U); cg.strokePath()
            cg.beginPath(); cg.move(to: K); cg.addLine(to: C2); cg.strokePath()
            cg.restoreGState()

        case .hotComments:
            let cx: CGFloat = 508, cy: CGFloat = 486, rx: CGFloat = 386, ry: CGFloat = 338
            let aStart: CGFloat = 2.38, aEnd: CGFloat = 1.84
            let arcRaw = CGMutablePath()
            arcRaw.addArc(center: .zero, radius: rx, startAngle: aStart, endAngle: aEnd, clockwise: false)
            var xform = CGAffineTransform(translationX: cx, y: cy).scaledBy(x: 1, y: ry / rx)
            let bubble = CGMutablePath()
            if let transformed = arcRaw.copy(using: &xform) {
                bubble.addPath(transformed)
            }
            bubble.addQuadCurve(to: CGPoint(x: 178, y: 882), control: CGPoint(x: 285, y: 878))
            bubble.addQuadCurve(to: CGPoint(x: cx + rx * cos(aStart), y: cy + ry * sin(aStart)),
                                control: CGPoint(x: 222, y: 800))
            bubble.closeSubpath()
            cg.addPath(bubble)
            cg.strokePath()

        case .hotFavorites:
            drawSolidHeart(in: cg)

        case .pastFavorites:
            drawDashedHeart(in: cg)

        case .weeklyPicks:
            // A 七日连续声波
            cg.beginPath()
            cg.move(to: CGPoint(x: 92, y: 508))
            cg.addLine(to: CGPoint(x: 116, y: 508))
            cg.addArc(center: CGPoint(x: 116, y: 472), radius: 36, startAngle: .pi / 2, endAngle: 0, clockwise: true)
            cg.addArc(center: CGPoint(x: 210, y: 330), radius: 58, startAngle: .pi, endAngle: 0, clockwise: false)
            cg.addArc(center: CGPoint(x: 326, y: 736), radius: 58, startAngle: .pi, endAngle: 0, clockwise: true)
            cg.addArc(center: CGPoint(x: 442, y: 186), radius: 58, startAngle: .pi, endAngle: 0, clockwise: false)
            cg.addArc(center: CGPoint(x: 558, y: 824), radius: 58, startAngle: .pi, endAngle: 0, clockwise: true)
            cg.addArc(center: CGPoint(x: 674, y: 248), radius: 58, startAngle: .pi, endAngle: 0, clockwise: false)
            cg.addArc(center: CGPoint(x: 790, y: 686), radius: 58, startAngle: .pi, endAngle: 0, clockwise: true)
            cg.addArc(center: CGPoint(x: 884, y: 544), radius: 36, startAngle: .pi, endAngle: -.pi / 2, clockwise: false)
            cg.addLine(to: CGPoint(x: 908, y: 508))
            cg.strokePath()

        case .genericRadar:
            // B 极简声呐广播塔
            let cx: CGFloat = 500, ny: CGFloat = 376, nr: CGFloat = 44
            cg.addArc(center: CGPoint(x: cx, y: ny), radius: nr, startAngle: 0, endAngle: tau, clockwise: false)
            cg.strokePath()

            for r in [CGFloat(162), 290] {
                cg.addArc(center: CGPoint(x: cx, y: ny), radius: r, startAngle: -0.78, endAngle: 0.78, clockwise: false)
                cg.strokePath()
                cg.addArc(center: CGPoint(x: cx, y: ny), radius: r, startAngle: .pi - 0.78, endAngle: .pi + 0.78, clockwise: false)
                cg.strokePath()
            }

            let aLeg: CGFloat = 0.42
            let lx0 = cx - nr * sin(aLeg), ly0 = ny + nr * cos(aLeg)
            let rx0 = cx + nr * sin(aLeg), ry0 = ny + nr * cos(aLeg)
            let baseY: CGFloat = 856, lx1: CGFloat = 338, rx1: CGFloat = 662
            func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }

            cg.beginPath()
            cg.move(to: CGPoint(x: lx0, y: ly0)); cg.addLine(to: CGPoint(x: lx1, y: baseY))
            cg.move(to: CGPoint(x: rx0, y: ry0)); cg.addLine(to: CGPoint(x: rx1, y: baseY))
            cg.move(to: CGPoint(x: lerp(lx0, lx1, 0.46), y: lerp(ly0, baseY, 0.46)))
            cg.addLine(to: CGPoint(x: lerp(rx0, rx1, 0.46), y: lerp(ry0, baseY, 0.46)))
            cg.move(to: CGPoint(x: lerp(lx0, lx1, 0.76), y: lerp(ly0, baseY, 0.76)))
            cg.addLine(to: CGPoint(x: lerp(rx0, rx1, 0.76), y: lerp(ry0, baseY, 0.76)))
            cg.move(to: CGPoint(x: 268, y: baseY)); cg.addLine(to: CGPoint(x: 732, y: baseY))
            cg.strokePath()
        }
    }

    private static func drawSolidHeart(in cg: CGContext) {
        let cxL: CGFloat = 302, cxR: CGFloat = 698, cy: CGFloat = 360, r: CGFloat = 212
        let bx: CGFloat = 500, by: CGFloat = 884
        let dyCleft = -sqrt(r * r - 198 * 198)
        let aCleftR = atan2(dyCleft, -198)
        let aCleftL = atan2(dyCleft, 198)
        let D = hypot(bx - cxR, by - cy)
        let alpha = acos(r / D)
        let aTanR = atan2(by - cy, bx - cxR) - alpha
        let aTanL = atan2(by - cy, bx - cxL) + alpha

        cg.saveGState()
        cg.setLineJoin(.miter)
        cg.setMiterLimit(6)
        cg.beginPath()
        cg.addArc(center: CGPoint(x: cxR, y: cy), radius: r, startAngle: aCleftR, endAngle: aTanR, clockwise: false)
        cg.addLine(to: CGPoint(x: bx, y: by))
        cg.addLine(to: CGPoint(x: cxL + r * cos(aTanL), y: cy + r * sin(aTanL)))
        cg.addArc(center: CGPoint(x: cxL, y: cy), radius: r, startAngle: aTanL, endAngle: aCleftL, clockwise: false)
        cg.closePath()
        cg.strokePath()
        cg.restoreGState()
    }

    private static func drawDashedHeart(in cg: CGContext) {
        let r: CGFloat = 212
        let dyCleft = -sqrt(r * r - 198 * 198)
        let aCleftR = atan2(dyCleft, -198)
        let D: CGFloat = hypot(CGFloat(500 - 698), CGFloat(884 - 360))
        let alpha = acos(r / D)
        let aTanR = atan2(CGFloat(884 - 360), CGFloat(500 - 698)) - alpha
        let arcLen = r * (aTanR - aCleftR)
        let segLen = sqrt(D * D - r * r)
        let halfLen = arcLen + segLen
        let pitch = halfLen / 9
        let dash = pitch * 0.60, gap = pitch - dash

        func strokeHalf(_ side: CGFloat) {
            let cx = 500 + side * 198, cy: CGFloat = 360, bx: CGFloat = 500, by: CGFloat = 884
            let aCleft = atan2(dyCleft, -side * 198)
            let phi = atan2(by - cy, bx - cx)
            let aTan = phi - side * alpha
            cg.beginPath()
            cg.addArc(center: CGPoint(x: cx, y: cy), radius: r, startAngle: aCleft, endAngle: aTan, clockwise: side < 0)
            cg.addLine(to: CGPoint(x: bx, y: by))
            cg.strokePath()
        }

        cg.saveGState()
        cg.setLineCap(.butt)
        cg.setLineDash(phase: dash / 2, lengths: [dash, gap])
        strokeHalf(1)
        strokeHalf(-1)

        cg.setLineDash(phase: 0, lengths: [])
        cg.setLineJoin(.miter)
        cg.setMiterLimit(6)
        let tipArm: CGFloat = 26, cleftY = 360 + dyCleft
        let tCleftR = aCleftR + .pi / 2
        cg.beginPath()
        cg.move(to: CGPoint(x: 500 - cos(tCleftR) * tipArm, y: cleftY + sin(tCleftR) * tipArm))
        cg.addLine(to: CGPoint(x: 500, y: cleftY))
        cg.addLine(to: CGPoint(x: 500 + cos(tCleftR) * tipArm, y: cleftY + sin(tCleftR) * tipArm))
        cg.strokePath()

        let txR = 698 + r * cos(aTanR), tyR = 360 + r * sin(aTanR)
        let ux = (txR - 500) / segLen, uy = (tyR - 884) / segLen
        cg.beginPath()
        cg.move(to: CGPoint(x: 500 - ux * tipArm, y: 884 + uy * tipArm))
        cg.addLine(to: CGPoint(x: 500, y: 884))
        cg.addLine(to: CGPoint(x: 500 + ux * tipArm, y: 884 + uy * tipArm))
        cg.strokePath()
        cg.restoreGState()
    }
}

struct RadarHeroWaveRing: Equatable, Sendable {
    let radius: Double
    let opacity: Double
}

enum RadarHeroWaveGeometry {
    static let ringSpacingFraction: Double = 0.1255
    static let strokeWidthFraction: Double = 0.0188
    static let centerYFraction: Double = 0.393
    static let cycleSeconds: Double = 2.78
    static let ringSlots: Int = 4

    static let fadeInEndFraction: Double = 0.045
    static let fadeOutStartFraction: Double = 0.375
    static let fadeOutEndFraction: Double = 0.455

    static func opacity(radiusFraction r: Double) -> Double {
        guard r > 0, r < fadeOutEndFraction else { return 0 }
        if r < fadeInEndFraction {
            let t = r / fadeInEndFraction
            return t * t * (3 - 2 * t)
        }
        if r <= fadeOutStartFraction {
            return 1.0
        }
        let t = (r - fadeOutStartFraction) / (fadeOutEndFraction - fadeOutStartFraction)
        let smooth = t * t * (3 - 2 * t)
        return max(0, 1.0 - smooth)
    }

    static func rings(elapsed: Double, width: Double, reduceMotion: Bool) -> [RadarHeroWaveRing] {
        guard width > 0 else { return [] }
        if reduceMotion {
            return [0.112, 0.239, 0.363].map { frac in
                RadarHeroWaveRing(radius: frac * width, opacity: 1.0)
            }
        }
        let normalized = (elapsed / cycleSeconds).truncatingRemainder(dividingBy: 1.0)
        let phase = normalized < 0 ? normalized + 1.0 : normalized
        return (0..<ringSlots).map { index in
            let frac = (phase + Double(index)) * ringSpacingFraction
            return RadarHeroWaveRing(radius: frac * width, opacity: opacity(radiusFraction: frac))
        }
    }
}

@MainActor
private enum RadarHeroWaveClock {
    static let clock = ForegroundAnimationClock()
}

struct RadarHeroWaveBackdrop: View {
    let theme: RadarPlaylistTheme
    let isActive: Bool
    var centerYFraction: Double = RadarHeroWaveGeometry.centerYFraction
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: reduceMotion || !isActive)) { _ in
            let elapsed = reduceMotion ? 0 : RadarHeroWaveClock.clock.elapsed()
            Canvas { context, size in
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(theme.paperRGB.color))
                let center = CGPoint(
                    x: size.width * 0.5,
                    y: size.height * centerYFraction
                )
                let lineWidth = max(1, size.width * RadarHeroWaveGeometry.strokeWidthFraction)
                let strokeColor = theme.strokeRGB.color
                let rings = RadarHeroWaveGeometry.rings(
                    elapsed: elapsed,
                    width: size.width,
                    reduceMotion: reduceMotion
                )
                for ring in rings where ring.opacity > 0.002 && ring.radius > 0.5 {
                    let rect = CGRect(
                        x: center.x - ring.radius,
                        y: center.y - ring.radius,
                        width: ring.radius * 2,
                        height: ring.radius * 2
                    )
                    context.stroke(
                        Path(ellipseIn: rect),
                        with: .color(strokeColor.opacity(ring.opacity)),
                        style: StrokeStyle(lineWidth: lineWidth)
                    )
                }
            }
        }
        .accessibilityHidden(true)
    }
}
