import FrontAMCore
import FrontAMPages
import ImageIO
import Observation
import Foundation

@MainActor @Observable final class HomeRibbonPaletteState {
    var daily: HomeRibbonPalette = .graphiteSilver
    var styleDaily: HomeRibbonPalette = .graphiteSilver

    func palette(for action: HomeQuickAction) -> HomeRibbonPalette {
        switch action {
        case .dailySongs: return daily
        case .styleDailySongs: return styleDaily
        default: return HomeRibbonPalette.defaultPalette(for: action)
        }
    }

    func set(_ palette: HomeRibbonPalette, for action: HomeQuickAction) {
        switch action {
        case .dailySongs:
            if daily != palette { daily = palette }
        case .styleDailySongs:
            if styleDaily != palette { styleDaily = palette }
        default:
            break
        }
    }
}

@MainActor
enum HomeRibbonPaletteCache {
    private static let entryLimit = 128
    private static var entries: [String: HomeRibbonPalette] = [:]
    private static var insertionOrder: [String] = []
    private static var loadedFromDisk = false
    private static var inFlight: [String: Task<HomeRibbonPalette?, Never>] = [:]
    private static var persistTask: Task<Void, Never>?

    private static var storeURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("NeteaseHome", isDirectory: true)
            .appendingPathComponent("home-ribbon-palettes-v1.json", isDirectory: false)
    }

    private static func ensureLoaded() {
        guard !loadedFromDisk else { return }
        loadedFromDisk = true
        guard let url = storeURL,
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: HomeRibbonPalette].self, from: data) else {
            return
        }
        entries = decoded
        insertionOrder = Array(decoded.keys)
    }

    static func cacheKey(for remoteURL: URL) -> String {
        remoteURL.absoluteString
    }

    static func cached(for remoteURL: URL) -> HomeRibbonPalette? {
        ensureLoaded()
        return entries[cacheKey(for: remoteURL)]
    }

    static func resolve(remoteURL: URL, fileURL: URL) async -> HomeRibbonPalette? {
        ensureLoaded()
        let key = cacheKey(for: remoteURL)
        if let hit = entries[key] {
            return hit
        }
        if let existing = inFlight[key] {
            return await existing.value
        }

        let task = Task.detached(priority: .utility) { () -> HomeRibbonPalette? in
            extractPalette(fromFileURL: fileURL)
        }
        inFlight[key] = task
        let result = await task.value
        inFlight.removeValue(forKey: key)

        if let result {
            store(result, for: key)
        }
        return result
    }

    private static func store(_ palette: HomeRibbonPalette, for key: String) {
        if entries[key] == nil {
            insertionOrder.append(key)
        }
        entries[key] = palette
        while insertionOrder.count > entryLimit {
            let evicted = insertionOrder.removeFirst()
            entries.removeValue(forKey: evicted)
        }
        schedulePersist()
    }

    private static func schedulePersist() {
        persistTask?.cancel()
        let snapshot = entries
        let url = storeURL
        persistTask = Task.detached(priority: .utility) {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let url else { return }
            let directory = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    private nonisolated static func extractPalette(fromFileURL url: URL) -> HomeRibbonPalette? {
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
            return HomeRibbonPalette.match(cgImage: cgImage)
        }
    }
}
