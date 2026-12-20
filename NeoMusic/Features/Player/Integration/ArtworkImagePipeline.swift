import FrontAMPlayer
// Source: NeoDizzy Core/UI/ArtworkImagePipeline.swift; see Resources/PlayerSourceNotices.txt.
import Foundation
import Nuke
import UIKit

@MainActor enum ArtworkImagePipeline {
    static var onMissingLocalFile: (@MainActor (URL) -> Void)?

    static func cached(_ request: PlayerArtworkRequest, usesTargetBounds: Bool = false) -> UIImage? {
        if request.url.isFileURL {
            return LocalArtworkImages.cached(request.url, size: localSize(for: request, usesTargetBounds: usesTargetBounds))
        }
        return ImagePipeline.shared.cache[remoteRequest(request)]?.image
    }

    static func displayFallback(_ request: PlayerArtworkRequest, usesTargetBounds: Bool = false) -> UIImage? {
        guard request.url.isFileURL, !request.fits else { return nil }
        let pixels = max(request.pixelWidth, request.pixelHeight)
        if usesTargetBounds, let exact = LocalArtworkImages.cached(request.url, pixels: pixels) {
            return exact
        }
        return LocalArtworkImages.cached(request.url, pixels: LocalArtworkImages.pixelSize(CGFloat(pixels)))
    }

    nonisolated static func load(_ request: PlayerArtworkRequest, usesTargetBounds: Bool = false) async throws -> UIImage {
        if request.url.isFileURL {
            if let image = await LocalArtworkImages.load(request.url, size: localSize(for: request, usesTargetBounds: usesTargetBounds)) {
                return image
            }
            try Task.checkCancellation()
            if !FileManager.default.fileExists(atPath: request.url.path) {
                let missingURL = request.url
                Task { @MainActor in onMissingLocalFile?(missingURL) }
                throw CocoaError(.fileReadNoSuchFile, userInfo: [NSURLErrorKey: request.url])
            }
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: request.url])
        }
        return try await ImagePipeline.shared.image(for: remoteRequest(request))
    }

    nonisolated static func prefetch(_ requests: [PlayerArtworkRequest], usesTargetBounds: Bool = false) async {
        guard !Task.isCancelled else { return }
        var seen = Set<PlayerArtworkRequest>()
        let unique = requests.filter { seen.insert($0).inserted }
        guard !unique.isEmpty else { return }
        let maxConcurrency = 6
        await withTaskGroup(of: Void.self) { group in
            var nextIndex = 0
            for _ in 0..<min(maxConcurrency, unique.count) {
                let request = unique[nextIndex]
                nextIndex += 1
                _ = group.addTaskUnlessCancelled { _ = try? await load(request, usesTargetBounds: usesTargetBounds) }
            }
            while !Task.isCancelled, await group.next() != nil {
                if nextIndex < unique.count {
                    let request = unique[nextIndex]
                    nextIndex += 1
                    _ = group.addTaskUnlessCancelled { _ = try? await load(request, usesTargetBounds: usesTargetBounds) }
                }
            }
        }
    }
    nonisolated static func configureMemoryCache() {
        ImageCache.shared.costLimit = min(Int(ProcessInfo.processInfo.physicalMemory / 16), 384 * 1_024 * 1_024)
    }

    nonisolated private static func localSize(for request: PlayerArtworkRequest, usesTargetBounds: Bool) -> ImageSourceThumbnail.Size {
        if request.fits || usesTargetBounds {
            return .target(width: request.pixelWidth, height: request.pixelHeight, fits: request.fits)
        }
        return .maximumDimension(LocalArtworkImages.pixelSize(CGFloat(max(request.pixelWidth, request.pixelHeight))))
    }

    nonisolated private static func remoteRequest(_ value: PlayerArtworkRequest) -> ImageRequest {
        var request = ImageRequest(url: value.url)
        request.thumbnail = .init(size: CGSize(width: value.pixelWidth, height: value.pixelHeight),
                                  unit: .pixels, contentMode: value.fits ? .aspectFit : .aspectFill)
        return request
    }
}
