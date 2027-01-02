import Foundation

enum DiagnosticsLogExporter {
    static let defaultWindow: TimeInterval = 15 * 60
    static let defaultLimit = 2_000
    static let maxLimit = 2_000
    private static let tempDirectoryPrefix = "NeoMusicDiagnostics-"

    struct Entry: Sendable {
        let date: Date
        let category: String
        let level: String
        let message: String
    }

    struct Environment: Sendable, Equatable {
        let appVersion: String
        let buildNumber: String
        let buildConfiguration: String
        let osVersion: String
        let deviceModel: String
        let deviceIdiom: String
        let networkStatus: String
        let accountState: String
        let wifiQuality: String?
        let cellularQuality: String?
        let downloadQuality: String?
        let downloadAllowsCellular: Bool?
        let immersiveMode: Bool
        let autoMixEnabled: Bool
        let songTransition: String

        static func songTransitionSummary(from defaults: UserDefaults) -> (autoMixEnabled: Bool, transition: String) {
            let enabled: Bool
            if defaults.object(forKey: AppDefaultsKey.songTransitionEnabled) != nil {
                enabled = defaults.bool(forKey: AppDefaultsKey.songTransitionEnabled)
            } else {
                enabled = defaults.bool(forKey: AppDefaultsKey.autoMixEnabled)
            }
            guard enabled else { return (false, "off") }
            let style = SongTransitionStyle(rawValue: defaults.string(forKey: AppDefaultsKey.songTransitionStyle) ?? "") ?? .autoMix
            switch style {
            case .autoMix:
                let threshold = AutoMixThreshold(rawValue: defaults.string(forKey: AppDefaultsKey.autoMixThreshold) ?? "") ?? .standard
                return (true, "automix:\(threshold.rawValue)")
            case .crossfade:
                let duration: Int
                if defaults.object(forKey: AppDefaultsKey.crossfadeDuration) != nil {
                    duration = Int(LocalPlaybackEngine.clampedCrossfadeDuration(defaults.double(forKey: AppDefaultsKey.crossfadeDuration)))
                } else {
                    duration = Int(LocalPlaybackEngine.defaultCrossfadeDuration)
                }
                return (false, "crossfade:\(duration)s")
            }
        }

        var headerLines: [String] {
            [
                "app=\(sanitizeHeaderField(appVersion)) build=\(sanitizeHeaderField(buildNumber)) config=\(sanitizeHeaderField(buildConfiguration)) os=\(sanitizeHeaderField(osVersion)) device=\(sanitizeHeaderField(deviceModel)) idiom=\(sanitizeHeaderField(deviceIdiom))",
                "network=\(sanitizeHeaderField(networkStatus)) account=\(sanitizeHeaderField(accountState)) immersive=\(immersiveMode) automix=\(autoMixEnabled) transition=\(sanitizeHeaderField(songTransition))",
                "quality wifi=\(sanitizeHeaderField(wifiQuality ?? "none")) cellular=\(sanitizeHeaderField(cellularQuality ?? "none")) download=\(sanitizeHeaderField(downloadQuality ?? "none")) download_cellular=\(downloadAllowsCellular.map(String.init) ?? "none")"
            ]
        }

        private func sanitizeHeaderField(_ value: String) -> String {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return "unknown" }
            return trimmed.components(separatedBy: .newlines).joined(separator: " ")
        }

