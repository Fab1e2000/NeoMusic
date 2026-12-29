import Foundation

struct LyricsWord: Equatable, Sendable {
    let text: String
    let start: TimeInterval
    let end: TimeInterval
}

struct LyricsLine: Identifiable, Equatable, Sendable {
    let id: Int
    let time: TimeInterval
    let text: String
    var translation: String = ""
    var words: [LyricsWord] = []
}

struct LyricsDocument: Equatable, Sendable {
    var lines: [LyricsLine] = []
    var plainText = ""
    var source = ""
    var isEmpty: Bool {
        if lines.isEmpty { return plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return lines.allSatisfy {
            $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && $0.translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
    var hasWordTimings: Bool {
        lines.contains { !$0.words.isEmpty }
    }
    var hasTranslation: Bool {
        lines.contains { !$0.translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private struct ParsedEntry {
        let words: [LyricsWord]
        let rawTime: TimeInterval
        let time: TimeInterval
        let text: String
    }

    private struct ParsedLineTokens {
        let times: [TimeInterval]
        let remainder: String
        let metadataOnly: Bool
        let offsetSeconds: Double?
        var words: [LyricsWord] = []
        var hasOpenFinalWord: Bool = false
    }

    enum AugmentedClock: Equatable, Sendable {
        case originalLRC
        case standaloneYRC
    }

    struct AugmentedLyrics: Equatable, Sendable {
        let text: String
        let clock: AugmentedClock
    }

    private static let translationMatchToleranceMS = 50
    private static let crossClockTranslationToleranceMS = 1000
    private typealias TimedText = (index: Int, ms: Int, text: String)

    static func parse(_ text: String) -> Self {
        let timeline = Timeline(text)
        return timeline.document(in: timeline.tokens.indices)
    }

    static let storedTranslationMarker = "[neomusic:translation]"

    static func storedText(original: String, translation: String) -> String {
        let translation = translation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !translation.isEmpty else { return original }
        return original + "\n" + storedTranslationMarker + "\n" + translation
    }

    static func decodeStored(_ text: String) -> Self {
        decodeSingleStream(text, source: "")
    }

    static func merge(original: String, translation: String, source: String = "") -> Self {
        let translated = parse(translation)
        let hasTranslatedLines = translated.lines.contains { !$0.text.isEmpty }
        guard hasTranslatedLines else {
            return decodeSingleStream(original, source: source)
        }
        let base = parse(original)
        guard !base.lines.isEmpty else { return base }
        let fallbackTolerance = base.hasWordTimings ? crossClockTranslationToleranceMS : nil
        let lines = attachTranslations(
            base.lines,
            from: translated.lines,
            fallbackToleranceMS: fallbackTolerance
        )
        return Self(lines: lines, plainText: lines.map(\.text).joined(separator: "\n"), source: source)
    }

    private static func decodeSingleStream(_ text: String, source: String) -> Self {
        let normalized = text
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let rawLines = normalized.split(separator: "\n", omittingEmptySubsequences: false)

        if let markerIndex = rawLines.firstIndex(where: {
            $0.trimmingCharacters(in: .whitespaces) == storedTranslationMarker
        }) {
            let original = rawLines[..<markerIndex].joined(separator: "\n")
            let translation = rawLines[(markerIndex + 1)...].joined(separator: "\n")
            return merge(original: original, translation: translation, source: source)
        }

        let timeline = Timeline(rawLines: rawLines)
        if let split = timeline.stackedSplit() {
            let base = timeline.document(in: 0..<split)
            let translation = timeline.document(in: split..<timeline.tokens.count)
            let lines = attachTranslations(base.lines, from: translation.lines)
            return Self(lines: lines, plainText: lines.map(\.text).joined(separator: "\n"), source: source)
        }

        let range = timeline.tokens.indices
        let entries = timeline.entries(in: range)
        if let folded = foldInterleavedTranslations(entries) {
            return Self(lines: folded, plainText: folded.map(\.text).joined(separator: "\n"), source: source)
        }
        return timeline.document(from: entries, rows: range, source: source)
    }

    private struct Timeline {
        struct IndexedEntry {
            let row: Int
            let time: TimeInterval
            let text: String
        }

        struct Segment {
            var offset: Double?
            var maximumTime: TimeInterval?
            var nonEmptyCount = 0

            mutating func include(_ token: ParsedLineTokens, latest: Bool) {
                if let offset = token.offsetSeconds, latest || self.offset == nil { self.offset = offset }
                if let time = token.times.max() {
                    maximumTime = max(maximumTime ?? time, time)
                    if !token.remainder.isEmpty { nonEmptyCount += token.times.count }
                }
            }

            var appliedOffset: Double {
                guard let offset, let maximumTime, milliseconds(max(0, maximumTime - offset)) != nil else { return 0 }
                return offset
            }
        }

        let tokens: [ParsedLineTokens]
        let indexed: [IndexedEntry]

        init(_ text: String) {
            let cleaned = text.contains("\u{FEFF}") ? text.replacingOccurrences(of: "\u{FEFF}", with: "") : text
            let lines = cleaned.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            self.init(rawLines: lines)
        }

        init(rawLines: [Substring]) {
            tokens = rawLines.map(parseLineTokens)
            var items: [IndexedEntry] = []
            items.reserveCapacity(tokens.count)
            for (row, token) in tokens.enumerated() {
                for time in token.times {
                    items.append(IndexedEntry(row: row, time: time, text: token.remainder))
                }
            }
            items.sort { $0.time < $1.time }
            indexed = items
        }

        func entries(in rows: Range<Int>) -> [ParsedEntry] {
            let segment = tokens[rows].reduce(into: Segment()) { $0.include($1, latest: true) }
            let offset = segment.appliedOffset
            let scoped = indexed.filter { rows.contains($0.row) }
            return scoped.enumerated().map { position, entry in
                let token = tokens[entry.row]
                let shift = entry.time - (token.times.first ?? entry.time) - offset
                var words = token.words.map {
                    LyricsWord(text: $0.text, start: max(0, $0.start + shift), end: max(0, $0.end + shift))
                }
                if token.hasOpenFinalWord, let last = words.last {
                    let nextStart: TimeInterval? = scoped[(position + 1)...]
                        .first { !$0.text.isEmpty && $0.time > entry.time }
                        .map { max(0, $0.time - offset) }
                    if let nextStart, nextStart > last.start, last.end > nextStart {
                        words[words.count - 1] = LyricsWord(text: last.text, start: last.start, end: nextStart)
                    }
                }
                return ParsedEntry(words: words.allSatisfy { $0.end > $0.start } ? words : [],
                                   rawTime: entry.time, time: max(0, entry.time - offset), text: entry.text)
            }
        }

        func document(in rows: Range<Int>, source: String = "") -> LyricsDocument {
            document(from: entries(in: rows), rows: rows, source: source)
        }

        func document(from entries: [ParsedEntry], rows: Range<Int>, source: String = "") -> LyricsDocument {
            let lines = entries.enumerated().map { index, entry in
                LyricsLine(id: index, time: entry.time, text: entry.text, words: entry.words)
            }
            let plain: [String]
            if lines.isEmpty {
                var kept: [String] = []
                for token in tokens[rows] where token.times.isEmpty && !token.metadataOnly {
                    if token.remainder.isEmpty {
                        if let last = kept.last, !last.isEmpty { kept.append("") }
                    } else {
                        kept.append(token.remainder)
                    }
                }
                while kept.last?.isEmpty == true { kept.removeLast() }
                plain = kept
            } else {
                plain = lines.map(\.text)
            }
            return LyricsDocument(lines: lines, plainText: plain.joined(separator: "\n"), source: source)
        }

        func stackedSplit() -> Int? {
            var maxSeenEarliest: TimeInterval?
            var splitStart = 0
            var splits: [Int] = []
            for (row, token) in tokens.enumerated() {
                if let earliest = token.times.min() {
                    if let previousMax = maxSeenEarliest, earliest < previousMax - 0.001, splits.last != splitStart {
                        splits.append(splitStart)
                    }
                    maxSeenEarliest = max(maxSeenEarliest ?? earliest, earliest)
                } else if token.metadataOnly || token.remainder.isEmpty {
                    continue
                }
                splitStart = row + 1
            }
            guard !splits.isEmpty else { return nil }

            var candidateSuffixes: [Int: Segment] = [:]
            var suffix = Segment()
            var nextSplit = splits.last
            var remainingSplits = splits.dropLast()
            for row in tokens.indices.reversed() {
                suffix.include(tokens[row], latest: false)
                if row == nextSplit {
                    candidateSuffixes[row] = suffix
                    nextSplit = remainingSplits.popLast()
                    if nextSplit == nil { break }
                }
            }

            let timedText = indexed.filter { !$0.text.isEmpty }
            var prefix = Segment()
            var prefixEnd = 0
            for split in splits {
                for row in prefixEnd..<split { prefix.include(tokens[row], latest: true) }
                prefixEnd = split
                guard prefix.nonEmptyCount > 0, let suffix = candidateSuffixes[split], suffix.nonEmptyCount > 0 else { continue }
                if qualifies(split: split, prefix: prefix, suffix: suffix, timedText: timedText) { return split }
            }
            return nil
        }

        private func qualifies(split: Int, prefix: Segment, suffix: Segment, timedText: [IndexedEntry]) -> Bool {
            let baseOffset = prefix.appliedOffset
            let translationOffset = suffix.appliedOffset
            let tolerance = translationMatchToleranceMS
            let maxMisses = suffix.nonEmptyCount / 4
            let requiredMatches = suffix.nonEmptyCount - maxMisses
            let count = timedText.count
            var matched = 0, missed = 0, nonzero = 0
            var lower = 0
            for translation in timedText where translation.row >= split {
                guard let target = milliseconds(max(0, translation.time - translationOffset)) else { continue }
                let earliest = target - tolerance
                while lower < count {
                    let ms = milliseconds(max(0, timedText[lower].time - baseOffset)) ?? Int.max
                    if ms < earliest { lower += 1 } else { break }
                }
                var hasMatch = false
                var scan = lower
                while scan < count {
                    let item = timedText[scan]
                    guard let ms = milliseconds(max(0, item.time - baseOffset)), ms - target <= tolerance else { break }
                    if item.row < split && item.text != translation.text {
                        hasMatch = true
                        break
                    }
                    scan += 1
                }
                if hasMatch {
                    matched += 1
                    if target > 0 { nonzero += 1 }
                } else {
                    missed += 1
                    if missed > maxMisses { return false }
                }
                if matched >= requiredMatches && nonzero >= 2 { return true }
            }
            guard matched >= requiredMatches, nonzero == 1, suffix.nonEmptyCount == 1,
                  let first = timedText.first(where: { $0.row < split }),
                  let last = timedText.last(where: { $0.row < split }) else { return false }
            return milliseconds(max(0, first.time - baseOffset)) == milliseconds(max(0, last.time - baseOffset))
        }
    }

    private static let metadataTagKeys: Set<String> = ["ar", "al", "ti", "by", "length", "re", "ve", "au", "id", "tool"]
    private static let inlineWordTagRegex = try! NSRegularExpression(
        pattern: #"<[ \t]*\d{1,3}:\d{2}(?:[:.]\d{1,3}){0,2}[ \t]*>"#
    )

    private enum StructuredCreditJSONLine {
        case metadata
        case text(String)
    }

    private static func parseStructuredCreditJSONLine(_ text: Substring) -> StructuredCreditJSONLine? {
        guard text.first == "{", text.last == "}" else { return nil }
        guard let data = String(text).data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let components = json["c"] as? [Any] else {
            return nil
        }
        if json["t"] is NSNumber || json["t"] is String {
            return .metadata
        }
        let flattened = components
            .compactMap { ($0 as? [String: Any])?["tx"] as? String }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return flattened.isEmpty ? .metadata : .text(flattened)
    }

    private static func stripInlineWordTags(_ text: Substring) -> String {
        guard text.contains("<"), text.contains(">") else { return String(text) }
        let str = String(text)
        let replaced = inlineWordTagRegex.stringByReplacingMatches(
            in: str,
            range: NSRange(str.startIndex..., in: str),
            withTemplate: ""
        )
        return replaced.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func trimWhitespace(_ s: Substring) -> Substring {
        var start = s.startIndex
        var end = s.endIndex
        while start < end, s[start].isWhitespace { start = s.index(after: start) }
        while end > start {
            let prev = s.index(before: end)
            if s[prev].isWhitespace { end = prev } else { break }
        }
        return s[start..<end]
    }

    private static func parseLineTokens(_ raw: Substring) -> ParsedLineTokens {
        var remainder = trimWhitespace(raw)
        if let structured = parseStructuredCreditJSONLine(remainder) {
            switch structured {
            case .metadata:
                return ParsedLineTokens(times: [], remainder: "", metadataOnly: true, offsetSeconds: nil)
            case .text(let text):
                return ParsedLineTokens(times: [], remainder: text, metadataOnly: false, offsetSeconds: nil)
            }
        }
        var times: [TimeInterval] = []
        var metadataOnly = false
        var offsetSeconds: Double?
        while remainder.first == "[", let end = remainder.firstIndex(of: "]") {
            let token = remainder[remainder.index(after: remainder.startIndex)..<end]
            guard let colon = token.firstIndex(of: ":") else { break }
            let key = token[..<colon]
            let val = token[token.index(after: colon)...]
            if key.caseInsensitiveCompare("offset") == .orderedSame {
                if let value = Double(trimWhitespace(val)),
                   Int(exactly: value.rounded()) != nil {
                    offsetSeconds = value / 1000
                }
                metadataOnly = true
            } else if let timestamp = parseTimestamp(minutesPart: key, secondsPart: val) {
                times.append(timestamp)
            } else if key.count <= 6, metadataTagKeys.contains(key.lowercased()) {
                metadataOnly = true
            } else { break }
            remainder = trimWhitespace(remainder[remainder.index(after: end)...])
        }
        if let structured = parseStructuredCreditJSONLine(remainder) {
            switch structured {
            case .metadata:
                return ParsedLineTokens(times: [], remainder: "", metadataOnly: true, offsetSeconds: offsetSeconds)
            case .text(let text):
                return ParsedLineTokens(times: times, remainder: text, metadataOnly: false, offsetSeconds: offsetSeconds)
            }
        }
        let cleanedRemainder = stripInlineWordTags(remainder)
        let parsedInline: (words: [LyricsWord], hasOpenFinalWord: Bool) = remainder.contains("<")
            ? inlineWords(String(remainder), matching: cleanedRemainder, lineStart: times.count == 1 ? times[0] : nil)
            : ([], false)
        return ParsedLineTokens(times: times, remainder: cleanedRemainder, metadataOnly: metadataOnly,
                                offsetSeconds: offsetSeconds, words: parsedInline.words,
                                hasOpenFinalWord: parsedInline.hasOpenFinalWord)
    }

    private static func parseDecimalSeconds(_ raw: Substring) -> Double? {
        let trimmed = trimWhitespace(raw)
        guard !trimmed.isEmpty else { return nil }
        let normalized = trimmed.contains(",") ? trimmed.replacingOccurrences(of: ",", with: ".") : String(trimmed)
        let dotParts = normalized.split(separator: ".", omittingEmptySubsequences: false)
        guard dotParts.count == 2,
              !dotParts[0].isEmpty, dotParts[0].allSatisfy({ $0.isASCII && $0.isNumber }),
              !dotParts[1].isEmpty, dotParts[1].allSatisfy({ $0.isASCII && $0.isNumber }),
              let seconds = Double(normalized),
              seconds >= 0, seconds < 60 else { return nil }
        return seconds
    }

    private static func parseTimestamp(minutesPart: Substring, secondsPart: Substring) -> TimeInterval? {
        let firstTrimmed = trimWhitespace(minutesPart)
        guard !firstTrimmed.isEmpty else { return nil }
        let subparts = secondsPart.split(separator: ":", omittingEmptySubsequences: false)
        if subparts.count == 1 {
            let secondsTrimmed = trimWhitespace(secondsPart)
            let secondsValue = secondsTrimmed.contains(",") ? parseDecimalSeconds(secondsTrimmed) : Double(secondsTrimmed)
            guard let minutes = Double(firstTrimmed), minutes >= 0, minutes.isFinite,
                  let seconds = secondsValue,
                  seconds >= 0, seconds < 60 else { return nil }
            let time = minutes * 60 + seconds
            return milliseconds(time) == nil ? nil : time
        }
        if subparts.count == 2 {
            let p1 = trimWhitespace(subparts[0])
            let p2 = trimWhitespace(subparts[1])
            guard firstTrimmed.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let firstNum = Int(firstTrimmed), firstNum >= 0,
                  !p1.isEmpty, p1.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let secondNum = Int(p1), secondNum >= 0, secondNum < 60,
                  !p2.isEmpty else { return nil }
            if p2.contains(".") || p2.contains(",") {
                guard let seconds = parseDecimalSeconds(p2) else { return nil }
                let time = Double(firstNum) * 3600 + Double(secondNum) * 60 + seconds
                return milliseconds(time) == nil ? nil : time
            }
            guard p2.count <= 3, p2.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let seconds = Double("\(p1).\(p2)"), seconds >= 0, seconds < 60 else { return nil }
            let time = Double(firstNum) * 60 + seconds
            return milliseconds(time) == nil ? nil : time
        }
        if subparts.count == 3 {
            let p1 = trimWhitespace(subparts[0])
            let p2 = trimWhitespace(subparts[1])
            let p3 = trimWhitespace(subparts[2])
            guard firstTrimmed.allSatisfy({ $0.isASCII && $0.isNumber }),
                  p1.allSatisfy({ $0.isASCII && $0.isNumber }),
                  p2.allSatisfy({ $0.isASCII && $0.isNumber }),
                  p3.allSatisfy({ $0.isASCII && $0.isNumber }),
                  !p1.isEmpty, !p2.isEmpty, !p3.isEmpty, p3.count <= 3,
                  let hours = Int(firstTrimmed), hours >= 0,
                  let minutes = Int(p1), minutes >= 0, minutes < 60,
                  let seconds = Double("\(p2).\(p3)"), seconds >= 0, seconds < 60 else { return nil }
            let time = Double(hours) * 3600 + Double(minutes) * 60 + seconds
            return milliseconds(time) == nil ? nil : time
        }
        return nil
    }

    private static func milliseconds(_ time: TimeInterval) -> Int? {
        Int(exactly: (time * 1000).rounded())
    }

    private static func timedText(_ lines: [LyricsLine]) -> [TimedText] {
        lines.enumerated().compactMap { index, line in
            guard !line.text.isEmpty, let ms = milliseconds(line.time) else { return nil }
            return (index, ms, line.text)
        }
    }

    private static func nearbyText(in lines: [TimedText], at ms: Int, toleranceMS: Int = translationMatchToleranceMS) -> ArraySlice<TimedText> {
        var lower = 0
        var upper = lines.count
        let earliest = ms - toleranceMS
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if lines[middle].ms < earliest {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return lines[lower...].prefix { $0.ms - ms <= toleranceMS }
    }

    private static func deduplicated(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    static func attachTranslations(
        _ baseLines: [LyricsLine],
        from translatedLines: [LyricsLine],
        toleranceMS: Int = translationMatchToleranceMS,
        fallbackToleranceMS: Int? = nil
    ) -> [LyricsLine] {
        let nonEmptyTranslated = timedText(translatedLines)
        let eligibleBase = timedText(baseLines)
        var matchedByBaseIndex: [String] = Array(repeating: "", count: baseLines.count)

        if !nonEmptyTranslated.isEmpty, !eligibleBase.isEmpty {
            struct CandidatePair {
                let baseIndex: Int
                let transPosition: Int
                let distance: Int
                let text: String
            }

            var usedBase = Set<Int>()
            var usedTrans = Set<Int>()

            func matchPass(windowMS: Int) {
                var candidates: [CandidatePair] = []
                candidates.reserveCapacity(nonEmptyTranslated.count * 2)
                for (transPos, item) in nonEmptyTranslated.enumerated() where !usedTrans.contains(transPos) {
                    for candidate in nearbyText(in: eligibleBase, at: item.ms, toleranceMS: windowMS)
                    where !usedBase.contains(candidate.index) && candidate.text != item.text {
                        let distance = abs(candidate.ms - item.ms)
                        if distance <= windowMS {
                            candidates.append(CandidatePair(
                                baseIndex: candidate.index,
                                transPosition: transPos,
                                distance: distance,
                                text: item.text
                            ))
                        }
                    }
                }

                candidates.sort { lhs, rhs in
                    if lhs.distance != rhs.distance { return lhs.distance < rhs.distance }
                    if lhs.baseIndex != rhs.baseIndex { return lhs.baseIndex < rhs.baseIndex }
                    return lhs.transPosition < rhs.transPosition
                }

                for pair in candidates {
                    guard !usedBase.contains(pair.baseIndex), !usedTrans.contains(pair.transPosition) else { continue }
                    usedBase.insert(pair.baseIndex)
                    usedTrans.insert(pair.transPosition)
                    matchedByBaseIndex[pair.baseIndex] = pair.text
                }
            }

            matchPass(windowMS: toleranceMS)
            if let fallbackToleranceMS,
               fallbackToleranceMS > toleranceMS,
               usedTrans.count < nonEmptyTranslated.count,
               usedBase.count < eligibleBase.count {
                matchPass(windowMS: fallbackToleranceMS)
            }
        }

        return baseLines.enumerated().map { index, line in
            LyricsLine(
                id: line.id,
                time: line.time,
                text: line.text,
                translation: matchedByBaseIndex[index], words: line.words
            )
        }
    }

    private static func foldInterleavedTranslations(_ entries: [ParsedEntry]) -> [LyricsLine]? {
        guard entries.count >= 2 else { return nil }
        struct Group {
            let rawMS: Int
            let time: TimeInterval
            var texts: [String]
            var words: [LyricsWord]
        }
        var groups: [Group] = []
        groups.reserveCapacity(entries.count)
        for entry in entries {
            guard let rawMS = milliseconds(entry.rawTime) else { continue }
            if let lastIndex = groups.indices.last, groups[lastIndex].rawMS == rawMS {
                if groups[lastIndex].texts.allSatisfy(\.isEmpty) { groups[lastIndex].words = entry.words }
                groups[lastIndex].texts.append(entry.text)
            } else {
                groups.append(Group(rawMS: rawMS, time: entry.time, texts: [entry.text], words: entry.words))
            }
        }

        var nonZeroNonEmptyGroups = 0
        var nonZeroPairedGroups = 0
        let distinctTextsPerGroup: [[String]] = groups.map { group in
            let distinct = deduplicated(group.texts.filter { !$0.isEmpty })
            if group.rawMS > 0, !distinct.isEmpty {
                nonZeroNonEmptyGroups += 1
                if distinct.count >= 2 { nonZeroPairedGroups += 1 }
            }
            return distinct
        }

        let qualifies = nonZeroPairedGroups >= 2
            || (nonZeroPairedGroups == 1 && nonZeroNonEmptyGroups == 1)
        guard qualifies else { return nil }

        return groups.enumerated().map { index, group in
            let distinct = distinctTextsPerGroup[index]
            let primary = distinct.first ?? ""
            let translation = distinct.dropFirst().joined(separator: "\n")
            return LyricsLine(id: index, time: group.time, text: primary, translation: translation, words: group.words)
        }
    }
}

extension LyricsDocument {
    private static func estimatedWordDuration(_ text: String) -> TimeInterval {
        let nonWhitespace = text.filter { !$0.isWhitespace }
        guard !nonWhitespace.isEmpty else { return 0.12 }
        let units = max(1, nonWhitespace.reduce(into: 0) { count, char in
            let scalar = char.unicodeScalars.first?.value ?? 0
            if (0x2E80...0x9FFF).contains(scalar) || (0xAC00...0xD7AF).contains(scalar) || (0x3040...0x30FF).contains(scalar) {
                count += 1
            } else if char.isLetter || char.isNumber {
                count += 0
            }
        })
        let asciiWords = nonWhitespace.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.count
        let totalUnits = max(1, units == 1 && asciiWords > 0 && !nonWhitespace.contains(where: { !$0.isASCII }) ? asciiWords : units)
        return min(2.4, max(0.25, Double(totalUnits) * 0.35))
    }

    private static func isJoinableGlue(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy { $0.isWhitespace || $0.isPunctuation }
    }

    private static func trimmingLeadingWhitespace(_ text: String) -> String {
        guard let firstNonWS = text.unicodeScalars.firstIndex(where: { !CharacterSet.whitespacesAndNewlines.contains($0) }) else {
            return ""
        }
        return String(text.unicodeScalars[firstNonWS...])
    }

    private static func trimmingTrailingWhitespace(_ text: String) -> String {
        let scalars = text.unicodeScalars
        var end = scalars.endIndex
        while end > scalars.startIndex {
            let prev = scalars.index(before: end)
            if CharacterSet.whitespacesAndNewlines.contains(scalars[prev]) {
                end = prev
            } else {
                break
            }
        }
        return String(scalars[..<end])
    }

    private static func creditRowIndices(in tokens: [ParsedLineTokens]) -> Set<Int> {
        let timedIndices = tokens.indices.filter {
            let token = tokens[$0]
            return !token.metadataOnly && !token.times.isEmpty && !token.remainder.isEmpty
        }
        guard !timedIndices.isEmpty else { return [] }
        var credits = Set<Int>()
        for index in timedIndices {
            if isCreditText(tokens[index].remainder, strictOnly: false) {
                credits.insert(index)
            } else {
                break
            }
        }
        for index in timedIndices.reversed() {
            if isCreditText(tokens[index].remainder, strictOnly: false) {
                credits.insert(index)
            } else {
                break
            }
        }
        for index in timedIndices where !credits.contains(index) {
            if isCreditText(tokens[index].remainder, strictOnly: true) {
                credits.insert(index)
            }
        }
        return credits
    }

    private static func isCreditText(_ rawText: String, strictOnly: Bool) -> Bool {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        let lower = text.lowercased()
        if creditCopyrightMarkers.contains(where: { lower.contains($0) }) { return true }
        guard let (rolePart, valuePart) = splitCreditRoleAndValue(text), !valuePart.isEmpty else { return false }
        let normalizedRole = rolePart.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedRole.isEmpty else { return false }
        if isRecognizedCreditRole(normalizedRole, strictOnly: strictOnly) { return true }
        let separators = CharacterSet(charactersIn: "/／、&+·,，")
        let parts = normalizedRole
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard parts.count >= 2 else { return false }
        return parts.allSatisfy { isRecognizedCreditRole($0, strictOnly: strictOnly) }
    }

    private static func splitCreditRoleAndValue(_ text: String) -> (role: String, value: String)? {
        if let index = text.firstIndex(where: { $0 == "：" || $0 == ":" }) {
            let role = String(text[..<index]).trimmingCharacters(in: .whitespacesAndNewlines)
            let value = String(text[text.index(after: index)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !role.isEmpty, role.count <= 28 { return (role, value) }
        }
        if let range = text.range(of: " by ", options: .caseInsensitive) {
            let role = String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let value = String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !role.isEmpty, role.count <= 28 { return (role, value) }
        }
        return nil
    }

    private static func isRecognizedCreditRole(_ role: String, strictOnly: Bool) -> Bool {
        if strictCreditRoles.contains(role) { return true }
        return !strictOnly && edgeCreditRoles.contains(role)
    }

    private static let creditCopyrightMarkers: [String] = [
        "未经著作权人许可", "未经许可", "未经授权", "不得翻唱", "不得以任何方式",
        "本歌曲来自", "版权所有", "版权归", "纯音乐，请欣赏", "此歌曲为没有填词的纯音乐",
        "all rights reserved"
    ]

    private static let strictCreditRoles: Set<String> = [
        "作词", "作曲", "编曲", "词曲", "作词人", "作曲人", "编曲人",
        "制作人", "制作", "联合制作人", "执行制作人", "配唱制作人", "音乐制作", "音乐制作人",
        "监制", "执行监制", "总监制", "音乐总监", "艺术总监", "制作统筹", "艺人统筹", "项目统筹", "统筹",
        "出品", "出品人", "出品方", "发行", "发行方", "企划", "总策划", "策划", "文案", "宣发", "宣传", "营销", "推广",
        "录音", "录音师", "录音室", "录音棚", "人声录音", "人声录音师", "人声录音室",
        "混音", "混音师", "混音室", "混音棚", "混音工程", "混音工程师",
        "母带", "母带师", "母带处理", "母带工程", "母带工程师", "母带后期", "母带后期处理",
        "和声", "和声编写", "和声演唱", "和声设计", "合声", "合声编写", "伴唱", "配唱",
        "人声编辑", "音频编辑", "修音", "声乐指导",
        "弦乐", "弦乐编写", "弦乐监制", "弦乐团", "管弦乐", "管乐", "铜管",
        "吉他", "电吉他", "木吉他", "箱琴", "贝斯", "电贝斯", "鼓", "架子鼓", "打击乐",
        "钢琴", "键盘", "合成器", "大提琴", "小提琴", "中提琴", "低音提琴",
        "视觉", "视觉设计", "封面", "封面设计", "平面设计", "美工",
        "版权", "词曲版权", "版权运营", "鸣谢", "特别鸣谢",
        "翻译", "歌词翻译", "歌词制作", "滚动歌词", "lrc", "lrc制作", "op", "sp", "op/sp",
        "lyrics", "lyric", "lyricist", "words",
        "composer", "composed", "composition", "music",
        "arranger", "arranged", "arrangement",
        "producer", "produced", "executive producer", "co-producer", "vocal producer",
        "mix", "mixed", "mixing", "mixing engineer",
        "master", "mastered", "mastering", "mastering engineer",
        "recording", "recorded", "recording engineer", "recording studio", "studio",
        "vocals", "vocal", "backing vocals", "background vocals", "chorus",
        "written", "writer", "songwriter",
        "copyright", "publisher", "publishing", "label", "distributor"
    ]

    private static let edgeCreditRoles: Set<String> = [
        "词", "曲", "编", "唱", "演唱", "原唱", "翻唱", "歌手", "艺人",
        "歌名", "歌曲", "专辑", "合音", "主唱",
        "singer", "artist", "song", "album", "title", "by"
    ]

    // Empty spans between two timestamps encode a rest, not a longer sung word.
    // Supports standard A2 enhanced LRC forms: optional opening tag (using line start)
    // and optional closing tag on the final word (capped later against the next line).
    private static func inlineWords(
        _ raw: String,
        matching text: String,
        lineStart: TimeInterval? = nil
    ) -> (words: [LyricsWord], hasOpenFinalWord: Bool) {
        let tags = inlineWordTagRegex.matches(in: raw, range: NSRange(raw.startIndex..., in: raw))
        guard !tags.isEmpty else { return ([], false) }
        var words: [LyricsWord] = []
        var previous: (end: String.Index, time: Double)?
        var hasOpenFinalWord = false

        if let firstRange = Range(tags[0].range, in: raw), firstRange.lowerBound > raw.startIndex {
            let leading = String(raw[raw.startIndex..<firstRange.lowerBound])
            let trimmedLeading = leading.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedLeading.isEmpty {
                guard let lineStart else { return ([], false) }
                previous = (raw.startIndex, lineStart)
            }
        }

        for tag in tags {
            guard let range = Range(tag.range, in: raw) else { return ([], false) }
            let parts = raw[range].dropFirst().dropLast().split(separator: ":", maxSplits: 1)
            guard parts.count == 2, let time = parseTimestamp(minutesPart: parts[0], secondsPart: parts[1])
            else { return ([], false) }
            if let previous {
                guard time >= previous.time else { return ([], false) }
                let syllable = String(raw[previous.end..<range.lowerBound])
                if !syllable.isEmpty {
                    if time > previous.time {
                        words.append(.init(text: syllable, start: previous.time, end: time))
                    } else if isJoinableGlue(syllable), !words.isEmpty {
                        let last = words[words.count - 1]
                        words[words.count - 1] = .init(text: last.text + syllable, start: last.start, end: last.end)
                    } else {
                        return ([], false)
                    }
                }
            }
            previous = (range.upperBound, time)
        }

        if let previous, previous.end < raw.endIndex {
            let trailing = String(raw[previous.end..<raw.endIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !trailing.isEmpty {
                let rawTrailing = String(raw[previous.end..<raw.endIndex])
                let trimmedEnd = trimmingTrailingWhitespace(rawTrailing)
                let estEnd = previous.time + estimatedWordDuration(trimmedEnd)
                words.append(.init(text: trimmedEnd, start: previous.time, end: estEnd))
                hasOpenFinalWord = true
            }
        }

        while let first = words.first {
            let trimmedStart = trimmingLeadingWhitespace(first.text)
            if trimmedStart == first.text { break }
            if trimmedStart.isEmpty {
                words.removeFirst()
            } else {
                words[0] = .init(text: trimmedStart, start: first.start, end: first.end)
                break
            }
        }
        while let last = words.last {
            let trimmedEnd = trimmingTrailingWhitespace(last.text)
            if trimmedEnd == last.text { break }
            if trimmedEnd.isEmpty {
                words.removeLast()
            } else {
                words[words.count - 1] = .init(text: trimmedEnd, start: last.start, end: last.end)
                break
            }
        }

        return words.map(\.text).joined() == text ? (words, hasOpenFinalWord) : ([], false)
    }

    private static func relaxedMatchKey(_ text: String) -> String {
        text.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation && !$0.isSymbol }
    }

    private static func parseAndRepairYRCSpans(
        body: Substring,
        lineStart: Int,
        lineDuration: Int
    ) -> [(start: Int, end: Int, text: String)]? {
        let rawBody = String(body)
        let tagPattern = /\(([0-9]+),([0-9]+),[0-9]+\)/
        let matches = rawBody.matches(of: tagPattern)
        guard !matches.isEmpty else { return nil }
        let prefixBeforeFirst = rawBody[rawBody.startIndex..<matches[0].range.lowerBound]
        guard prefixBeforeFirst.allSatisfy(\.isWhitespace) else { return nil }

        struct RawSpan {
            var start: Int
            var end: Int
            var text: String
        }

        var rawSpans: [RawSpan] = []
        rawSpans.reserveCapacity(matches.count)
        var trailingBoundary: Int?

        for index in matches.indices {
            let match = matches[index]
            guard let start = Int(match.output.1),
                  let duration = Int(match.output.2),
                  start < 60_000_000,
                  duration >= 0,
                  duration < 60_000_000 - start else { return nil }
            let textStart = match.range.upperBound
            let textEnd = index + 1 < matches.count ? matches[index + 1].range.lowerBound : rawBody.endIndex
            let chunk = String(rawBody[textStart..<textEnd])
            if chunk.isEmpty {
                trailingBoundary = start
                continue
            }
            trailingBoundary = nil
            rawSpans.append(RawSpan(start: start, end: start + duration, text: chunk))
        }
        guard !rawSpans.isEmpty else { return nil }

        let lineEnd = lineStart + max(0, lineDuration)
        var repaired: [(start: Int, end: Int, text: String)] = []
        repaired.reserveCapacity(rawSpans.count)

        for index in rawSpans.indices {
            var start = rawSpans[index].start
            var end = rawSpans[index].end
            let text = rawSpans[index].text

            if let previous = repaired.last {
                if start < previous.start - 50 { return nil }
                if start < previous.start { start = previous.start }
            }

            if end <= start {
                if isJoinableGlue(text), !repaired.isEmpty {
                    let last = repaired[repaired.count - 1]
                    repaired[repaired.count - 1] = (last.start, last.end, last.text + text)
                    continue
                }
                let nextStart: Int? = index + 1 < rawSpans.count ? rawSpans[index + 1].start : trailingBoundary
                let estimated = Int((estimatedWordDuration(text) * 1000).rounded())
                if let nextStart, nextStart > start {
                    end = min(nextStart, start + max(80, estimated))
                } else if lineEnd > start {
                    end = lineEnd
                } else {
                    end = start + max(80, estimated)
                }
            }

            if let previous = repaired.last, previous.end > start {
                if start > previous.start {
                    repaired[repaired.count - 1].end = start
                } else {
                    let combinedEnd = max(previous.end, end)
                    if combinedEnd >= previous.start + 2 {
                        let split = previous.start + max(1, (combinedEnd - previous.start) / 2)
                        repaired[repaired.count - 1].end = split
                        start = split
                        end = max(split + 1, combinedEnd)
                    } else {
                        repaired[repaired.count - 1] = (previous.start, max(previous.start + 1, combinedEnd), previous.text + text)
                        continue
                    }
                }
            }

            guard end > start else { continue }
            repaired.append((start, end, text))
        }

        return repaired.isEmpty ? nil : repaired
    }

    // Keep the LRC line clock for translation matching. Encode timed spans in
    // enhanced LRC so embedded downloads and online playback share one parser.
    static func augment(_ original: String, yrc: String) -> String {
        augmentWithClock(original, yrc: yrc).text
    }

    static func augmentWithClock(_ original: String, yrc: String) -> AugmentedLyrics {
        guard !yrc.isEmpty else { return .init(text: original, clock: .originalLRC) }
        func tag(_ ms: Int) -> String {
            String(format: "%02d:%02d.%03d", ms / 60000, ms / 1000 % 60, ms % 1000)
        }
        // The two streams sometimes differ only in spacing or punctuation. Reapply
        // the original characters without changing the text used for display.
        func key(_ text: String) -> String { text.filter { !$0.isWhitespace } }
        typealias Span = (start: Int, end: Int, text: String)
        typealias Candidate = (ms: Int, spans: [Span])

        var exactCandidates: [String: [Candidate]] = [:]
        var relaxedCandidates: [String: [Candidate]] = [:]
        var fallbackEntries: [(startMS: Int, endMS: Int, spans: [Span])] = []

        for rawRow in yrc.split(whereSeparator: \.isNewline) {
            let row = trimWhitespace(rawRow)
            guard let header = row.prefixMatch(of: /^\[([0-9]+),([0-9]+)\]/),
                  let ms = Int(header.1), let lineDuration = Int(header.2),
                  ms < 60_000_000 else { continue }
            let rest = row[header.range.upperBound...]
            guard let spans = parseAndRepairYRCSpans(body: rest, lineStart: ms, lineDuration: lineDuration) else { continue }
            let text = spans.map(\.text).joined()
            let exact = key(text)
            guard !exact.isEmpty else { continue }
            exactCandidates[exact, default: []].append((ms, spans))
            let relaxed = relaxedMatchKey(text)
            if !relaxed.isEmpty {
                relaxedCandidates[relaxed, default: []].append((ms, spans))
            }
            let endMS = max(ms + lineDuration, spans.last?.end ?? ms)
            fallbackEntries.append((ms, endMS, spans))
        }

        fallbackEntries.sort { $0.startMS < $1.startMS }
        let fallbackRelaxedKeys = fallbackEntries.map { relaxedMatchKey($0.spans.map(\.text).joined()) }
        func buildStandaloneFallback(preserving unmatchedSung: [(effectiveMS: Int, text: String)],
                                     matchedPairs: [(lrcMS: Int, yrcMS: Int)],
                                     matchedYRCStartMS: Set<Int>) -> [String] {
            guard !fallbackEntries.isEmpty else { return [] }
            let sortedPairs = matchedPairs.sorted { $0.lrcMS < $1.lrcMS }
            let missingEntries: [(startMS: Int, endMS: Int, formatted: String)] = unmatchedSung.compactMap { entry in
                let relaxed = relaxedMatchKey(entry.text)
                guard !relaxed.isEmpty else { return nil }
                let shift: Int
                if let nearest = sortedPairs.min(by: { abs($0.lrcMS - entry.effectiveMS) < abs($1.lrcMS - entry.effectiveMS) }) {
                    shift = nearest.yrcMS - nearest.lrcMS
                } else {
                    shift = 0
                }
                var alignedMS = max(0, entry.effectiveMS + shift)
                let prevAnchor = sortedPairs.last { $0.lrcMS < entry.effectiveMS }
                let nextAnchor = sortedPairs.first { $0.lrcMS > entry.effectiveMS }
                if let prevAnchor, let nextAnchor, prevAnchor.yrcMS + 1 < nextAnchor.yrcMS - 1 {
                    alignedMS = min(max(alignedMS, prevAnchor.yrcMS + 1), nextAnchor.yrcMS - 1)
                } else if let prevAnchor {
                    alignedMS = max(alignedMS, prevAnchor.yrcMS + 1)
                } else if let nextAnchor, nextAnchor.yrcMS > 0 {
                    alignedMS = min(alignedMS, nextAnchor.yrcMS - 1)
                }

                // Distinguish wording variants / drifted matches from genuinely missing lines:
                // - Matched YRC lines already correspond to another LRC row, so only suppress exact start collisions.
                // - Unmatched YRC lines may be wording variants or drifted lines, so check their time window / text.
                let alreadyCoveredByYRC = fallbackEntries.enumerated().contains { index, yrcEntry in
                    let isMatchedYRC = matchedYRCStartMS.contains(yrcEntry.startMS)
                    if isMatchedYRC {
                        return abs(yrcEntry.startMS - alignedMS) <= 300
                    }
                    let inTimeWindow = (alignedMS >= yrcEntry.startMS - 800 && alignedMS <= yrcEntry.endMS + 800)
                        || abs(yrcEntry.startMS - alignedMS) <= 1200
                    if inTimeWindow { return true }
                    if fallbackRelaxedKeys[index] == relaxed,
                       abs(yrcEntry.startMS - alignedMS) <= 5000 {
                        return true
                    }
                    return false
                }
                guard !alreadyCoveredByYRC else { return nil }
                return (alignedMS, alignedMS, "[\(tag(alignedMS))]\(entry.text)")
            }
            var combined: [(startMS: Int, endMS: Int, order: Int, formatted: String)] = []
            combined.reserveCapacity(fallbackEntries.count + missingEntries.count)
            for (index, entry) in fallbackEntries.enumerated() {
                let formatted = "[\(tag(entry.startMS))]" + entry.spans.map {
                    "<\(tag($0.start))>\($0.text)<\(tag($0.end))>"
                }.joined()
                combined.append((entry.startMS, entry.endMS, index, formatted))
            }
            for (offset, entry) in missingEntries.enumerated() {
                combined.append((entry.startMS, entry.endMS, fallbackEntries.count + offset, entry.formatted))
            }
            combined.sort {
                $0.startMS == $1.startMS ? $0.order < $1.order : $0.startMS < $1.startMS
            }
            var lines: [String] = []
            lines.reserveCapacity(combined.count)
            var previousEndMS: Int?
            for entry in combined {
                if let prev = previousEndMS, entry.startMS - prev > 4000 {
                    lines.append("[\(tag(prev))]")
                }
                lines.append(entry.formatted)
                previousEndMS = max(previousEndMS ?? entry.endMS, entry.endMS)
            }
            return lines
        }

        let normalizedOriginal = original
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        if normalizedOriginal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let fallback = buildStandaloneFallback(preserving: [], matchedPairs: [], matchedYRCStartMS: [])
            return .init(
                text: fallback.joined(separator: "\n"),
                clock: fallback.isEmpty ? .originalLRC : .standaloneYRC
            )
        }

        func formatAligned(
            originalText: String,
            spans: [Span],
            prefix: String,
            relaxed: Bool
        ) -> String? {
            let isSignificant: (Character) -> Bool = relaxed
                ? { !$0.isWhitespace && !$0.isPunctuation && !$0.isSymbol }
                : { !$0.isWhitespace }
            var remainder = originalText[...]
            var mapped: [(start: Int, end: Int, text: String)] = []
            mapped.reserveCapacity(spans.count)

            for word in spans {
                var count = word.text.reduce(into: 0) { if isSignificant($1) { $0 += 1 } }
                if count == 0 {
                    continue
                }
                let start = remainder.startIndex
                while count > 0, let char = remainder.popFirst() {
                    if isSignificant(char) { count -= 1 }
                }
                guard count == 0 else { return nil }
                let slice = String(originalText[start..<remainder.startIndex])
                mapped.append((word.start, word.end, slice))
            }
            if !remainder.isEmpty {
                guard remainder.allSatisfy({ !isSignificant($0) }), !mapped.isEmpty else { return nil }
                mapped[mapped.count - 1].text += String(remainder)
            }
            guard !mapped.isEmpty else { return nil }
            let rebuilt = mapped.map(\.text).joined()
            guard rebuilt == originalText else { return nil }
            return prefix + mapped.map { "<\(tag($0.start))>\($0.text)<\(tag($0.end))>" }.joined()
        }

        let maxMatchToleranceMS = 1000.0
        let maxReliableHybridDriftMS = 200.0
        let rawRows = normalizedOriginal.components(separatedBy: "\n")
        let parsedTokens = rawRows.map { parseLineTokens($0[...]) }
        var segment = Timeline.Segment()
        for token in parsedTokens {
            segment.include(token, latest: true)
        }
        let appliedOffset = segment.appliedOffset
        let creditRows = creditRowIndices(in: parsedTokens)

        var matchedLines = 0
        var matchedClockPairs: [(lrcMS: Int, yrcMS: Int)] = []
        var matchedYRCStartMS = Set<Int>()
        var unmatchedSungEntries: [(effectiveMS: Int, text: String)] = []
        var originalSungCount = 0
        var maxMatchedDriftMS = 0.0
        var seenOriginalMS = Set<Int>()
        var hasDuplicateOriginalTimestamp = false
        var hasOutOfOrderTimestamp = false
        var previousTimelineMS: Int?
        for (rowIndex, token) in parsedTokens.enumerated() {
            guard !token.metadataOnly, !token.times.isEmpty else { continue }
            if token.remainder.isEmpty {
                let blankMS = token.times.compactMap { milliseconds(max(0, $0 - appliedOffset)) }
                if blankMS.count >= 2 {
                    for pairIndex in 1..<blankMS.count where blankMS[pairIndex] < blankMS[pairIndex - 1] {
                        hasOutOfOrderTimestamp = true
                    }
                }
                if let minBlank = blankMS.min(), let prev = previousTimelineMS, minBlank < prev {
                    hasOutOfOrderTimestamp = true
                }
                if let maxBlank = blankMS.max() {
                    previousTimelineMS = max(previousTimelineMS ?? maxBlank, maxBlank)
                }
                continue
            }
            if creditRows.contains(rowIndex) { continue }
            originalSungCount += token.times.count
            if token.times.count == 1, let first = token.times.first,
               let ms = milliseconds(max(0, first - appliedOffset)) {
                if !seenOriginalMS.insert(ms).inserted {
                    hasDuplicateOriginalTimestamp = true
                }
                if let prev = previousTimelineMS, ms < prev {
                    hasOutOfOrderTimestamp = true
                }
                previousTimelineMS = max(previousTimelineMS ?? ms, ms)
            } else {
                for time in token.times {
                    if let ms = milliseconds(max(0, time - appliedOffset)),
                       !seenOriginalMS.insert(ms).inserted {
                        hasDuplicateOriginalTimestamp = true
                    }
                }
            }
        }

        let bakeOffset = appliedOffset != 0
        let augmentedRows: [String] = rawRows.enumerated().compactMap { rowIndex, row in
            let token = parsedTokens[rowIndex]
            if bakeOffset, token.metadataOnly, token.offsetSeconds != nil, token.times.isEmpty {
                return nil
            }
            guard !token.metadataOnly, token.times.count == 1, let time = token.times.first else {
                if !token.metadataOnly, token.times.count > 1, !token.remainder.isEmpty, !creditRows.contains(rowIndex) {
                    let exactKey = key(token.remainder)
                    let relaxed = relaxedMatchKey(token.remainder)
                    for t in token.times {
                        let effective = max(0, t - appliedOffset)
                        guard let ms = milliseconds(effective) else { continue }
                        let targetMS = effective * 1000
                        if let matches = exactCandidates[exactKey],
                           let match = matches.min(by: { abs(Double($0.ms) - targetMS) < abs(Double($1.ms) - targetMS) }),
                           abs(Double(match.ms) - targetMS) <= maxMatchToleranceMS {
                            matchedClockPairs.append((ms, match.ms))
                            matchedYRCStartMS.insert(match.ms)
                        } else if !relaxed.isEmpty,
                                  let matches = relaxedCandidates[relaxed],
                                  let match = matches.min(by: { abs(Double($0.ms) - targetMS) < abs(Double($1.ms) - targetMS) }),
                                  abs(Double(match.ms) - targetMS) <= maxMatchToleranceMS {
                            matchedClockPairs.append((ms, match.ms))
                            matchedYRCStartMS.insert(match.ms)
                        } else {
                            unmatchedSungEntries.append((ms, token.remainder))
                        }
                    }
                }
                if bakeOffset, !token.times.isEmpty {
                    let rewrittenTags = token.times.compactMap { t -> String? in
                        guard let ms = milliseconds(max(0, t - appliedOffset)) else { return nil }
                        return "[\(tag(ms))]"
                    }.joined()
                    return rewrittenTags + token.remainder
                }
                return row
            }
            let effectiveTime = max(0, time - appliedOffset)
            let prefix: String
            if bakeOffset, let effectiveMS = milliseconds(effectiveTime) {
                prefix = "[\(tag(effectiveMS))]"
            } else if let end = row.firstIndex(of: "]") {
                prefix = String(row[...end])
            } else {
                return row
            }
            let targetMS = effectiveTime * 1000
            let isCredit = creditRows.contains(rowIndex)

            if let matches = exactCandidates[key(token.remainder)],
               let match = matches.min(by: { abs(Double($0.ms) - targetMS) < abs(Double($1.ms) - targetMS) }),
               abs(Double(match.ms) - targetMS) <= maxMatchToleranceMS,
               let formatted = formatAligned(originalText: token.remainder, spans: match.spans, prefix: prefix, relaxed: false) {
                if !isCredit {
                    matchedLines += 1
                    matchedClockPairs.append((Int(targetMS.rounded()), match.ms))
                    matchedYRCStartMS.insert(match.ms)
                    maxMatchedDriftMS = max(maxMatchedDriftMS, abs(Double(match.ms) - targetMS))
                }
                return formatted
            }

            let relaxed = relaxedMatchKey(token.remainder)
            if !relaxed.isEmpty,
               let matches = relaxedCandidates[relaxed],
               let match = matches.min(by: { abs(Double($0.ms) - targetMS) < abs(Double($1.ms) - targetMS) }),
               abs(Double(match.ms) - targetMS) <= maxMatchToleranceMS,
               let formatted = formatAligned(originalText: token.remainder, spans: match.spans, prefix: prefix, relaxed: true) {
                if !isCredit {
                    matchedLines += 1
                    matchedClockPairs.append((Int(targetMS.rounded()), match.ms))
                    matchedYRCStartMS.insert(match.ms)
                    maxMatchedDriftMS = max(maxMatchedDriftMS, abs(Double(match.ms) - targetMS))
                }
                return formatted
            }

            if !isCredit, !token.remainder.isEmpty, let effectiveMS = milliseconds(effectiveTime) {
                unmatchedSungEntries.append((effectiveMS, token.remainder))
            }
            return bakeOffset ? (prefix + token.remainder) : row
        }
        let augmented = augmentedRows.joined(separator: "\n")

        // When LRC uses compressed multi-timestamp rows, merges multiple YRC phrases into one line,
        // or carries a drifted/corrupted line clock alongside a complete official YRC stream,
        // prefer the unified standalone YRC timeline (with ytlrc translation) over a split hybrid clock.
        let yrcCoversMostOfSong = fallbackEntries.count >= 4
            && fallbackEntries.count * 10 >= originalSungCount * 9
        let hybridClockIsUnreliable = yrcCoversMostOfSong && (
            matchedLines < min(fallbackEntries.count, originalSungCount)
                || hasDuplicateOriginalTimestamp
                || hasOutOfOrderTimestamp
                || maxMatchedDriftMS > maxReliableHybridDriftMS
        )
        let isStructurallyIncompatible = matchedLines == 0
            || (fallbackEntries.count >= 4 && matchedLines * 2 < fallbackEntries.count)
        if !fallbackEntries.isEmpty && (isStructurallyIncompatible || hybridClockIsUnreliable) {
            let preserved = isStructurallyIncompatible ? [] : unmatchedSungEntries
            let fallback = buildStandaloneFallback(
                preserving: preserved,
                matchedPairs: matchedClockPairs,
                matchedYRCStartMS: matchedYRCStartMS
            )
            return .init(text: fallback.joined(separator: "\n"), clock: .standaloneYRC)
        }
        return .init(text: augmented, clock: .originalLRC)
    }
}
