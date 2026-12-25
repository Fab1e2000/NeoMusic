import FrontAMCore
import UIKit

@MainActor final class NeoMusicArtworkProvider: FrontAMArtworkProvider {
    static let shared = NeoMusicArtworkProvider()
    private let memory = FrontAMLocalArtworkProvider.shared
    private let decodeBackdrop: @MainActor (URL) async -> AlbumArtworkBackdrop?
    private var backdrops: [URL: Task<AlbumArtworkBackdrop?, Never>] = [:]

    init(decodeBackdrop: @escaping @MainActor (URL) async -> AlbumArtworkBackdrop? = {
        await NeoMusicArtworkBackdropDecoder.load($0)
    }) {
        self.decodeBackdrop = decodeBackdrop
    }

    func cached(_ url: URL, pixels: Int) -> UIImage? { memory.cached(url, pixels: pixels) }
    func load(_ url: URL, pixels: Int) async -> UIImage? {
        let image = await memory.load(url, pixels: pixels)
        if image != nil, pixels >= 256 {
            warmBackdropIfNeeded(for: url)
        }
        return image
    }
    func resolvedURL(for id: String) -> URL? { memory.resolvedURL(for: id) }
    func registerResolvedArtwork(_ id: String, url: URL) { memory.registerResolvedArtwork(id, url: url) }
    func cachedBackdrop(for artwork: Artwork) -> AlbumArtworkBackdrop? { memory.cachedBackdrop(for: artwork) }
    func loadBackdrop(for url: URL) async -> AlbumArtworkBackdrop? {
        guard !Task.isCancelled else { return nil }
        if let cached = cachedBackdrop(for: .file(url)) { return cached }
        let result = await backdropTask(for: url, priority: nil).value
        return Task.isCancelled ? nil : result
    }

    private func warmBackdropIfNeeded(for url: URL) {
        guard !Task.isCancelled, url.isFileURL, cachedBackdrop(for: .file(url)) == nil else { return }
        _ = backdropTask(for: url, priority: .utility)
    }

    // A visible request can join an existing preheat, even if the initiating view disappears.
    private func backdropTask(for url: URL, priority: TaskPriority?) -> Task<AlbumArtworkBackdrop?, Never> {
        if let pending = backdrops[url] { return pending }
        let task = Task(priority: priority) {
            defer { backdrops[url] = nil }
            return await memory.loadBackdrop(for: url, prepare: decodeBackdrop)
        }
        backdrops[url] = task
        return task
    }
}

private enum NeoMusicArtworkBackdropDecoder {
    nonisolated static func prehashedArtworkKey(for url: URL) -> String? {
        guard url.isFileURL, url.pathExtension == "image" else { return nil }
        var stem = url.deletingPathExtension().lastPathComponent
        if let dot = stem.lastIndex(of: ".") {
            let suffix = stem[stem.index(after: dot)...]
            if suffix.first == "v", suffix.count > 1, suffix.dropFirst().allSatisfy(\.isNumber) {
                stem = String(stem[..<dot])
            }
        }
        func isHex64(_ value: Substring) -> Bool {
            value.count == 64 && value.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
        }
        if isHex64(stem[...]) {
            return stem
        }
        if stem.count == 129, let dash = stem.firstIndex(of: "-"), isHex64(stem[..<dash]) {
            let digest = stem[stem.index(after: dash)...]
            if isHex64(digest) {
                return String(digest)
            }
        }
        return nil
    }

    @concurrent static func load(_ url: URL) async -> AlbumArtworkBackdrop? {
        guard !Task.isCancelled else { return nil }
        if let prehashed = prehashedArtworkKey(for: url) {
            if let cached = try? await AlbumArtworkBackdropPreparer.shared.cachedColor(forKey: prehashed), cached.found {
                return cached.color
            }
            guard !Task.isCancelled, let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
            return try? await AlbumArtworkBackdropPreparer.shared.preparePrehashed(key: prehashed, data: data)
        }
        guard !Task.isCancelled, let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        let key = url.absoluteString
        return try? await AlbumArtworkBackdropPreparer.shared.prepareAdditionalArtwork([key: data])[key]
    }
}

@MainActor enum LocalArtworkImages {
    static let provider = NeoMusicArtworkProvider.shared
    private static let memory = FrontAMLocalArtworkProvider.shared

