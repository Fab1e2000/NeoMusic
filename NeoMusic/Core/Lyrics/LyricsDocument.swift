import Foundation

struct LyricsLine: Identifiable, Equatable, Sendable {
    let id: Int
    let time: TimeInterval
    let text: String
    var translation: String = ""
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

    private struct ParsedEntry {
        let rawTime: TimeInterval
        let time: TimeInterval
        let text: String
    }

    private struct ParsedLineTokens {
        let times: [TimeInterval]
        let remainder: String
        let metadataOnly: Bool
        let offsetSeconds: Double?
    }

    private static let translationMatchToleranceMS = 50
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
        let lines = attachTranslations(base.lines, from: translated.lines)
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
            return indexed.compactMap { entry in
                guard rows.contains(entry.row) else { return nil }
                return ParsedEntry(rawTime: entry.time, time: max(0, entry.time - offset), text: entry.text)
            }
        }

        func document(in rows: Range<Int>, source: String = "") -> LyricsDocument {
            document(from: entries(in: rows), rows: rows, source: source)
        }

        func document(from entries: [ParsedEntry], rows: Range<Int>, source: String = "") -> LyricsDocument {
            let lines = entries.enumerated().map { index, entry in
                LyricsLine(id: index, time: entry.time, text: entry.text)
            }
            let plain = lines.isEmpty ? tokens[rows].compactMap { token in
                token.times.isEmpty && !token.metadataOnly && !token.remainder.isEmpty ? token.remainder : nil
            } : lines.map(\.text)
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

    private static let metadataTagKeys: Set<String> = ["ar", "al", "ti", "by", "length"]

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
        return ParsedLineTokens(times: times, remainder: String(remainder), metadataOnly: metadataOnly, offsetSeconds: offsetSeconds)
    }

    private static func parseTimestamp(minutesPart: Substring, secondsPart: Substring) -> TimeInterval? {
        guard let minutes = Double(minutesPart), minutes >= 0, minutes.isFinite else { return nil }
        let seconds: Double
        if let value = Double(secondsPart) {
            seconds = value
        } else {
            let subparts = secondsPart.split(separator: ":", omittingEmptySubsequences: false)
            guard subparts.count == 2,
                  !subparts[0].isEmpty, !subparts[1].isEmpty, subparts[1].count <= 3,
                  subparts[0].allSatisfy({ $0.isASCII && $0.isNumber }),
                  subparts[1].allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = Double("\(subparts[0]).\(subparts[1])") else { return nil }
            seconds = value
        }
        guard seconds >= 0, seconds < 60 else { return nil }
        let time = minutes * 60 + seconds
        return milliseconds(time) == nil ? nil : time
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

    private static func nearbyText(in lines: [TimedText], at ms: Int) -> ArraySlice<TimedText> {
        var lower = 0
        var upper = lines.count
        let earliest = ms - translationMatchToleranceMS
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if lines[middle].ms < earliest {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return lines[lower...].prefix { $0.ms - ms <= translationMatchToleranceMS }
    }

    private static func deduplicated(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    private static func attachTranslations(_ baseLines: [LyricsLine], from translatedLines: [LyricsLine]) -> [LyricsLine] {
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

            var candidates: [CandidatePair] = []
            candidates.reserveCapacity(nonEmptyTranslated.count * 2)
            for (transPos, item) in nonEmptyTranslated.enumerated() {
                for candidate in nearbyText(in: eligibleBase, at: item.ms) where candidate.text != item.text {
                    let distance = abs(candidate.ms - item.ms)
                    if distance <= translationMatchToleranceMS {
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

            var usedBase = Set<Int>()
            var usedTrans = Set<Int>()
            for pair in candidates {
                guard !usedBase.contains(pair.baseIndex), !usedTrans.contains(pair.transPosition) else { continue }
                usedBase.insert(pair.baseIndex)
                usedTrans.insert(pair.transPosition)
                matchedByBaseIndex[pair.baseIndex] = pair.text
            }
        }

        return baseLines.enumerated().map { index, line in
            LyricsLine(
                id: line.id,
                time: line.time,
                text: line.text,
                translation: matchedByBaseIndex[index]
            )
        }
    }

    private static func foldInterleavedTranslations(_ entries: [ParsedEntry]) -> [LyricsLine]? {
        guard entries.count >= 2 else { return nil }
        struct Group {
            let rawMS: Int
            let time: TimeInterval
            var texts: [String]
        }
        var groups: [Group] = []
        groups.reserveCapacity(entries.count)
        for entry in entries {
            guard let rawMS = milliseconds(entry.rawTime) else { continue }
            if let lastIndex = groups.indices.last, groups[lastIndex].rawMS == rawMS {
                groups[lastIndex].texts.append(entry.text)
            } else {
                groups.append(Group(rawMS: rawMS, time: entry.time, texts: [entry.text]))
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
            return LyricsLine(id: index, time: group.time, text: primary, translation: translation)
        }
    }
}
