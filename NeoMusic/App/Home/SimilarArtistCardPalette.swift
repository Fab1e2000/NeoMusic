import FrontAMCore
import ImageIO
import SwiftUI
import UIKit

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

@MainActor
enum SimilarArtistCardPaletteCache {
    private static let entryLimit = 64
    private static var entries: [String: SimilarArtistCardPalette] = [:]
    private static var insertionOrder: [String] = []
    private static var loadedFromDisk = false
    private static var diskLoadTask: Task<Void, Never>?
    private static var inFlight: [String: Task<SimilarArtistCardPalette?, Never>] = [:]
    private static var persistTask: Task<Void, Never>?

    private static let cachesRootPath: String? = {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.standardizedFileURL.path
    }()
    private static let documentsRootPath: String? = {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.standardizedFileURL.path
    }()
    private static let tempRootPath: String = {
        URL.temporaryDirectory.standardizedFileURL.path
    }()

    private static var storeURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("NeteaseHome", isDirectory: true)
            .appendingPathComponent("similar-artist-palettes-v2.json", isDirectory: false)
    }

    /// Keys by full relative path under standard sandbox roots (Caches / Documents / tmp)
    /// so identically named cover files inside different subdirectories never collide.
    static func cacheKey(for url: URL) -> String {
        let standardized = url.standardizedFileURL.path
        for (label, root) in [("caches", cachesRootPath), ("documents", documentsRootPath), ("tmp", Optional(tempRootPath))] {
            guard let root, !root.isEmpty else { continue }
            let prefix = root.hasSuffix("/") ? root : root + "/"
            if standardized.hasPrefix(prefix) {
                return "\(label)/\(standardized.dropFirst(prefix.count))"
            }
        }
        let trimmed = standardized.drop(while: { $0 == "/" })
        return trimmed.isEmpty ? url.absoluteString : String(trimmed)
    }

    /// Pure in-memory lookup safe to call directly inside SwiftUI `body` with zero disk I/O.
    static func cached(for url: URL) -> SimilarArtistCardPalette? {
        entries[cacheKey(for: url)]
    }

    static func resetForTesting() {
        persistTask?.cancel()
        persistTask = nil
        diskLoadTask?.cancel()
        diskLoadTask = nil
        for task in inFlight.values { task.cancel() }
        inFlight.removeAll()
        entries.removeAll()
        insertionOrder.removeAll()
        loadedFromDisk = true
    }

    static func preheat(fileURL: URL) {
        let key = cacheKey(for: fileURL)
        guard entries[key] == nil, inFlight[key] == nil else { return }
        _ = startTask(for: fileURL, cacheKey: key)
    }

    static func resolve(fileURL: URL) async -> SimilarArtistCardPalette? {
        await loadFromDiskIfNeeded()
        let key = cacheKey(for: fileURL)
        if let hit = entries[key] { return hit }
        let task = inFlight[key] ?? startTask(for: fileURL, cacheKey: key)
        return await task.value
    }

    private static func loadFromDiskIfNeeded() async {
        guard !loadedFromDisk else { return }
        if let diskLoadTask {
            await diskLoadTask.value
            return
        }
        guard let url = storeURL else {
            loadedFromDisk = true
            return
        }
        let task = Task<Void, Never> { @MainActor in
            let decoded = await Self.readPersistedEntries(from: url)
            if let decoded {
                for (key, value) in decoded where entries[key] == nil {
                    entries[key] = value
                    insertionOrder.append(key)
                }
                trimIfNeeded()
            }
            loadedFromDisk = true
            diskLoadTask = nil
        }
        diskLoadTask = task
        await task.value
    }

    @concurrent
    private static func readPersistedEntries(from url: URL) async -> [String: SimilarArtistCardPalette]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode([String: SimilarArtistCardPalette].self, from: data)
    }

    private static func startTask(for fileURL: URL, cacheKey: String) -> Task<SimilarArtistCardPalette?, Never> {
        let task = Task<SimilarArtistCardPalette?, Never> { @MainActor in
            await loadFromDiskIfNeeded()
            if let existing = entries[cacheKey] {
                inFlight[cacheKey] = nil
                return existing
            }
            let extracted = await Task.detached(priority: .userInitiated) {
                SimilarArtistCardPalette.extract(fromFileURL: fileURL)
            }.value
            inFlight[cacheKey] = nil
            if let extracted {
                if entries[cacheKey] == nil {
                    insertionOrder.append(cacheKey)
                }
                entries[cacheKey] = extracted
                trimIfNeeded()
                schedulePersist()
            }
            return extracted
        }
        inFlight[cacheKey] = task
        return task
    }

    private static func trimIfNeeded() {
        let excess = insertionOrder.count - entryLimit
        guard excess > 0 else { return }
        for key in insertionOrder.prefix(excess) {
            entries.removeValue(forKey: key)
        }
        insertionOrder.removeFirst(excess)
    }

    private static func schedulePersist() {
        guard let url = storeURL else { return }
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
