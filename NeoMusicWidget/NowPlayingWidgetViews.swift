import SwiftUI
import UIKit
import WidgetKit

struct NowPlayingWidgetEntryView: View {
    let entry: NowPlayingWidgetEntry
    @Environment(\.widgetRenderingMode) private var renderingMode

    private var isFullColor: Bool { renderingMode == .fullColor }

    var body: some View {
        let fileName = entry.snapshot.current?.artworkFileName
        let image = Self.loadImage(fileName: fileName)
        Color.clear
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .widgetAccentedRenderingMode(.accentedDesaturated)
                        .scaledToFill()
                        .id(fileName ?? "cover")
                } else {
                    VinylPlaceholderArtwork(
                        backdrop: entry.snapshot.current?.backdrop,
                        isFullColor: isFullColor
                    )
                }
            }
            .clipped()
            .containerBackground(for: .widget) {
                if isFullColor {
                    WidgetBackdropGradient(backdrop: entry.snapshot.current?.backdrop)
                } else {
                    Color.clear
                }
            }
    }

    private static func loadImage(fileName: String?) -> UIImage? {
        guard let url = NowPlayingWidgetStore.artworkFileURL(named: fileName),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return UIImage(data: data)
    }
}

// MARK: - Artwork-Extracted Atmospheric Gradient

private struct WidgetBackdropGradient: View {
    let backdrop: NowPlayingWidgetBackdrop?

    var body: some View {
        let palette = Self.palette(from: backdrop)
        ZStack {
            LinearGradient(
                colors: [palette.mid, palette.deep],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            RadialGradient(
                colors: [palette.glow, .clear],
                center: UnitPoint(x: 0.18, y: 0.12),
                startRadius: 4,
                endRadius: 180
            )
            LinearGradient(
                colors: [.white.opacity(0.10), .clear],
                startPoint: .top,
                endPoint: .center
            )
        }
    }

    private struct Palette {
        let glow: Color
        let mid: Color
        let deep: Color
    }

    private static func palette(from backdrop: NowPlayingWidgetBackdrop?) -> Palette {
        guard let backdrop else {
            return Palette(
                glow: Color(red: 0.34, green: 0.34, blue: 0.38).opacity(0.75),
                mid: Color(red: 0.18, green: 0.18, blue: 0.20),
                deep: Color(red: 0.09, green: 0.09, blue: 0.11)
            )
        }

        let uiColor = UIColor(
            red: min(max(backdrop.red, 0), 1),
            green: min(max(backdrop.green, 0), 1),
            blue: min(max(backdrop.blue, 0), 1),
            alpha: 1
        )
        var hue: CGFloat = 0
        var sat: CGFloat = 0
        var bri: CGFloat = 0
        var alpha: CGFloat = 1
        uiColor.getHue(&hue, saturation: &sat, brightness: &bri, alpha: &alpha)

        let isNearGray = sat < 0.08
        let effectiveSat: CGFloat = isNearGray ? sat * 0.6 : min(max(sat * 1.1, 0.42), 0.88)
        let glowBri: CGFloat = min(max(bri * 0.82, 0.34), 0.62)
        let midBri: CGFloat = min(max(bri * 0.54, 0.22), 0.42)
        let deepBri: CGFloat = min(max(bri * 0.30, 0.11), 0.24)

        return Palette(
            glow: Color(hue: Double(hue), saturation: Double(min(effectiveSat * 1.05, 0.92)), brightness: Double(glowBri)).opacity(0.88),
            mid: Color(hue: Double(hue), saturation: Double(effectiveSat), brightness: Double(midBri)),
            deep: Color(hue: Double(hue), saturation: Double(effectiveSat * 0.92), brightness: Double(deepBri))
        )
    }
}

// MARK: - Placeholder Artwork

private struct VinylPlaceholderArtwork: View {
    let backdrop: NowPlayingWidgetBackdrop?
    let isFullColor: Bool

    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            let ink: Color = isFullColor ? .white : .primary
            ZStack {
                if isFullColor {
                    WidgetBackdropGradient(backdrop: backdrop)
                } else {
                    Color.primary.opacity(0.08)
                }

                Circle()
                    .strokeBorder(ink.opacity(0.24), lineWidth: max(1, side * 0.014))
                    .background(Circle().fill(ink.opacity(0.06)))
                    .frame(width: side * 0.68, height: side * 0.68)

                Circle()
                    .strokeBorder(ink.opacity(0.14), lineWidth: max(0.75, side * 0.009))
                    .frame(width: side * 0.46, height: side * 0.46)

                Image(systemName: "music.note")
                    .font(.system(size: max(14, side * 0.24), weight: .semibold))
                    .foregroundStyle(ink.opacity(0.86))
                    .widgetAccentable()
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
    }
}
