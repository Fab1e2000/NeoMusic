import FrontAMCore
import FrontAMPages
import Observation
import SwiftUI
import UIKit

extension HomeQuickAction {
    var neteaseAction: NeteaseHomeQuickAction {
        switch self {
        case .dailySongs: .dailySongs
        case .styleDailySongs: .styleDailySongs
        case .hotSongs: .hotSongs
        case .heartMode: .heartMode
        case .privateRadar: .privateRadar
        case .privateRoaming: .privateRoaming
        case .similarSongs: .similarSongs
        }
    }
}

extension NeteaseHomeQuickAction {
    var homeAction: HomeQuickAction {
        switch self {
        case .dailySongs: .dailySongs
        case .styleDailySongs: .styleDailySongs
        case .hotSongs: .hotSongs
        case .heartMode: .heartMode
        case .privateRadar: .privateRadar
        case .privateRoaming: .privateRoaming
        case .similarSongs: .similarSongs
        }
    }
}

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

@MainActor
enum HeroArtistCreditsFormatter {
    static let overflowSuffix = "以及其它"
    static let defaultWidth: CGFloat = HomeMetrics.heroWidth - DesignTokens.Spacing.heroCardInset - 14 - 6

    private struct CacheKey: Hashable {
        let prefix: String
        let names: [String]
        let widthTenths: Int
        let maxLines: Int
        let fontName: String
        let fontSizeTenths: Int
        let lineSpacingTenths: Int
    }

    private static var cache: [CacheKey: String] = [:]

    static func fit(
        _ names: [String],
        prefix: String = "",
        maxWidth: CGFloat = defaultWidth,
        maxLines: Int = 3,
        font: UIFont = .preferredFont(forTextStyle: .footnote),
        lineSpacing: CGFloat = 4
    ) -> String {
        let cleaned = names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !cleaned.isEmpty, maxWidth > 0, maxLines > 0 else { return "" }
        let key = CacheKey(
            prefix: prefix,
            names: cleaned,
            widthTenths: Int((maxWidth * 10).rounded()),
            maxLines: maxLines,
            fontName: font.fontName,
            fontSizeTenths: Int((font.pointSize * 10).rounded()),
            lineSpacingTenths: Int((lineSpacing * 10).rounded())
        )
        if let hit = cache[key] { return hit }
        let full = cleaned.joined(separator: "、")
        let result: String
        if lineCount(of: prefix + full, width: maxWidth, font: font, lineSpacing: lineSpacing) <= maxLines {
            result = full
        } else {
            var best: String?
            for count in 1..<cleaned.count {
                let candidate = cleaned.prefix(count).joined(separator: "、") + overflowSuffix
                if lineCount(of: prefix + candidate, width: maxWidth, font: font, lineSpacing: lineSpacing) <= maxLines {
                    best = candidate
                } else {
                    break
                }
            }
            if let best {
                result = best
            } else {
                let first = cleaned[0]
                let chars = Array(first)
                let suffix = cleaned.count > 1 ? "…" + overflowSuffix : "…"
                var truncated: String?
                if !chars.isEmpty,
                   lineCount(of: prefix + String(chars[0]) + "…", width: maxWidth, font: font, lineSpacing: lineSpacing) <= maxLines {
                    var low = 1
                    var high = chars.count
                    while low <= high {
                        let mid = (low + high) / 2
                        let candidate = String(chars.prefix(mid)) + (mid < chars.count ? suffix : (cleaned.count > 1 ? overflowSuffix : ""))
                        if lineCount(of: prefix + candidate, width: maxWidth, font: font, lineSpacing: lineSpacing) <= maxLines {
                            truncated = candidate
                            low = mid + 1
                        } else {
                            high = mid - 1
                        }
                    }
                    if truncated == nil {
                        var lowEllipsis = 1
                        var highEllipsis = chars.count
                        while lowEllipsis <= highEllipsis {
                            let mid = (lowEllipsis + highEllipsis) / 2
                            let candidate = String(chars.prefix(mid)) + "…"
                            if lineCount(of: prefix + candidate, width: maxWidth, font: font, lineSpacing: lineSpacing) <= maxLines {
                                truncated = candidate
                                lowEllipsis = mid + 1
                            } else {
                                highEllipsis = mid - 1
                            }
                        }
                    }
                }
                result = truncated ?? ""
            }
        }
        if cache.count >= 64 { cache.removeAll(keepingCapacity: true) }
        cache[key] = result
        return result
    }

    static func fitForCurrentTrait(
        _ names: [String],
        prefix: String = "",
        maxLines: Int? = nil,
        maxWidth: CGFloat = defaultWidth
    ) -> String {
        let traits = UITraitCollection.current
        let isAccessibility = traits.preferredContentSizeCategory.isAccessibilityCategory
        let font = UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: traits)
        let metrics = UIFontMetrics(forTextStyle: .footnote)
        let lineSpacing = metrics.scaledValue(for: 4, compatibleWith: traits)
        let resolvedLines = maxLines ?? (isAccessibility ? 2 : 3)
        return fit(
            names,
            prefix: prefix,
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
