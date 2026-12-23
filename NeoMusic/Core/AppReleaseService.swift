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
    enum PrereleaseIdentifier: Equatable, Sendable {
        case numeric(Int)
        case textual(String)
    }

    let components: [Int]
    let prerelease: [PrereleaseIdentifier]

    init?(_ raw: String) {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("v") || value.hasPrefix("V") {
            value.removeFirst()
        }
        if let buildStart = value.firstIndex(of: "+") {
            let buildMeta = value[value.index(after: buildStart)...]
            guard !buildMeta.isEmpty else { return nil }
            value = String(value[..<buildStart])
        }
        var prereleasePart: Substring?
        if let hyphen = value.firstIndex(of: "-") {
            prereleasePart = value[value.index(after: hyphen)...]
            value = String(value[..<hyphen])
        }
        guard !value.isEmpty else { return nil }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return nil }
        var parsed: [Int] = []
        parsed.reserveCapacity(parts.count)
        for part in parts {
            guard !part.isEmpty, part.allSatisfy(\.isASCII), let number = Int(part), number >= 0 else { return nil }
            parsed.append(number)
        }
        var parsedPrerelease: [PrereleaseIdentifier] = []
        if let prereleasePart {
            guard !prereleasePart.isEmpty else { return nil }
            let identifiers = prereleasePart.split(separator: ".", omittingEmptySubsequences: false)
            parsedPrerelease.reserveCapacity(identifiers.count)
            for token in identifiers {
                guard !token.isEmpty,
                      token.unicodeScalars.allSatisfy({
                          (48...57).contains($0.value) || (65...90).contains($0.value)
                              || (97...122).contains($0.value) || $0.value == 45
                      }) else { return nil }
                if token.unicodeScalars.allSatisfy({ (48...57).contains($0.value) }),
                   let num = Int(token) {
                    parsedPrerelease.append(.numeric(num))
                } else {
                    parsedPrerelease.append(.textual(String(token)))
                }
            }
        }
        self.components = parsed
        self.prerelease = parsedPrerelease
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
        if lhs.prerelease.isEmpty && rhs.prerelease.isEmpty { return false }
        if lhs.prerelease.isEmpty { return false }
        if rhs.prerelease.isEmpty { return true }
        let commonCount = min(lhs.prerelease.count, rhs.prerelease.count)
        for index in 0..<commonCount {
            switch (lhs.prerelease[index], rhs.prerelease[index]) {
            case let (.numeric(a), .numeric(b)):
                if a != b { return a < b }
            case (.numeric, .textual):
                return true
            case (.textual, .numeric):
                return false
            case let (.textual(a), .textual(b)):
                if a != b { return a < b }
            }
        }
        return lhs.prerelease.count < rhs.prerelease.count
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
        let matchedApp = payload.apps.first { $0.bundleIdentifier == AppReleaseEndpoints.bundleIdentifier }
            ?? (payload.apps.count == 1 && payload.apps[0].bundleIdentifier == nil ? payload.apps[0] : nil)
        guard let app = matchedApp else {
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
        let downloadURL = downloadURLString.flatMap(URL.init(string:)).flatMap { url -> URL? in
            guard url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty else { return nil }
            return url
        }
        let releaseURLString = latestEntry?.releaseURL ?? app.releaseURL
        let releasePageURL = releaseURLString.flatMap(URL.init(string:)).flatMap { url -> URL? in
            guard url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty else { return nil }
            return url
        } ?? AppReleaseEndpoints.githubReleasePageURL(for: version)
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

        if let dateOnlyRegex = try? NSRegularExpression(pattern: #"^(\d{4})-(\d{2})-(\d{2})$"#),
           let match = dateOnlyRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: (trimmed as NSString).length)) {
            let ns = trimmed as NSString
            if let y = Int(ns.substring(with: match.range(at: 1))),
               let m = Int(ns.substring(with: match.range(at: 2))), (1...12).contains(m),
               let d = Int(ns.substring(with: match.range(at: 3))), (1...31).contains(d) {
                var cal = Calendar(identifier: .gregorian)
                cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
                if let validDate = cal.date(from: DateComponents(year: y, month: m, day: d)),
                   cal.component(.month, from: validDate) == m,
                   cal.component(.day, from: validDate) == d {
                    return "\(y)年\(m)月\(d)日"
                }
            }
        }

        let date = isoWithFractional.date(from: trimmed) ?? isoStandard.date(from: trimmed)
        guard let date else { return trimmed }

        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = extractISOTimeZone(from: trimmed)
            ?? TimeZone(identifier: "Asia/Shanghai")
            ?? .gmt
        formatter.dateFormat = "yyyy年M月d日"
        return formatter.string(from: date)
    }

    private static func extractISOTimeZone(from isoString: String) -> TimeZone? {
        if isoString.hasSuffix("Z") || isoString.hasSuffix("z") {
            return TimeZone(secondsFromGMT: 0)
        }
        let ns = isoString as NSString
        guard let regex = try? NSRegularExpression(pattern: #"([+-])(\d{2}):?(\d{2})$"#),
              let match = regex.firstMatch(in: isoString, range: NSRange(location: 0, length: ns.length)),
              let hours = Int(ns.substring(with: match.range(at: 2))),
              let minutes = Int(ns.substring(with: match.range(at: 3))),
              hours <= 14, minutes < 60 else {
            return nil
        }
        let sign = ns.substring(with: match.range(at: 1)) == "-" ? -1 : 1
        return TimeZone(secondsFromGMT: sign * (hours * 3600 + minutes * 60))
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