    nonisolated static func pixelSize(_ size: CGFloat) -> Int { FrontAMArtworkSize.pixelSize(size) }
    static func cached(_ url: URL, pixels: Int) -> UIImage? { provider.cached(url, pixels: pixels) }
    static func cachedExactOrLarger(_ url: URL, pixels: Int) -> UIImage? {
        memory.cached(url, size: .maximumDimension(pixels), allowingSmaller: false)
    }
    static func cached(_ url: URL, size: ImageSourceThumbnail.Size, allowingSmaller: Bool = false) -> UIImage? {
        memory.cached(url, size: size, allowingSmaller: allowingSmaller)
    }
    static func registerResolvedArtwork(_ id: String, url: URL) { provider.registerResolvedArtwork(id, url: url) }
    static func cachedResolved(_ id: String, pixels: Int) -> UIImage? { provider.cachedResolved(id, pixels: pixels) }
    static func resolvedURL(for id: String) -> URL? { provider.resolvedURL(for: id) }
    static func removeResolvedArtwork(sessions: Set<UUID>) {
        guard !sessions.isEmpty else { return }
        let retired = Set(sessions.map(\.uuidString))
        memory.removeResolvedArtwork { id in
            DeferredArtworkKey(rawValue: id).map { retired.contains($0.session) } ?? false
        }
    }
    static func cachedBackdrop(for artwork: Artwork) -> AlbumArtworkBackdrop? { provider.cachedBackdrop(for: artwork) }
    static func loadBackdrop(for url: URL) async -> AlbumArtworkBackdrop? { await provider.loadBackdrop(for: url) }
    static func load(_ url: URL, pixels: Int) async -> UIImage? { await provider.load(url, pixels: pixels) }
    static func loadThumbnail(_ url: URL, pixels: Int) async -> UIImage? { await provider.loadThumbnail(url, pixels: pixels) }
    static func load(_ url: URL, size: ImageSourceThumbnail.Size) async -> UIImage? { await memory.load(url, size: size) }

    static func prepareFirstShelf(_ artworks: [Artwork], timeout: Duration = .milliseconds(275),
                                  preparePortraits: @escaping @MainActor () async -> Void = {},
                                  resolveCached: @escaping @MainActor (String) async -> URL?) async {
        guard !Task.isCancelled else { return }
        let (finished, completion) = AsyncStream<Void>.makeStream()
        let work = Task {
            async let portraits: Void = preparePortraits()
            await prepare(artworks, resolveCached: resolveCached)
            await portraits
            completion.finish()
        }
        let deadline = Task {
            try await Task.sleep(for: timeout)
            completion.finish()
        }
        for await _ in finished {}
        deadline.cancel()
        if Task.isCancelled { work.cancel() }
    }

    private enum Source: Hashable {
        case file(URL)
        case deferred(String)
    }

    static func prepare(_ artworks: [Artwork], pixels: Int = 512, limit: Int = .max,
                        resolveCached: @escaping @MainActor (String) async -> URL? = { _ in nil }) async {
        guard limit > 0, !Task.isCancelled else { return }
        var requests: [Source: Int] = [:]
        func collect(_ artwork: Artwork, pixels: Int) {
            let source: Source
            switch artwork {
            case .file(let url) where url.isFileURL: source = .file(url)
            case .deferred(let id, _): source = .deferred(id)
            case .folder(let children):
                for child in children.prefix(4) { collect(child, pixels: pixelSize(CGFloat(pixels) * 0.36)) }
                return
            default: return
            }
            guard requests[source] != nil || requests.count < limit else { return }
            requests[source] = max(requests[source] ?? 0, pixels)
        }
        for artwork in artworks { collect(artwork, pixels: pixels) }
        let items = Array(requests)
        let maxConcurrency = 6
        await withTaskGroup(of: Void.self) { group in
            var nextIndex = 0
            for _ in 0..<min(maxConcurrency, items.count) {
                let (source, size) = items[nextIndex]
                nextIndex += 1
                _ = group.addTaskUnlessCancelled { await prepare(source, pixels: size, resolveCached: resolveCached) }
            }
            while !Task.isCancelled, await group.next() != nil {
                if nextIndex < items.count {
                    let (source, size) = items[nextIndex]
                    nextIndex += 1
                    _ = group.addTaskUnlessCancelled { await prepare(source, pixels: size, resolveCached: resolveCached) }
                }
            }
        }
    }

    private static func prepare(_ source: Source, pixels: Int,
                                resolveCached: @MainActor (String) async -> URL?) async {
        guard !Task.isCancelled else { return }
        let url: URL
        switch source {
        case .file(let file): url = file
        case .deferred(let id):
            guard let file = await resolveCached(id), file.isFileURL, !Task.isCancelled else { return }
            registerResolvedArtwork(id, url: file)
            url = file
        }
        _ = await load(url, pixels: pixels)
    }
}
