import Foundation

nonisolated enum AppReleaseEndpoints {
    static let bundleIdentifier = "com.elsterlee.NeoMusic"
    static let developerMessageURL = URL(string: "https://n015.top/neomusic/message.json")!
    static let sideStoreSourceURL = URL(string: "https://n015.top/neomusic/apps.json")!
    static let sideStoreImportURL = URL(string: "sidestore://source?url=https%3A%2F%2Fn015.top%2Fneomusic%2Fapps.json")!
    static let githubReleasesURL = URL(string: "https://github.com/Fab1e2000/NeoMusic/releases")!

    static func githubReleasePageURL(for version: String) -> URL {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.hasPrefix("v") || trimmed.hasPrefix("V")
            ? String(trimmed.dropFirst())
            : trimmed
        guard !normalized.isEmpty,
              let url = URL(string: "https://github.com/Fab1e2000/NeoMusic/releases/tag/v\(normalized)") else {
            return githubReleasesURL
        }
        return url
    }
}

nonisolated struct SemanticVersion: Comparable, Equatable, Sendable {
    let components: [Int]

    init?(_ raw: String) {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("v") || value.hasPrefix("V") {
            value.removeFirst()
        }
        if let separator = value.firstIndex(where: { $0 == "-" || $0 == "+" }) {
            value = String(value[..<separator])
        }
        guard !value.isEmpty else { return nil }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return nil }
        var parsed: [Int] = []
        parsed.reserveCapacity(parts.count)
        for part in parts {
            guard !part.isEmpty, let number = Int(part), number >= 0 else { return nil }
            parsed.append(number)
        }
        self.components = parsed
    }

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        let count = max(lhs.components.count, rhs.components.count)
        for index in 0..<count {
            let left = index < lhs.components.count ? lhs.components[index] : 0
            let right = index < rhs.components.count ? rhs.components[index] : 0
            if left != right {
                return left < right
            }
        }
        return false
    }

    static func == (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        !(lhs < rhs) && !(rhs < lhs)
    }
}

nonisolated struct DeveloperMessage: Codable, Equatable, Sendable {
    let title: String
    let body: String
    let updatedAt: String?
    let author: String?

    var formattedUpdatedDate: String? {
        AppReleaseDateFormatter.formatChineseDate(updatedAt)
    }
}

nonisolated struct AppUpdateInfo: Equatable, Sendable {
    let version: String
    let releaseDate: String?
    let releaseNotes: String
    let downloadURL: URL?
    let releasePageURL: URL
    let fileSizeBytes: Int64?

    var formattedReleaseDate: String? {
        AppReleaseDateFormatter.formatChineseDate(releaseDate)
    }

    var formattedFileSize: String? {
        guard let fileSizeBytes, fileSizeBytes > 0 else { return nil }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: fileSizeBytes)
    }
}

nonisolated enum AppUpdateCheckResult: Equatable, Sendable {
    case upToDate(currentVersion: String, latest: AppUpdateInfo)
    case updateAvailable(currentVersion: String, latest: AppUpdateInfo)
}

nonisolated enum AppReleaseError: LocalizedError, Sendable {
    case invalidResponse
    case httpStatus(Int)
    case emptyMessage
    case missingAppEntry

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "服务器返回的数据格式无法识别。"
        case .httpStatus(let code):
            return "服务器响应异常（HTTP \(code)）。"
        case .emptyMessage:
            return "暂无可显示的开发者留言。"
        case .missingAppEntry:
            return "更新源中未找到 NeoMusic 版本信息。"
        }
    }
}