        static func hardwareModel() -> String {
            var info = utsname()
            guard uname(&info) == 0 else { return "unknown" }
            return withUnsafePointer(to: &info.machine) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(_SYS_NAMELEN)) {
                    String(cString: $0)
                }
            }
        }
    }

    static func defaultFilename(date: Date = Date(), timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "NeoMusic-Diagnostics-\(formatter.string(from: date)).txt"
    }

    static func formatReport(entries: [Entry], start: Date, end: Date, limit: Int,
                             environment: Environment? = nil) -> String {
        let iso = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        var lines = [
            "NeoMusic diagnostics v2",
            "from=\(iso.format(start)) through=\(iso.format(end)) records=\(entries.count) limit=\(limit)"
        ]
        if let environment {
            lines.append(contentsOf: environment.headerLines)
        }
        for entry in entries {
            lines.append("\(iso.format(entry.date)) [\(entry.category)] \(entry.level) \(singleLine(entry.message))")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    @concurrent static func report(window: TimeInterval = defaultWindow, limit: Int = defaultLimit,
                                   environment: Environment? = nil) async throws -> String {
        try Task.checkCancellation()
        let end = Date()
        let interval = window.isFinite ? min(max(0, window), 24 * 60 * 60) : 0
        let start = end.addingTimeInterval(-interval)
        let maximum = min(max(0, limit), maxLimit)
        let logs = maximum > 0 ? try recentEntries(from: start, through: end, limit: maximum) : []
        try Task.checkCancellation()
        return formatReport(entries: logs, start: start, end: end, limit: maximum, environment: environment)
    }

    @concurrent static func writeTemporaryReport(window: TimeInterval = defaultWindow,
                                                 limit: Int = defaultLimit,
                                                 environment: Environment? = nil,
                                                 directory: URL? = nil,
                                                 now: Date = Date()) async throws -> URL {
        let content = try await report(window: window, limit: limit, environment: environment)
        try Task.checkCancellation()
        let root = directory ?? FileManager.default.temporaryDirectory
        let folder = root.appendingPathComponent(tempDirectoryPrefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fileURL = folder.appendingPathComponent(defaultFilename(date: now), isDirectory: false)
        do {
            try Data(content.utf8).write(to: fileURL, options: .atomic)
            return fileURL
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    static func removeTemporaryReport(at url: URL) {
        let parent = url.deletingLastPathComponent()
        if parent.lastPathComponent.hasPrefix(tempDirectoryPrefix) {
            try? FileManager.default.removeItem(at: parent)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func singleLine(_ value: String) -> String {
        sanitize(value).components(separatedBy: .newlines).joined(separator: " ")
    }

    private static let unconditionalRedactions = [
        #"(?i)\b(?:set-cookie|cookie|proxy-authorization|authorization)["']?[ \t]*[:=][^\r\n]*(?:(?:\r\n|\r|\n)[ \t]+[^\r\n]*)*"#,
        #"(?i)(?<![\w/])(?:file:(?:\\?/){2})?(?:\\?/)(?:Users|home|Volumes|private|var|tmp|Applications|Library)(?:\\?/)(?:(?![ \t]+(?:and\b|or\b|to\b|from\b|[a-z_][a-z0-9_-]*[=:]))[^"'\r\n,;<>|)])*"#,
        #"(?i)\b[a-z][a-z0-9+.-]*(?::(?:\\?/){2}|%3a(?:%2f){2})[^\s"'<>\]),;]*"#,
        #"(?i)(?<![\w-])(?:nickname|username|keyword|search_?query)["']?[ \t]*[:=][ \t]*(?:"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|(?:(?![ \t]+[a-z_][a-z0-9_-]*[=:])[^"'\r\n,;}&])+)?"#,
        #"(?i)(?<![\w-])(?:music_u|__csrf|nmtid|access[_-]?token|refresh[_-]?token|id[_-]?token|token|password|passwd|secret|email|phone|mobile|uid|user_?id|owner_?id)["']?[ \t]*[:=][ \t]*(?:"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|[^\s,;}&]+)?"#,
        #"(?i)\b(?:bearer|basic)[ \t]+[a-z0-9_.+/=-]+"#,
        #"(?i)[a-z0-9.!#$%&'*+/=?^_{}|~-]+@[a-z0-9.-]+\.[a-z]{2,}"#,
    ].map { try! NSRegularExpression(pattern: $0) }

    private static let phoneOrBareIDRedaction = try! NSRegularExpression(
        pattern: #"(?<![\w.])\+?(?:\(?[0-9]\)?[ \t.-]*){6,14}[0-9](?![\w.])"#
    )
    private static let longTokenRedaction = try! NSRegularExpression(
        pattern: #"(?<![a-zA-Z0-9_+/\-])(?:[a-zA-Z0-9_+/\-]{24,}={0,2}|[a-zA-Z0-9_+/\-]{22,23}={1,2})(?![a-zA-Z0-9_+/=-])"#
    )
    private static let preservedPublicTokens = try! NSRegularExpression(
        pattern: #"\b(?:song|playlist|album|artist|source|track|catalog)_id=[0-9]{1,15}\b|\bpath=/api/[a-zA-Z0-9/_.-]+|\b(?:position|pos|target|elapsed_ms|diff_ms|lead_ms|buffered_ms|raw|raw_audible|mono_audible|cursor|enqueued|history_end|prev|next|before|after|engine|audible|duration|ms|attempts|index|count|code|reason|seq|rate)=-?[0-9]+(?:\.[0-9]+)?\b"#
    )

    static func sanitize(_ value: String) -> String {
        let stage1 = unconditionalRedactions.reduce(value) { result, rule in
            rule.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result),
                                          withTemplate: "[REDACTED]")
        }
        let stage2 = replaceMatches(in: stage1, using: phoneOrBareIDRedaction, preserving: preservedPublicTokens)
        return replaceMatches(in: stage2, using: longTokenRedaction, preserving: preservedPublicTokens)
    }

    private static func replaceMatches(in text: String, using rule: NSRegularExpression,
                                       preserving allowlist: NSRegularExpression) -> String {
        let fullRange = NSRange(text.startIndex..., in: text)
        let matches = rule.matches(in: text, range: fullRange)
        guard !matches.isEmpty else { return text }
        let protected = allowlist.matches(in: text, range: fullRange).map(\.range)
        let filtered = matches.filter { match in
            !protected.contains { NSIntersectionRange($0, match.range).length > 0 }
        }
        guard !filtered.isEmpty else { return text }
        let mutable = NSMutableString(string: text)
        for match in filtered.reversed() {
            mutable.replaceCharacters(in: match.range, with: "[REDACTED]")
        }
        return mutable as String
    }
}
