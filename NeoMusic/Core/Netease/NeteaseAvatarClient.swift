import Foundation

struct NeteaseAvatarClient: Sendable {
    private let session: URLSession

    init(session: URLSession? = nil) {
        self.session = session ?? URLSession(configuration: Self.sessionConfiguration())
    }

    static func sessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = URLCache(memoryCapacity: 2 * 1024 * 1024, diskCapacity: 20 * 1024 * 1024,
                                          directory: AppStoragePaths.neteaseAvatarCache)
        return configuration
    }

    func clearCache() {
        session.configuration.urlCache?.removeAllCachedResponses()
    }

    nonisolated static func isSupportedImageResponse(_ response: HTTPURLResponse, data: Data) -> Bool {
        guard (200..<300).contains(response.statusCode), data.count >= 4 else { return false }
        if let mime = response.mimeType?.lowercased(), !mime.isEmpty,
           !mime.hasPrefix("image/"), mime != "application/octet-stream" {
            return false
        }
        let bytes = Array(data.prefix(16))
        if bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF { return true }
        if bytes.count >= 8 && bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47
            && bytes[4] == 0x0D && bytes[5] == 0x0A && bytes[6] == 0x1A && bytes[7] == 0x0A { return true }
        if bytes.count >= 6 && bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x38
            && (bytes[4] == 0x37 || bytes[4] == 0x39) && bytes[5] == 0x61 { return true }
        if bytes.count >= 12 && bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46
            && bytes[8] == 0x57 && bytes[9] == 0x45 && bytes[10] == 0x42 && bytes[11] == 0x50 { return true }
        if bytes.count >= 12 && bytes[4] == 0x66 && bytes[5] == 0x74 && bytes[6] == 0x79 && bytes[7] == 0x70 { return true }
        if bytes[0] == 0x42 && bytes[1] == 0x4D && data.count >= 26 { return true }
        if (bytes[0] == 0x49 && bytes[1] == 0x49 && bytes[2] == 0x2A && bytes[3] == 0x00)
            || (bytes[0] == 0x4D && bytes[1] == 0x4D && bytes[2] == 0x00 && bytes[3] == 0x2A) { return true }
        return false
    }

    @concurrent func cachedData(for url: URL) async -> Data? {
        guard !Task.isCancelled,
              let cached = session.configuration.urlCache?.cachedResponse(for: URLRequest(url: url)),
              let response = cached.response as? HTTPURLResponse,
              Self.isSupportedImageResponse(response, data: cached.data) else { return nil }
        return cached.data
    }

    func data(for url: URL) async throws -> Data {
        guard url.scheme == "https", url.host != nil else { throw URLError(.badURL) }
        try Task.checkCancellation()
        var request = URLRequest(url: url, cachePolicy: .useProtocolCachePolicy)
        request.httpShouldHandleCookies = false
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let response = response as? HTTPURLResponse,
              Self.isSupportedImageResponse(response, data: data) else {
            throw URLError(.badServerResponse)
        }
        return data
    }
}