nonisolated enum AppUpdateSourceParser {
    private struct SourcePayload: Decodable {
        let apps: [AppPayload]
    }

    private struct AppPayload: Decodable {
        let bundleIdentifier: String?
        let version: String?
        let versionDate: String?
        let versionDescription: String?
        let downloadURL: String?
        let releaseURL: String?
        let size: Int64?
        let versions: [VersionPayload]?
    }

    private struct VersionPayload: Decodable {
        let version: String
        let date: String?
        let localizedDescription: String?
        let downloadURL: String?
        let releaseURL: String?
        let size: Int64?
    }

    static func parse(data: Data) throws -> AppUpdateInfo {
        let payload = try JSONDecoder().decode(SourcePayload.self, from: data)
        guard let app = payload.apps.first(where: { $0.bundleIdentifier == AppReleaseEndpoints.bundleIdentifier })
            ?? payload.apps.first else {
            throw AppReleaseError.missingAppEntry
        }

        let latestEntry = selectLatestVersion(from: app.versions ?? [])

        let rawVersion = latestEntry?.version ?? app.version ?? ""
        let version = normalizeDisplayVersion(rawVersion)
        guard !version.isEmpty else {
            throw AppReleaseError.missingAppEntry
        }

        let notes = (latestEntry?.localizedDescription ?? app.versionDescription ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let releaseDate = latestEntry?.date ?? app.versionDate
        let downloadURLString = latestEntry?.downloadURL ?? app.downloadURL
        let downloadURL = downloadURLString.flatMap(URL.init(string:))
        let releaseURLString = latestEntry?.releaseURL ?? app.releaseURL
        let releasePageURL = releaseURLString.flatMap(URL.init(string:))
            ?? AppReleaseEndpoints.githubReleasePageURL(for: version)
        let size = latestEntry?.size ?? app.size

        return AppUpdateInfo(
            version: version,
            releaseDate: releaseDate,
            releaseNotes: notes,
            downloadURL: downloadURL,
            releasePageURL: releasePageURL,
            fileSizeBytes: size.flatMap { $0 > 0 ? $0 : nil }
        )
    }

    private static func selectLatestVersion(from versions: [VersionPayload]) -> VersionPayload? {
        guard !versions.isEmpty else { return nil }
        var best = versions[0]
        var bestSemVer = SemanticVersion(best.version)
        for candidate in versions.dropFirst() {
            let candidateSemVer = SemanticVersion(candidate.version)
            switch (bestSemVer, candidateSemVer) {
            case let (current?, next?) where next > current:
                best = candidate
                bestSemVer = next
            case (nil, _?):
                best = candidate
                bestSemVer = candidateSemVer
            default:
                break
            }
        }
        return best
    }

    private static func normalizeDisplayVersion(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            return String(trimmed.dropFirst())
        }
        return trimmed
    }
}

nonisolated enum AppReleaseDateFormatter {
    static func formatChineseDate(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let isoWithFractional = ISO8601DateFormatter()
        isoWithFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoStandard = ISO8601DateFormatter()
        isoStandard.formatOptions = [.withInternetDateTime]

        let date = isoWithFractional.date(from: trimmed) ?? isoStandard.date(from: trimmed)
        guard let date else { return trimmed }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy年M月d日"
        return formatter.string(from: date)
    }
}

nonisolated enum AppReleaseService {
    static let requestTimeout: TimeInterval = 12

    static func cachedDeveloperMessage(defaults: UserDefaults = .standard) -> DeveloperMessage? {
        guard let data = defaults.data(forKey: AppDefaultsKey.cachedDeveloperMessage) else {
            return nil
        }
        return try? JSONDecoder().decode(DeveloperMessage.self, from: data)
    }

    static func fetchDeveloperMessage(
        session: URLSession = .shared,
        defaults: UserDefaults = .standard
    ) async throws -> DeveloperMessage {
        let data = try await fetchData(from: AppReleaseEndpoints.developerMessageURL, session: session)
        let message = try JSONDecoder().decode(DeveloperMessage.self, from: data)
        guard !message.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !message.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AppReleaseError.emptyMessage
        }
        defaults.set(data, forKey: AppDefaultsKey.cachedDeveloperMessage)
        return message
    }

    static func checkForUpdates(
        currentVersion: String = Bundle.main.neoMusicShortVersion,
        session: URLSession = .shared
    ) async throws -> AppUpdateCheckResult {
        let data = try await fetchData(from: AppReleaseEndpoints.sideStoreSourceURL, session: session)
        let latest = try AppUpdateSourceParser.parse(data: data)
        let normalizedCurrent = currentVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        if let current = SemanticVersion(normalizedCurrent),
           let remote = SemanticVersion(latest.version),
           remote > current {
            return .updateAvailable(currentVersion: normalizedCurrent, latest: latest)
        }
        return .upToDate(currentVersion: normalizedCurrent, latest: latest)
    }

    private static func fetchData(from url: URL, session: URLSession) async throws -> Data {
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: requestTimeout
        )
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AppReleaseError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            throw AppReleaseError.httpStatus(http.statusCode)
        }
        return data
    }
}

extension Bundle {
    var neoMusicShortVersion: String {
        let raw = object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "0.3.0" : trimmed
    }
}
